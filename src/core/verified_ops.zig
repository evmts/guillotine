//! Pure, zero-cost (`inline`) verifiable cores for Guillotine EVM hot paths.
//!
//! Design rules (for direct LLVM 20 IR, Bitwuzla/Z3 SMT, Lean 4, and Zig 0.17 Zean compatibility):
//! - No allocators, no `*anyopaque`, no indirect function pointers, no tracer/logging side effects.
//! - Every optimized `Fast` routine has a clear `Ref` specification routine verified directly on
//!   Zig's emitted `-OReleaseFast` LLVM 20 IR via `verify/llvm/llvm_ir_verify.py` (Bitwuzla + Z3)
//!   and machine-checked in `verify/lean/` (Lean 4).
const std = @import("std");

/// Result of checking whether a basic block's entry stack height satisfies `[min_stack, cap - max_stack]`.
pub const BlockStackResult = enum(u8) {
    ok = 0,
    underflow = 1,
    overflow = 2,
};

/// Single-source-of-truth basic-block stack & static-gas accumulator.
/// Shared by frame-entry analysis (`dispatch.zig`), JUMPDEST analysis (`bytecode.zig`),
/// and untaken-JUMPI fallthrough block analysis so all block boundaries obey the exact
/// same proven inductive invariant (`GuillotineVerify.BasicBlock.block_sound`).
pub const BlockAccumulator = struct {
    gas: u64 = 0,
    stack_effect: i32 = 0,
    /// Minimum signed prefix height reached (<= 0). Required incoming stack depth is `-min_stack`.
    min_stack: i32 = 0,
    /// Maximum signed prefix height reached (>= 0). Required spare stack headroom is `max_stack`.
    max_stack: i32 = 0,

    pub inline fn addGas(self: *BlockAccumulator, cost: u64) void {
        self.gas +|= cost;
    }

    /// Record a standard opcode that pops `inputs` items and pushes `outputs` items.
    pub inline fn stepRegular(self: *BlockAccumulator, inputs: u8, outputs: u8, gas: u64) void {
        self.gas +|= gas;
        self.stack_effect -= @as(i32, inputs);
        if (self.stack_effect < self.min_stack) self.min_stack = self.stack_effect;
        self.stack_effect += @as(i32, outputs);
        if (self.stack_effect > self.max_stack) self.max_stack = self.stack_effect;
    }

    /// Record DUPn (`n` in 1..16): requires `n` items on stack, pushes 1 item (net +1).
    pub inline fn stepDup(self: *BlockAccumulator, n: u8, gas: u64) void {
        self.gas +|= gas;
        const min_req = self.stack_effect - @as(i32, n);
        if (min_req < self.min_stack) self.min_stack = min_req;
        self.stack_effect += 1;
        if (self.stack_effect > self.max_stack) self.max_stack = self.stack_effect;
    }

    /// Record SWAPn (`n` in 1..16): requires `n + 1` items on stack, net 0.
    pub inline fn stepSwap(self: *BlockAccumulator, n: u8, gas: u64) void {
        self.gas +|= gas;
        const min_req = self.stack_effect - @as(i32, n) - 1;
        if (min_req < self.min_stack) self.min_stack = min_req;
    }

    /// Record a PUSH opcode: 0 inputs, 1 output.
    pub inline fn stepPush(self: *BlockAccumulator, gas: u64) void {
        self.gas +|= gas;
        self.stack_effect += 1;
        if (self.stack_effect > self.max_stack) self.max_stack = self.stack_effect;
    }

    /// Required incoming stack depth, saturated safely into `u16` (no panicking `@intCast`).
    /// Any requirement exceeding `stack_capacity + 1` is clamped to `maxInt(u16)` so entry
    /// validation deterministically rejects the impossible block as `StackUnderflow`.
    pub inline fn requiredMinStack(self: BlockAccumulator) u16 {
        if (self.min_stack >= 0) return 0;
        const needed: u32 = @intCast(-self.min_stack);
        return @intCast(@min(needed, std.math.maxInt(u16)));
    }

    /// Required peak stack headroom, saturated safely into `u16` (no panicking `@intCast`).
    pub inline fn requiredMaxStack(self: BlockAccumulator) u16 {
        if (self.max_stack <= 0) return 0;
        const headroom: u32 = @intCast(self.max_stack);
        return @intCast(@min(headroom, std.math.maxInt(u16)));
    }

    /// Required incoming stack depth saturated into `i16` for existing `DispatchMetadata` fields.
    pub inline fn requiredMinStackI16(self: BlockAccumulator) i16 {
        if (self.min_stack >= 0) return 0;
        const needed: u32 = @intCast(-self.min_stack);
        return @intCast(@min(needed, @as(u32, std.math.maxInt(i16))));
    }

    /// Required peak stack headroom saturated into `i16` for existing `DispatchMetadata` fields.
    pub inline fn requiredMaxStackI16(self: BlockAccumulator) i16 {
        if (self.max_stack <= 0) return 0;
        const headroom: u32 = @intCast(self.max_stack);
        return @intCast(@min(headroom, @as(u32, std.math.maxInt(i16))));
    }

    /// Saturating `u32` gas for compact metadata storage.
    pub inline fn clampedGasU32(self: BlockAccumulator) u32 {
        return @intCast(@min(self.gas, @as(u64, std.math.maxInt(u32))));
    }
};

/// Reference basic-block stack guard status code (`0 = ok`, `1 = underflow`, `2 = overflow`).
pub inline fn blockStackGuardRefCode(
    size: u32,
    min_stack: u16,
    max_stack: u16,
    comptime stack_capacity: u32,
) u8 {
    if (size < @as(u32, min_stack)) return 1;
    if (@as(u64, size) + @as(u64, max_stack) > @as(u64, stack_capacity)) return 2;
    return 0;
}

/// Reference basic-block stack guard (matches existing `handlers_jump.zig` & `frame.zig` semantics).
pub inline fn blockStackGuardRef(
    size: u32,
    min_stack: u16,
    max_stack: u16,
    comptime stack_capacity: u32,
) BlockStackResult {
    return @fromBackingInt(@intCast(blockStackGuardRefCode(size, min_stack, max_stack, stack_capacity)));
}

/// Fast single-branch basic-block stack guard status code (`0 = ok`, `1 = underflow`, `2 = overflow`).
/// When `min_stack + max_stack <= stack_capacity`, the fast path is a single unsigned
/// range check `(size -% min_stack) <= (stack_capacity - min_stack - max_stack)` on the
/// hot path, only disambiguating underflow vs overflow on the cold error path.
pub inline fn blockStackGuardFastCode(
    size: u32,
    min_stack: u16,
    max_stack: u16,
    comptime stack_capacity: u32,
) u8 {
    const min_u: u32 = min_stack;
    const max_u: u32 = max_stack;
    const needed: u32 = min_u + max_u;
    if (needed <= stack_capacity) {
        if (size -% min_u <= stack_capacity - needed) {
            @branchHint(.likely);
            return 0;
        }
    }
    return if (size < min_u) 1 else 2;
}

/// Fast single-branch basic-block stack guard.
pub inline fn blockStackGuardFast(
    size: u32,
    min_stack: u16,
    max_stack: u16,
    comptime stack_capacity: u32,
) BlockStackResult {
    return @fromBackingInt(@intCast(blockStackGuardFastCode(size, min_stack, max_stack, stack_capacity)));
}

/// Reference memory bounds check (matches original 2-step + overflow check in `handlers_memory.zig`).
pub inline fn checkMemoryBoundsRef(offset: u256, size: u64, comptime memory_limit: u64) bool {
    const max_usize: u256 = std.math.maxInt(u64);
    if (offset > max_usize) return false;
    const off_u: u64 = @intCast(offset);
    const res = @addWithOverflow(off_u, size);
    if (res[1] != 0) return false;
    return res[0] <= memory_limit;
}

/// Verified single-compare memory bounds check:
/// `∀ offset:u256, size:u64. checkMemoryBoundsFast(offset, size, L) == checkMemoryBoundsRef(offset, size, L)`
/// For comptime `size <= memory_limit` (e.g. MLOAD/MSTORE `size = 32`, MSTORE8 `size = 1`),
/// this compiles to a SINGLE `offset <= (L - size)` comparison with zero branches!
pub inline fn checkMemoryBoundsFast(offset: u256, size: u64, comptime memory_limit: u64) bool {
    if (size > memory_limit) return false;
    return offset <= @as(u256, memory_limit - size);
}

/// Word-aligns a byte offset up to the next 32-byte boundary (overflow-free for `n <= 0xFFFFFF`).
pub inline fn alignUp32(n: u32) u32 {
    return (n + 31) & ~@as(u32, 31);
}

/// Reference word count `ceil(byte_size / 32)` for `byte_size <= 0xFFFFFF`.
pub inline fn memoryWordCountRef(byte_size: u32) u64 {
    const b: u64 = byte_size;
    return if (b == 0) 0 else ((b - 1) / 32) + 1;
}

/// Fast shift-based word count `ceil(byte_size / 32)` for all `u32` inputs.
pub inline fn memoryWordCountFast(byte_size: u32) u64 {
    return (@as(u64, byte_size) + 31) >> 5;
}

/// Quadratic EVM memory gas cost: `3 * words + floor(words^2 / 512)`.
/// Proven overflow-free in `u64` for all `words <= 524_288` (i.e. `memory_limit <= 0xFFFFFF` = 16 MiB),
/// where max cost = `538_443_776 < 2^30 << 2^63`.
pub inline fn memoryGasCost(words: u64) u64 {
    return (words * 3) + ((words * words) >> 9);
}

/// Reference EXP exponent byte-length calculation (the original 32-iteration loop).
pub inline fn expGasByteLenRef(exp: u256) u32 {
    var byte_size: u32 = 0;
    var temp = exp;
    while (temp > 0) : (temp >>= 8) {
        byte_size += 1;
    }
    return byte_size;
}

/// Verified branchless EXP exponent byte-length using `@clz`:
/// - When `exp == 0`: `@clz(0) == 256` -> `(263 - 256) >> 3 == 7 >> 3 == 0`.
/// - When `exp > 0`: `bitlen = 256 - @clz(exp)` -> `(bitlen + 7) >> 3 == (263 - @clz(exp)) >> 3`.
/// Proven bit-exact for ALL `2^256` inputs!
pub inline fn expGasByteLenFast(exp: u256) u32 {
    return (@as(u32, 263) - @as(u32, @clz(exp))) >> 3;
}

/// Reference EVM SIGNEXTEND (Yellow Paper).
pub inline fn signextendRef(ext: u256, value: u256) u256 {
    if (ext >= 31) return value;
    const byte_index: u8 = @intCast(ext);
    const bit_index: u8 = byte_index * 8 + 7;
    const sign_bit_mask = @as(u256, 1) << bit_index;
    const is_negative = (value & sign_bit_mask) != 0;
    const value_mask = (@as(u256, 1) << bit_index) - 1;
    if (is_negative) {
        return value | ~value_mask;
    } else {
        return value & value_mask;
    }
}

/// Verified branchless EVM SIGNEXTEND via arithmetic shift:
/// Shifts the sign bit at `8*ext + 7` to bit 255, then arithmetic-right-shifts back.
/// Eliminates the data-dependent sign branch!
pub inline fn signextendFast(ext: u256, value: u256) u256 {
    if (ext >= 31) return value;
    const byte_index: u8 = @truncate(ext);
    const shift: u8 = 248 - (byte_index << 3);
    const signed: i256 = @bitCast(value << shift);
    return @bitCast(signed >> shift);
}

/// Reference EVM SAR (EIP-145).
pub inline fn sarRef(shift: u256, value: u256) u256 {
    const value_signed: i256 = @bitCast(value);
    if (shift >= 256) {
        return if (value_signed < 0) std.math.maxInt(u256) else 0;
    }
    const shift_amt: u8 = @intCast(shift);
    return @bitCast(value_signed >> shift_amt);
}

/// Verified branchless EVM SAR:
/// Since `i256 >> 255` produces `-1` for all negative values and `0` for all non-negative
/// values, clamping shift to `255` handles `shift >= 256` identically with zero branch!
pub inline fn sarFast(shift: u256, value: u256) u256 {
    const value_signed: i256 = @bitCast(value);
    const shift_amt: u8 = if (shift >= 255) 255 else @truncate(shift);
    return @bitCast(value_signed >> shift_amt);
}

/// Reference EVM BYTE opcode.
pub inline fn byteRef(index: u256, value: u256) u256 {
    if (index >= 32) return 0;
    const byte_index: u8 = @intCast(index);
    const shift_bits: u8 = (31 - byte_index) * 8;
    return (value >> shift_bits) & 0xFF;
}

/// Verified limb-direct EVM BYTE opcode: avoids a 256-bit variable shift by
/// selecting the target 64-bit limb and shifting by a 6-bit intra-limb offset.
pub inline fn byteFast(index: u256, value: u256) u256 {
    if (index >= 32) return 0;
    const byte_index: u8 = @truncate(index);
    const limbs = [4]u64{
        @truncate(value),
        @truncate(value >> 64),
        @truncate(value >> 128),
        @truncate(value >> 192),
    };
    const limb_idx: u2 = @intCast(3 - (byte_index >> 3));
    const bit_shift: u6 = @intCast((7 - (byte_index & 7)) << 3);
    return (limbs[limb_idx] >> bit_shift) & 0xFF;
}

/// Reference EVM CLZ (EIP-7939).
pub inline fn clzRef(value: u256) u256 {
    if (value == 0) return 256;
    return @as(u256, @clz(value));
}

/// Verified branchless EVM CLZ (`@clz(@as(u256, 0)) == 256` directly in Zig/LLVM).
pub inline fn clzFast(value: u256) u256 {
    return @as(u256, @clz(value));
}

/// Branchless two's-complement magnitude & sign mask helper for SDIV/SMOD.
/// Given `top`, `second`, and `unsigned_quotient = wrapping_div(|top|, |second|)` (where `wrapping_div(x, 0) == 0`),
/// produces the exact EVM SDIV result for ALL `2^512` inputs — including `second == 0` AND `MIN_SIGNED / -1`!
pub inline fn sdivFromUnsignedQuotient(top: u256, second: u256, unsigned_quotient: u256) u256 {
    const top_sign = top >> 255;
    const second_sign = second >> 255;
    const result_sign = top_sign ^ second_sign;
    const result_mask = @as(u256, 0) -% result_sign;
    return (unsigned_quotient ^ result_mask) -% result_mask;
}

/// Branchless two's-complement absolute value (`|x|` as `u256`, with `|MIN_SIGNED| == MIN_SIGNED`).
pub inline fn absTwoComp(x: u256) u256 {
    const sign = x >> 255;
    const mask = @as(u256, 0) -% sign;
    return (x ^ mask) -% mask;
}

/// Branchless sign re-application for SMOD:
/// Given `top` and `unsigned_rem = wrapping_rem(|top|, |second|)` (where `wrapping_rem(x, 0) == 0`),
/// produces the exact EVM SMOD result for ALL `2^512` inputs — including `second == 0` AND `MIN_SIGNED % -1`!
pub inline fn smodFromUnsignedRem(top: u256, unsigned_rem: u256) u256 {
    const top_sign = top >> 255;
    const top_mask = @as(u256, 0) -% top_sign;
    return (unsigned_rem ^ top_mask) -% top_mask;
}

/// Reference dense jump table bounds check (`dest <= maxInt(PcType)` then `dest < dense_len`).
pub inline fn denseJumpInBoundsRef(dest: u256, dense_len: u32, comptime PcType: type) bool {
    if (dest > std.math.maxInt(PcType)) return false;
    const dest_pc: u32 = @intCast(dest);
    return dest_pc < dense_len;
}

/// Verified single-compare dense jump bounds check (valid whenever `dense_len <= maxInt(PcType) + 1`).
pub inline fn denseJumpInBoundsFast(dest: u256, dense_len: u32) bool {
    return dest < @as(u256, dense_len);
}

/// Pure, zero-allocation EVM JUMPDEST validator (Yellow Paper Section 9.4.3).
/// Walks `code[0..len]`, skipping PUSH1 (0x60)..PUSH32 (0x7f) immediate bytes without
/// ever reading past `len` even on truncated PUSH instructions at the end of bytecode.
pub inline fn isValidJumpdestBytes(code: [*]const u8, len: usize, target: usize) bool {
    if (target >= len) return false;
    var pc: usize = 0;
    while (pc < len) {
        const op = code[pc];
        if (pc == target) return op == 0x5b;
        if (op >= 0x60 and op <= 0x7f) {
            const push_len: usize = @as(usize, op - 0x60) + 1;
            const step: usize = push_len + 1;
            if (step > len - pc) return false;
            pc += step;
        } else {
            pc += 1;
        }
    }
    return false;
}

/// Pure, overflow-free binary search over a sorted jump-table PC array `pcs[0..len]`.
pub inline fn bsearchJumpTableU32(pcs: [*]const u32, len: usize, target: u32) bool {
    var lo: usize = 0;
    var hi: usize = len;
    while (lo < hi) {
        const mid = lo + ((hi - lo) >> 1);
        const entry = pcs[mid];
        if (entry == target) return true;
        if (entry < target) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return false;
}

/// Pure bounded EVM byte copy for non-overlapping slices `src[0..len] -> dst[0..len]`.
pub inline fn copyEvmBytes(dst: [*]u8, src: [*]const u8, len: usize) void {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        dst[i] = src[i];
    }
}

/// Pure in-place EVM fused PUSH + ADD on the live top stack slot `top[0]`.
pub inline fn stackPushAddTop(top: *u256, imm: u256) void {
    top.* = imm +% top.*;
}

/// Pure in-place EVM fused PUSH + SUB (`imm -% top`) on the live top stack slot `top[0]`.
pub inline fn stackPushSubTop(top: *u256, imm: u256) void {
    top.* = imm -% top.*;
}

/// Pure in-place EVM fused PUSH + MUL on the live top stack slot `top[0]`.
pub inline fn stackPushMulTop(top: *u256, imm: u256) void {
    top.* = imm *% top.*;
}

/// Pure in-place EVM fused PUSH + AND on the live top stack slot `top[0]`.
pub inline fn stackPushAndTop(top: *u256, imm: u256) void {
    top.* = imm & top.*;
}

/// Pure in-place EVM fused PUSH + XOR on the live top stack slot `top[0]`.
pub inline fn stackPushXorTop(top: *u256, imm: u256) void {
    top.* = imm ^ top.*;
}

/// Pure in-place EVM SWAP1 on the top two stack slots `top[0]` and `top[1]`.
pub inline fn stackSwap1Top(top: [*]u256) void {
    const a = top[0];
    const b = top[1];
    top[0] = b;
    top[1] = a;
}

/// Deduct `cost` of dynamic gas from `gas_remaining`, or return null when the frame
/// cannot pay. `GasType` is the frame's signed gas type (`i32` or `i64`).
///
/// The comparison is made in `u64` before `cost` is narrowed, so a cost wider than
/// `GasType` (a saturated `maxInt(u64)` memory expansion, a 2^31 cost against an `i32`
/// frame) can neither trap in a checked build nor wrap in an unchecked one.
/// Specification (proved in `charge_gas_checked_i32` / `charge_gas_checked_i64`):
///   result == gas_remaining - cost  when 0 <= cost <= gas_remaining (as integers),
///   result == null                  otherwise; a non-null result is in [0, gas_remaining].
pub inline fn chargeGasChecked(comptime GasType: type, gas_remaining: GasType, cost: u64) ?GasType {
    if (gas_remaining < 0) return null;
    const available: u64 = @intCast(gas_remaining);
    if (cost > available) return null;
    return gas_remaining - @as(GasType, @intCast(cost));
}

/// Sum of two dynamic gas costs, saturating at `maxInt(u64)`. A saturated sum is
/// unpayable by `chargeGasChecked` for every `GasType`, so it always ends in out-of-gas.
pub inline fn saturatingGasSum(first: u64, second: u64) u64 {
    return first +| second;
}

/// EIP-4844 blob fee `blob_gas * fee_per_blob_gas`, or null when the product does not
/// fit in 256 bits. An overflowing fee is unpayable; it is never clamped.
pub inline fn checkedBlobGasCost(blob_gas: u64, fee_per_blob_gas: u256) ?u256 {
    const product = @mulWithOverflow(@as(u256, blob_gas), fee_per_blob_gas);
    if (product[1] != 0) return null;
    return product[0];
}

/// MULMOD specification in its pre-reducing form: both factors are reduced modulo
/// `modulus` before they are multiplied. A zero modulus gives 0.
///
/// This is the shape an implementation needs when its intermediate product is only
/// as wide as its operands. With a 512-bit product the two reductions are redundant
/// (`mulmodDirect`); they cost two extra 256-bit divisions per MULMOD.
pub inline fn mulmodRef(a: u256, b: u256, modulus: u256) u256 {
    if (modulus == 0) return 0;
    const reduced_a: u512 = a % modulus;
    const reduced_b: u512 = b % modulus;
    return @intCast((reduced_a * reduced_b) % modulus);
}

/// MULMOD with one reduction: the full 512-bit product of the unreduced factors,
/// reduced once. A zero modulus gives 0.
///
/// Sound because `(2^256 - 1)^2 < 2^512`: the product never wraps
/// (`mulmod_product_fits_512`), and reducing the factors first does not change the
/// remainder (`mulmod_direct_equiv`). `wide_arith.mulmod`, which the MULMOD handler
/// runs, computes exactly this value limb by limb.
pub inline fn mulmodDirect(a: u256, b: u256, modulus: u256) u256 {
    if (modulus == 0) return 0;
    const product = @as(u512, a) * @as(u512, b);
    return @intCast(product % modulus);
}

/// MULMOD for operands that all fit one 64-bit limb: a 128-bit product reduced once.
/// Equal to `mulmodDirect` on the same values (`mulmod_u64_fast_path_equiv`).
pub inline fn mulmodU64(a: u64, b: u64, modulus: u64) u64 {
    if (modulus == 0) return 0;
    const product = @as(u128, a) * @as(u128, b);
    return @intCast(product % modulus);
}

/// True when MULMOD may take the one-limb path: no operand has a bit above bit 63.
pub inline fn mulmodFitsU64(a: u256, b: u256, modulus: u256) bool {
    return ((a | b | modulus) >> 64) == 0;
}

/// DIV specification for a dividend that fits 64 bits: full 256-bit floor division,
/// with the EVM's `x / 0 = 0`.
pub inline fn pushDivRef(dividend: u64, divisor: u256) u256 {
    if (divisor == 0) return 0;
    return @as(u256, dividend) / divisor;
}

/// `dividend / divisor` for the fused PUSH+DIV whose pushed dividend fits 64 bits.
/// The dividend is the pushed value and the divisor is the stack item under it: DIV
/// computes `top / second` and the PUSH puts its value on top.
///
/// A divisor of 2^64 or more exceeds every such dividend, so the quotient is 0. Any
/// other divisor fits a limb and takes one hardware divide. Division by zero gives
/// 0. Equal to `pushDivRef` for every input (`push_div_u64_fast_path_equiv`).
pub inline fn pushDivU64(dividend: u64, divisor: u256) u64 {
    if ((divisor >> 64) != 0) return 0;
    const narrow: u64 = @truncate(divisor);
    if (narrow == 0 or narrow > dividend) return 0;
    return dividend / narrow;
}

/// Mask of one slot's bit in its 64-bit word of a free-slot bitmap.
pub inline fn slotBitmapMask(slot: usize) u64 {
    return @as(u64, 1) << @as(u6, @truncate(slot));
}

/// Index of the lowest free slot in `word` (its lowest set bit), or null when the
/// word has none.
pub inline fn slotBitmapLowest(word: u64) ?u6 {
    if (word == 0) return null;
    return @intCast(@ctz(word));
}

/// `word` with `slot` marked in use (its bit cleared).
pub inline fn slotBitmapTake(word: u64, slot: usize) u64 {
    return word & ~slotBitmapMask(slot);
}

/// `word` with `slot` marked free (its bit set).
pub inline fn slotBitmapRelease(word: u64, slot: usize) u64 {
    return word | slotBitmapMask(slot);
}

/// Word `word_index` of a bitmap in which every one of `slot_count` slots is free.
/// Bits past `slot_count` stay clear, so a search never returns a slot that does
/// not exist.
pub inline fn slotBitmapFullWord(slot_count: usize, word_index: usize) u64 {
    const first = word_index * 64;
    if (slot_count <= first) return 0;
    const in_word = slot_count - first;
    if (in_word >= 64) return ~@as(u64, 0);
    return (@as(u64, 1) << @as(u6, @intCast(in_word))) - 1;
}

/// Bytes the bytecode analyzer may address past the end of the code: one PUSH32
/// immediate (32 bytes) plus the one-past-the-end offset.
pub const pc_headroom: u32 = 33;

/// Width in bits (8, 12, 16 or 32) of the smallest program counter type that can
/// hold `max_code + pc_headroom`. A fork before Shanghai has no initcode size limit
/// (EIP-3860), so `unbounded_initcode` always selects 32 bits.
/// The sum is computed in `u64`: `max_code + 33` cannot wrap for any `u32`.
pub inline fn pcTypeWidthBits(max_code: u32, unbounded_initcode: bool) u8 {
    if (unbounded_initcode) return 32;
    const needed: u64 = @as(u64, max_code) + pc_headroom;
    if (needed <= std.math.maxInt(u8)) return 8;
    if (needed <= std.math.maxInt(u12)) return 12;
    if (needed <= std.math.maxInt(u16)) return 16;
    return 32;
}

/// True when code of `code_len` bytes, plus the analyzer's lookahead, is addressable
/// by a program counter whose largest value is `pc_max`. Subtracting on the limit
/// side keeps the check exact for every `u64` length (`code_len + 33` could wrap).
pub inline fn codeFitsPc(code_len: u64, pc_max: u64) bool {
    if (pc_max < pc_headroom) return false;
    return code_len <= pc_max - pc_headroom;
}

/// Required incoming stack depth of a block whose lowest signed prefix height is
/// `min_stack` (<= 0 for real blocks), saturated into `u16`. Total: every `i32`,
/// `minInt(i32)` included, has a result and nothing traps.
pub inline fn saturatingMinStackU16(min_stack: i32) u16 {
    if (min_stack >= 0) return 0;
    const needed: u32 = @intCast(-@as(i64, min_stack));
    return @intCast(@min(needed, @as(u32, std.math.maxInt(u16))));
}

/// Required peak stack headroom of a block whose highest signed prefix height is
/// `max_stack`, saturated into `u16`.
pub inline fn saturatingMaxStackU16(max_stack: i32) u16 {
    if (max_stack <= 0) return 0;
    const headroom: u32 = @intCast(max_stack);
    return @intCast(@min(headroom, @as(u32, std.math.maxInt(u16))));
}

/// One step of a block's signed stack height: `height - inputs + outputs`, with both
/// the intermediate and the result saturating in `i32`. Returns the height after
/// the pops (for the minimum) and after the pushes (for the maximum).
pub inline fn stackEffectStep(height: i32, inputs: u8, outputs: u8) struct { low: i32, high: i32 } {
    const low = height -| @as(i32, inputs);
    return .{ .low = low, .high = low +| @as(i32, outputs) };
}
/// Stack slot (0 = top) that checked `DUPn` copies, or null when the operand is
/// outside its domain: `n == 0` names no item and `n > height` names an item that
/// is not there. The subtraction runs only for `n >= 1`, so it cannot wrap.
pub inline fn checkedDupIndex(n: u8, height: usize) ?usize {
    if (n == 0) return null;
    const depth: usize = n;
    if (depth > height) return null;
    return depth - 1;
}

/// Stack slot (0 = top) that checked `SWAPn` exchanges with the top, or null when
/// the operand is outside its domain. `SWAPn` needs `n + 1` items; comparing
/// `n >= height` in `usize` states that without computing `n + 1`, which wraps
/// in `u8` for `n == 255`.
pub inline fn checkedSwapIndex(n: u8, height: usize) ?usize {
    if (n == 0) return null;
    const depth: usize = n;
    if (depth >= height) return null;
    return depth;
}

/// `used + len` when the sum is representable and at most `limit`, else null.
/// An arena calls this before it serves `len` more bytes, so a request near
/// `maxInt(usize)` is refused instead of wrapping.
pub inline fn checkedCapacityAdd(used: usize, len: usize, limit: usize) ?usize {
    const sum = @addWithOverflow(used, len);
    if (sum[1] != 0) return null;
    if (sum[0] > limit) return null;
    return sum[0];
}

/// EIP-7685: `requests` is ordered by `request_type` strictly ascending, so a
/// request may follow `previous` only when its type is greater. An equal type is
/// a duplicate and a smaller one an inversion; both are refused.
pub inline fn requestTypeFollows(previous: u8, current: u8) bool {
    return previous < current;
}

/// Probe index of an interpolation search over a sorted table of `len` program counters
/// that span `pc_range`: `floor(target_offset * len / pc_range)`.
/// The product is computed in `u64`, so no pair of `u32` operands can wrap it (a `usize`
/// product wraps on 32-bit hosts as soon as it reaches 2^32). For `target_offset < pc_range`
/// the result is below `len`. A target at or past the range, or an empty range, clamps to
/// the last entry; an empty table yields 0.
pub inline fn jumpTableInterpolationIndex(target_offset: u32, len: u32, pc_range: u32) u64 {
    if (len == 0) return 0;
    const last: u64 = @as(u64, len) - 1;
    if (pc_range == 0 or target_offset >= pc_range) return last;
    return (@as(u64, target_offset) * @as(u64, len)) / @as(u64, pc_range);
}

/// ADDMOD specification: the exact sum `a + b`, which needs 257 bits, reduced once.
/// A zero modulus gives 0.
pub inline fn addmodRef(a: u256, b: u256, modulus: u256) u256 {
    if (modulus == 0) return 0;
    const sum = @as(u512, a) + @as(u512, b);
    return @intCast(sum % modulus);
}

/// True when ADDMOD may take the compare-subtract path (`addmodReduced`): both
/// addends are already reduced. It is false for every `a`, `b` when `modulus` is 0.
pub inline fn addmodOperandsReduced(a: u256, b: u256, modulus: u256) bool {
    return a < modulus and b < modulus;
}

/// ADDMOD for `a < modulus` and `b < modulus` (`addmodOperandsReduced`): one
/// addition and one conditional subtraction, no division.
///
/// Then `a + b < 2 * modulus`, so the remainder is `a + b` or `a + b - modulus`.
/// The subtraction applies when the 257-bit sum is at least `modulus`: when the
/// addition carried out of 256 bits, or when the low 256 bits are not below
/// `modulus`. In the carry case the wrapped difference is exact, because the true
/// difference `a + b - modulus` is below `modulus` and so fits 256 bits.
/// Equal to `addmodRef` on those operands (`addmod_reduced_equiv`).
pub inline fn addmodReduced(a: u256, b: u256, modulus: u256) u256 {
    const sum = @addWithOverflow(a, b);
    const difference = @subWithOverflow(sum[0], modulus);
    return if (sum[1] != 0 or difference[1] == 0) difference[0] else sum[0];
}

/// 64-bit reduced ADDMOD (`a < modulus` and `b < modulus`): branchless
/// conditional subtraction handling 64-bit sum overflow (`a + b >= 2^64`)
/// with zero divisions.
pub inline fn addmod64Reduced(a: u64, b: u64, modulus: u64) u64 {
    const sum = @addWithOverflow(a, b);
    const difference = @subWithOverflow(sum[0], modulus);
    return if (sum[1] != 0 or difference[1] == 0) difference[0] else sum[0];
}

/// O(1) exact `base ^ exponent mod 2^256` for high-frequency special cases:
/// `exponent == 0`, `base == 1`, `base == 2^256 - 1`, even `base` with
/// `exponent >= 256` (including `base == 0`), and power-of-two `base = 2^k`.
/// Returns `null` when general square-and-multiply is required.
pub inline fn expSpecialFast(base: u256, exponent: u256) ?u256 {
    if (exponent == 0) return 1;
    if (base == 1) return 1;
    if (base == std.math.maxInt(u256)) {
        return if ((exponent & 1) == 0) 1 else std.math.maxInt(u256);
    }
    if ((base & 1) == 0) {
        if (exponent >= 256 or base == 0) return 0;
        if ((base & (base - 1)) == 0) {
            const bit_shift: u16 = @as(u16, @ctz(base)) * @as(u16, @truncate(exponent));
            return if (bit_shift >= 256) 0 else @as(u256, 1) << @as(u8, @intCast(bit_shift));
        }
    }
    return null;
}

/// Fast paths for 256-bit unsigned division (`numerator / divisor`, div-by-0 = 0):
/// handles `divisor == 0`, `numerator < divisor`, power-of-two `divisor = 2^k`
/// (including `1`, `2^96`, `2^128`), and quotient-1 (`divisor <= numerator < 2 * divisor`).
/// Returns `null` when general Knuth-D division is required.
pub inline fn divFastPath(numerator: u256, divisor: u256) ?u256 {
    if (divisor == 0 or numerator < divisor) return 0;
    if ((divisor & (divisor - 1)) == 0) {
        return numerator >> @as(u8, @intCast(@ctz(divisor)));
    }
    const diff = numerator - divisor;
    if (diff < divisor) return 1;
    return null;
}

/// Fast paths for 256-bit unsigned remainder (`numerator % divisor`, mod-by-0 = 0):
/// handles `divisor == 0`, `numerator < divisor`, power-of-two `divisor = 2^k`
/// (including `1`, `2^96`, `2^128`), and quotient-1 (`divisor <= numerator < 2 * divisor`).
/// Returns `null` when general Knuth-D division is required.
pub inline fn remFastPath(numerator: u256, divisor: u256) ?u256 {
    if (divisor == 0) return 0;
    if (numerator < divisor) return numerator;
    if ((divisor & (divisor - 1)) == 0) {
        return numerator & (divisor - 1);
    }
    const diff = numerator - divisor;
    if (diff < divisor) return diff;
    return null;
}

/// EXP specification: right-to-left square-and-multiply over the whole 256-bit
/// exponent, modulo 2^256. It squares once per exponent bit up to the highest set
/// bit, including a last square whose result is never used.
pub inline fn expRef(base: u256, exponent: u256) u256 {
    var result: u256 = 1;
    var power = base;
    var remaining = exponent;
    while (remaining > 0) : (remaining >>= 1) {
        if (remaining & 1 == 1) result *%= power;
        power *%= power;
    }
    return result;
}

/// EXP, `base ^ exponent` modulo 2^256, by right-to-left square-and-multiply over
/// the exponent's 64-bit limbs.
///
/// The limbs below the most significant non-zero limb take 64 steps each. The most
/// significant limb stops at its highest set bit and skips the square that would
/// follow it, so an exponent of bit length `n > 0` costs `n - 1` squarings where
/// `expRef` costs `n`. Shifting one limb replaces the 256-bit shift per bit.
/// Every loop has a constant bound: at most 256 steps in total.
/// Equal to `expRef` for every operand (`exp_limbs_equiv`).
pub fn expBySquaring(base: u256, exponent: u256) u256 {
    const limbs = [4]u64{
        @truncate(exponent),
        @truncate(exponent >> 64),
        @truncate(exponent >> 128),
        @truncate(exponent >> 192),
    };
    var count: usize = limbs.len;
    while (count > 0 and limbs[count - 1] == 0) count -= 1;
    if (count == 0) return 1;

    var result: u256 = 1;
    var power = base;
    for (limbs[0 .. count - 1]) |limb| {
        var bits = limb;
        for (0..64) |_| {
            if (bits & 1 == 1) result *%= power;
            power *%= power;
            bits >>= 1;
        }
    }
    var bits = limbs[count - 1];
    for (0..64) |_| {
        if (bits & 1 == 1) result *%= power;
        bits >>= 1;
        if (bits == 0) break;
        power *%= power;
    }
    return result;
}

/// Number of entry stack heights a basic block accepts: `stack_capacity - min_stack -
/// max_stack + 1` when `min_stack + max_stack <= stack_capacity`, else 0 (no height is
/// valid). The schedule stores it as `JumpDestMetadata.entry_span`, so the guard run on
/// every block entry, `blockStackGuardSpan`, needs no addition and no capacity test.
pub inline fn blockEntrySpan(min_stack: u16, max_stack: u16, comptime stack_capacity: u32) u16 {
    comptime {
        if (stack_capacity >= std.math.maxInt(u16)) @compileError("stack_capacity + 1 must fit in u16");
    }
    const needed: u32 = @as(u32, min_stack) + @as(u32, max_stack);
    if (needed > stack_capacity) return 0;
    return @intCast(stack_capacity - needed + 1);
}

/// Basic-block stack guard status code on a precomputed span (`0 = ok`,
/// `1 = underflow`, `2 = overflow`). With `span == blockEntrySpan(min_stack, max_stack,
/// cap)` it equals `blockStackGuardRefCode(size, min_stack, max_stack, cap)` for every
/// `size` (SMT: `block_stack_guard_span_equiv`): `size` is accepted exactly when
/// `size - min_stack` is one of the `span` heights `0 .. span - 1`. A height below
/// `min_stack` wraps to at least `2^32 - 2^16`, above every span.
pub inline fn blockStackGuardSpanCode(size: u32, min_stack: u16, span: u16) u8 {
    if (size -% @as(u32, min_stack) < @as(u32, span)) {
        @branchHint(.likely);
        return 0;
    }
    return if (size < min_stack) 1 else 2;
}

/// Basic-block stack guard on a precomputed span; see `blockStackGuardSpanCode`.
pub inline fn blockStackGuardSpan(size: u32, min_stack: u16, span: u16) BlockStackResult {
    return @fromBackingInt(@intCast(blockStackGuardSpanCode(size, min_stack, span)));
}

// ====== UNIT TESTS ======

const testing = std.testing;

test "verified_ops: checkedDupIndex and checkedSwapIndex refuse out-of-domain operands" {
    try testing.expectEqual(@as(?usize, null), checkedDupIndex(0, 0));
    try testing.expectEqual(@as(?usize, null), checkedDupIndex(0, 1024));
    try testing.expectEqual(@as(?usize, 0), checkedDupIndex(1, 1));
    try testing.expectEqual(@as(?usize, null), checkedDupIndex(2, 1));
    try testing.expectEqual(@as(?usize, 15), checkedDupIndex(16, 16));
    try testing.expectEqual(@as(?usize, 254), checkedDupIndex(255, 1024));
    try testing.expectEqual(@as(?usize, null), checkedDupIndex(255, 254));

    try testing.expectEqual(@as(?usize, null), checkedSwapIndex(0, 0));
    try testing.expectEqual(@as(?usize, null), checkedSwapIndex(0, 1024));
    try testing.expectEqual(@as(?usize, null), checkedSwapIndex(1, 1));
    try testing.expectEqual(@as(?usize, 1), checkedSwapIndex(1, 2));
    try testing.expectEqual(@as(?usize, 16), checkedSwapIndex(16, 17));
    try testing.expectEqual(@as(?usize, null), checkedSwapIndex(255, 255));
    try testing.expectEqual(@as(?usize, 255), checkedSwapIndex(255, 256));
}

test "verified_ops: checkedCapacityAdd never wraps and honors the limit" {
    const max = std.math.maxInt(usize);
    try testing.expectEqual(@as(?usize, 0), checkedCapacityAdd(0, 0, 0));
    try testing.expectEqual(@as(?usize, 10), checkedCapacityAdd(4, 6, 10));
    try testing.expectEqual(@as(?usize, null), checkedCapacityAdd(4, 7, 10));
    try testing.expectEqual(@as(?usize, null), checkedCapacityAdd(1, max, max));
    try testing.expectEqual(@as(?usize, null), checkedCapacityAdd(max - 1, 2, max));
    try testing.expectEqual(@as(?usize, max), checkedCapacityAdd(max - 1, 1, max));
    try testing.expectEqual(@as(?usize, null), checkedCapacityAdd(512, max - 1, 1 << 30));
}

test "verified_ops: requestTypeFollows is strict" {
    try testing.expect(requestTypeFollows(0, 1));
    try testing.expect(requestTypeFollows(0, 255));
    try testing.expect(!requestTypeFollows(0, 0));
    try testing.expect(!requestTypeFollows(1, 0));
    try testing.expect(!requestTypeFollows(255, 255));
}

test "verified_ops: chargeGasChecked pays exactly or refuses, for i32 and i64" {
    inline for (.{ i32, i64 }) |GasType| {
        const max: GasType = std.math.maxInt(GasType);
        try testing.expectEqual(@as(?GasType, 0), chargeGasChecked(GasType, 0, 0));
        try testing.expectEqual(@as(?GasType, null), chargeGasChecked(GasType, 0, 1));
        try testing.expectEqual(@as(?GasType, 0), chargeGasChecked(GasType, 100, 100));
        try testing.expectEqual(@as(?GasType, null), chargeGasChecked(GasType, 100, 101));
        try testing.expectEqual(@as(?GasType, 0), chargeGasChecked(GasType, max, @intCast(max)));
        try testing.expectEqual(@as(?GasType, null), chargeGasChecked(GasType, max, @as(u64, @intCast(max)) + 1));
        try testing.expectEqual(@as(?GasType, null), chargeGasChecked(GasType, max, std.math.maxInt(u64)));
        try testing.expectEqual(@as(?GasType, null), chargeGasChecked(GasType, -1, 0));
        try testing.expectEqual(@as(?GasType, null), chargeGasChecked(GasType, std.math.minInt(GasType), 0));
    }
    // A cost that fits u32 but not i32 is refused, not narrowed.
    try testing.expectEqual(@as(?i32, null), chargeGasChecked(i32, std.math.maxInt(i32), 1 << 31));
}

test "verified_ops: saturatingGasSum never wraps" {
    const max = std.math.maxInt(u64);
    try testing.expectEqual(@as(u64, 5), saturatingGasSum(2, 3));
    try testing.expectEqual(@as(u64, max), saturatingGasSum(max, 1));
    try testing.expectEqual(@as(u64, max), saturatingGasSum(max, max));
    try testing.expectEqual(@as(?i64, null), chargeGasChecked(i64, std.math.maxInt(i64), saturatingGasSum(max, 3)));
}

test "verified_ops: checkedBlobGasCost rejects overflow instead of clamping" {
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(?u256, 0), checkedBlobGasCost(0, max));
    try testing.expectEqual(@as(?u256, max), checkedBlobGasCost(1, max));
    try testing.expectEqual(@as(?u256, null), checkedBlobGasCost(2, max));
    try testing.expectEqual(@as(?u256, 131072 * 7), checkedBlobGasCost(131072, 7));
    // 2^17 * 2^239 = 2^256 overflows; one less fits.
    try testing.expectEqual(@as(?u256, null), checkedBlobGasCost(131072, @as(u256, 1) << 239));
    try testing.expectEqual(
        @as(?u256, 131072 * ((@as(u256, 1) << 239) - 1)),
        checkedBlobGasCost(131072, (@as(u256, 1) << 239) - 1),
    );
}

test "verified_ops: pcTypeWidthBits accounts for the 33-byte headroom" {
    try testing.expectEqual(@as(u8, 8), pcTypeWidthBits(0, false));
    try testing.expectEqual(@as(u8, 8), pcTypeWidthBits(222, false));
    try testing.expectEqual(@as(u8, 12), pcTypeWidthBits(223, false));
    try testing.expectEqual(@as(u8, 12), pcTypeWidthBits(255, false));
    try testing.expectEqual(@as(u8, 12), pcTypeWidthBits(4062, false));
    try testing.expectEqual(@as(u8, 16), pcTypeWidthBits(4063, false));
    try testing.expectEqual(@as(u8, 16), pcTypeWidthBits(49152, false));
    try testing.expectEqual(@as(u8, 16), pcTypeWidthBits(65502, false));
    try testing.expectEqual(@as(u8, 32), pcTypeWidthBits(65503, false));
    try testing.expectEqual(@as(u8, 32), pcTypeWidthBits(65535, false));
    try testing.expectEqual(@as(u8, 32), pcTypeWidthBits(std.math.maxInt(u32), false));
    try testing.expectEqual(@as(u8, 32), pcTypeWidthBits(1, true));
    try testing.expectEqual(@as(u8, 32), pcTypeWidthBits(49152, true));
}

test "verified_ops: codeFitsPc is exact at every boundary and never wraps" {
    try testing.expect(codeFitsPc(222, std.math.maxInt(u8)));
    try testing.expect(!codeFitsPc(223, std.math.maxInt(u8)));
    try testing.expect(codeFitsPc(65502, std.math.maxInt(u16)));
    try testing.expect(!codeFitsPc(65503, std.math.maxInt(u16)));
    try testing.expect(codeFitsPc(65503, std.math.maxInt(u32)));
    try testing.expect(codeFitsPc(std.math.maxInt(u32) - 33, std.math.maxInt(u32)));
    try testing.expect(!codeFitsPc(std.math.maxInt(u32) - 32, std.math.maxInt(u32)));
    try testing.expect(!codeFitsPc(std.math.maxInt(u64), std.math.maxInt(u32)));
    try testing.expect(!codeFitsPc(std.math.maxInt(u64), std.math.maxInt(u64)));
    try testing.expect(!codeFitsPc(0, 32));
    try testing.expect(codeFitsPc(0, 33));
}

test "verified_ops: saturatingMinStackU16 and saturatingMaxStackU16 are total" {
    try testing.expectEqual(@as(u16, 0), saturatingMinStackU16(0));
    try testing.expectEqual(@as(u16, 0), saturatingMinStackU16(7));
    try testing.expectEqual(@as(u16, 6), saturatingMinStackU16(-6));
    try testing.expectEqual(@as(u16, 65535), saturatingMinStackU16(-65535));
    try testing.expectEqual(@as(u16, 65535), saturatingMinStackU16(-65536));
    try testing.expectEqual(@as(u16, 65535), saturatingMinStackU16(-65538));
    try testing.expectEqual(@as(u16, 65535), saturatingMinStackU16(std.math.minInt(i32)));
    try testing.expectEqual(@as(u16, 0), saturatingMaxStackU16(-3));
    try testing.expectEqual(@as(u16, 1024), saturatingMaxStackU16(1024));
    try testing.expectEqual(@as(u16, 65535), saturatingMaxStackU16(65536));
    try testing.expectEqual(@as(u16, 65535), saturatingMaxStackU16(std.math.maxInt(i32)));
}

test "verified_ops: stackEffectStep saturates at both ends of i32" {
    const step = stackEffectStep(0, 6, 0);
    try testing.expectEqual(@as(i32, -6), step.low);
    try testing.expectEqual(@as(i32, -6), step.high);
    const floor = stackEffectStep(std.math.minInt(i32) + 2, 17, 1);
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), floor.low);
    try testing.expectEqual(@as(i32, std.math.minInt(i32) + 1), floor.high);
    const ceiling = stackEffectStep(std.math.maxInt(i32), 0, 1);
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), ceiling.high);
}

test "verified_ops: expGasByteLenFast matches expGasByteLenRef on boundary values" {
    const cases = [_]u256{
        0,
        1,
        0xFF,
        0x100,
        0xFFFF,
        0x10000,
        (@as(u256, 1) << 128) - 1,
        @as(u256, 1) << 128,
        @as(u256, 1) << 255,
        std.math.maxInt(u256),
    };
    for (cases) |e| {
        try testing.expectEqual(expGasByteLenRef(e), expGasByteLenFast(e));
    }
}

test "verified_ops: signextendFast matches signextendRef on boundary values" {
    const exts = [_]u256{ 0, 1, 7, 15, 30, 31, 32, 255, std.math.maxInt(u256) };
    const vals = [_]u256{
        0,
        0x7F,
        0x80,
        0xFF,
        0x7FFF,
        0x8000,
        (@as(u256, 1) << 255),
        std.math.maxInt(u256),
        0x123456789ABCDEF0,
    };
    for (exts) |ext| {
        for (vals) |v| {
            try testing.expectEqual(signextendRef(ext, v), signextendFast(ext, v));
        }
    }
}

test "verified_ops: sarFast matches sarRef on boundary values" {
    const shifts = [_]u256{ 0, 1, 7, 64, 128, 254, 255, 256, 512, std.math.maxInt(u256) };
    const vals = [_]u256{ 0, 1, 0x7FFF, (@as(u256, 1) << 255), (@as(u256, 1) << 255) | 1, std.math.maxInt(u256) };
    for (shifts) |sh| {
        for (vals) |v| {
            try testing.expectEqual(sarRef(sh, v), sarFast(sh, v));
        }
    }
}

test "verified_ops: blockStackGuardFast matches blockStackGuardRef exhaustively on edges" {
    const sizes = [_]u32{ 0, 1, 2, 10, 512, 1022, 1023, 1024 };
    const mins = [_]u16{ 0, 1, 2, 16, 1024, 1025, 2000 };
    const maxs = [_]u16{ 0, 1, 2, 16, 1024, 1025, 2000 };
    for (sizes) |s| {
        for (mins) |mn| {
            for (maxs) |mx| {
                try testing.expectEqual(
                    blockStackGuardRef(s, mn, mx, 1024),
                    blockStackGuardFast(s, mn, mx, 1024),
                );
            }
        }
    }
}

test "verified_ops: blockStackGuardSpan on blockEntrySpan matches blockStackGuardRef" {
    // Every size up to past the capacity, against requirements around the edges,
    // including blocks no height satisfies (span 0).
    const mins = [_]u16{ 0, 1, 2, 16, 1023, 1024, 1025, 2000, 0xFFFF };
    const maxs = [_]u16{ 0, 1, 2, 16, 1023, 1024, 1025, 2000, 0xFFFF };
    for (mins) |mn| {
        for (maxs) |mx| {
            const span = blockEntrySpan(mn, mx, 1024);
            try testing.expect(span <= 1025);
            try testing.expectEqual(@as(u32, mn) + mx > 1024, span == 0);
            var size: u32 = 0;
            while (size <= 1100) : (size += 1) {
                try testing.expectEqual(blockStackGuardRef(size, mn, mx, 1024), blockStackGuardSpan(size, mn, span));
            }
            for ([_]u32{ 0xFFFF, 0x10000, 0x7FFF_FFFF, 0xFFFF_FFFF }) |far| {
                try testing.expectEqual(blockStackGuardRef(far, mn, mx, 1024), blockStackGuardSpan(far, mn, span));
            }
        }
    }
    // The empty block accepts every height from 0 to the capacity.
    try testing.expectEqual(@as(u16, 1025), blockEntrySpan(0, 0, 1024));
    try testing.expectEqual(@as(u16, 1), blockEntrySpan(4095, 0, 4095));
    try testing.expectEqual(@as(u16, 0), blockEntrySpan(4095, 1, 4095));
}

test "verified_ops: checkMemoryBoundsFast matches checkMemoryBoundsRef" {
    const offsets = [_]u256{ 0, 1, 0xFFFFDF, 0xFFFFE0, 0xFFFFFE, 0xFFFFFF, 0x1000000, std.math.maxInt(u64), std.math.maxInt(u256) };
    const sizes = [_]u64{ 0, 1, 32, 64, 0xFFFFFF, 0x1000000, std.math.maxInt(u64) };
    for (offsets) |o| {
        for (sizes) |s| {
            try testing.expectEqual(
                checkMemoryBoundsRef(o, s, 0xFFFFFF),
                checkMemoryBoundsFast(o, s, 0xFFFFFF),
            );
        }
    }
}

test "verified_ops: isValidJumpdestBytes skips PUSH immediates and truncated PUSH" {
    // PUSH1 0x5b (fake JUMPDEST inside immediate), JUMPDEST (real at pc=2), PUSH32 truncated at pc=3
    const code = [_]u8{ 0x60, 0x5b, 0x5b, 0x7f, 0x5b };
    try testing.expect(!isValidJumpdestBytes(&code, code.len, 0));
    try testing.expect(!isValidJumpdestBytes(&code, code.len, 1));
    try testing.expect(isValidJumpdestBytes(&code, code.len, 2));
    try testing.expect(!isValidJumpdestBytes(&code, code.len, 3));
    try testing.expect(!isValidJumpdestBytes(&code, code.len, 4));
    try testing.expect(!isValidJumpdestBytes(&code, code.len, 5));
}

test "verified_ops: bsearchJumpTableU32 finds present and rejects absent PCs" {
    const pcs = [_]u32{ 2, 7, 19, 42, 100 };
    try testing.expect(bsearchJumpTableU32(&pcs, pcs.len, 2));
    try testing.expect(bsearchJumpTableU32(&pcs, pcs.len, 19));
    try testing.expect(bsearchJumpTableU32(&pcs, pcs.len, 100));
    try testing.expect(!bsearchJumpTableU32(&pcs, pcs.len, 0));
    try testing.expect(!bsearchJumpTableU32(&pcs, pcs.len, 8));
    try testing.expect(!bsearchJumpTableU32(&pcs, pcs.len, 101));
    try testing.expect(!bsearchJumpTableU32(&pcs, 0, 2));
}

test "verified_ops: copyEvmBytes and stack fused top operations" {
    const src = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    var dst = [_]u8{ 0, 0, 0, 0 };
    copyEvmBytes(&dst, &src, src.len);
    try testing.expectEqualSlices(u8, &src, &dst);

    var stack = [_]u256{ 10, 20 };
    stackPushAddTop(&stack[0], 5);
    try testing.expectEqual(@as(u256, 15), stack[0]);
    stackSwap1Top(&stack);
    try testing.expectEqual(@as(u256, 20), stack[0]);
    try testing.expectEqual(@as(u256, 15), stack[1]);
}

test "verified_ops: mulmodDirect matches mulmodRef on boundary values" {
    const max = std.math.maxInt(u256);
    const values = [_]u256{
        0,
        1,
        2,
        3,
        0xFFFF_FFFF_FFFF_FFFF,
        1 << 64,
        (1 << 64) + 1,
        1 << 127,
        1 << 128,
        (1 << 128) - 1,
        1 << 255,
        (1 << 255) - 1,
        max,
        max - 1,
        max - 2,
        // The secp256k1 field prime and the BN254 scalar field prime.
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F,
        0x30644E72E131A029B85045B68181585D2833E84879B9709143E1F593F0000001,
    };
    for (values) |a| {
        for (values) |b| {
            for (values) |modulus| {
                try std.testing.expectEqual(mulmodRef(a, b, modulus), mulmodDirect(a, b, modulus));
                if (mulmodFitsU64(a, b, modulus)) {
                    const narrow = mulmodU64(@truncate(a), @truncate(b), @truncate(modulus));
                    try std.testing.expectEqual(mulmodDirect(a, b, modulus), @as(u256, narrow));
                }
            }
        }
    }
    try std.testing.expectEqual(@as(u256, 0), mulmodDirect(max, max, 0));
    try std.testing.expectEqual(@as(u256, 0), mulmodDirect(max, max, 1));
    // (2^256 - 1)^2 mod 2^255 = 1: the high half of the product is needed.
    try std.testing.expectEqual(@as(u256, 1), mulmodDirect(max, max, 1 << 255));
}

test "verified_ops: addmodReduced matches addmodRef on reduced operands" {
    const max = std.math.maxInt(u256);
    const values = [_]u256{
        0,
        1,
        2,
        0xFFFF_FFFF_FFFF_FFFF,
        1 << 64,
        (1 << 128) - 1,
        1 << 128,
        (1 << 192) + 1,
        (1 << 255) - 1,
        1 << 255,
        (1 << 255) + 1,
        max - 1,
        max,
        // The secp256k1 field prime and the BN254 scalar field prime.
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F,
        0x30644E72E131A029B85045B68181585D2833E84879B9709143E1F593F0000001,
    };
    var reduced_cases: usize = 0;
    var carry_cases: usize = 0;
    for (values) |a| {
        for (values) |b| {
            for (values) |modulus| {
                if (!addmodOperandsReduced(a, b, modulus)) continue;
                reduced_cases += 1;
                if (@addWithOverflow(a, b)[1] != 0) carry_cases += 1;
                try testing.expectEqual(addmodRef(a, b, modulus), addmodReduced(a, b, modulus));
            }
        }
    }
    // The table reaches both the plain path and the path whose sum needs bit 256.
    try testing.expect(reduced_cases > 500);
    try testing.expect(carry_cases > 20);

    // The guard refuses a zero modulus and every operand that is not reduced.
    try testing.expect(!addmodOperandsReduced(0, 0, 0));
    try testing.expect(addmodOperandsReduced(0, 0, 1));
    try testing.expect(!addmodOperandsReduced(1, 0, 1));
    try testing.expect(!addmodOperandsReduced(0, max, max));
    try testing.expect(addmodOperandsReduced(max - 1, max - 1, max));

    // modulus == 1 admits only 0 + 0; modulus == maxInt wraps a carried sum.
    try testing.expectEqual(@as(u256, 0), addmodReduced(0, 0, 1));
    try testing.expectEqual(max - 2, addmodReduced(max - 1, max - 1, max));
    try testing.expectEqual(@as(u256, 0), addmodReduced(1, max - 1, max));
    try testing.expectEqual(max - 1, addmodReduced(0, max - 1, max));
    // a + b == modulus exactly, and a sum of 2^256 + 1 that carries out of 256 bits.
    try testing.expectEqual(@as(u256, 0), addmodReduced(3, 4, 7));
    try testing.expectEqual(@as(u256, (1 << 255) - 1), addmodReduced(1 << 255, (1 << 255) + 1, (1 << 255) + 2));
    // The reference itself: zero modulus, and a sum that needs 257 bits.
    try testing.expectEqual(@as(u256, 0), addmodRef(max, max, 0));
    try testing.expectEqual(@as(u256, 0), addmodRef(max, max, max));
    try testing.expectEqual(@as(u256, 2), addmodRef(max, 2, max));
}

test "verified_ops: addmodReduced matches addmodRef over a seeded sweep" {
    var prng = std.Random.DefaultPrng.init(0x5eed_add0_0d00_0001);
    const random = prng.random();
    var carry_cases: usize = 0;
    for (0..200_000) |round| {
        // Moduli of every limb count; every fourth has its top bit set, which is
        // where two reduced addends can carry out of 256 bits.
        const limb_count = 1 + random.uintLessThan(u8, 4);
        var modulus: u256 = random.int(u256) >> @intCast(64 * @as(u16, 4 - limb_count));
        if (round % 4 == 0) modulus |= @as(u256, 1) << 255;
        if (modulus == 0) modulus = 1;
        const a = switch (round % 3) {
            0 => random.int(u256) % modulus,
            1 => modulus - 1,
            else => modulus - 1 - (random.int(u64) % modulus),
        };
        const b = if (round % 5 == 0) modulus - 1 else random.int(u256) % modulus;
        try testing.expect(addmodOperandsReduced(a, b, modulus));
        if (@addWithOverflow(a, b)[1] != 0) carry_cases += 1;
        const want: u256 = @intCast((@as(u512, a) + @as(u512, b)) % modulus);
        try testing.expectEqual(want, addmodReduced(a, b, modulus));
        try testing.expectEqual(want, addmodRef(a, b, modulus));
    }
    try testing.expect(carry_cases > 1000);
}

test "verified_ops: expBySquaring matches expRef at exponent limb boundaries" {
    const max = std.math.maxInt(u256);
    const bases = [_]u256{
        0,
        1,
        2,
        3,
        10,
        0xFFFF_FFFF_FFFF_FFFF,
        1 << 64,
        (1 << 128) + 1,
        1 << 255,
        0x123456789ABCDEF0FEDCBA9876543210_0F1E2D3C4B5A69788796A5B4C3D2E1F1,
        0x123456789ABCDEF0FEDCBA9876543210_0F1E2D3C4B5A69788796A5B4C3D2E1F0,
        max - 1,
        max,
    };
    const exponents = [_]u256{
        0,
        1,
        2,
        3,
        255,
        256,
        (1 << 63) - 1,
        1 << 63,
        (1 << 64) - 1,
        1 << 64,
        (1 << 64) + 1,
        (1 << 127) + 1,
        (1 << 128) - 1,
        1 << 128,
        (1 << 128) + (1 << 63),
        (1 << 192) - 1,
        1 << 192,
        (1 << 192) + 1,
        (1 << 255) - 1,
        1 << 255,
        (1 << 255) + 1,
        max - 1,
        max,
    };
    for (bases) |base| {
        for (exponents) |exponent| {
            try testing.expectEqual(expRef(base, exponent), expBySquaring(base, exponent));
        }
    }
    // Known values, independent of expRef.
    try testing.expectEqual(@as(u256, 1), expBySquaring(0, 0));
    try testing.expectEqual(@as(u256, 0), expBySquaring(0, max));
    try testing.expectEqual(@as(u256, 1), expBySquaring(1, max));
    try testing.expectEqual(@as(u256, 1), expBySquaring(max, 1 << 64));
    try testing.expectEqual(max, expBySquaring(max, (1 << 64) + 1));
    try testing.expectEqual(@as(u256, 1) << 255, expBySquaring(2, 255));
    try testing.expectEqual(@as(u256, 0), expBySquaring(2, 256));
    try testing.expectEqual(@as(u256, 0), expBySquaring(2, 1 << 64));
    try testing.expectEqual(@as(u256, 1_000_000_000_000_000_000), expBySquaring(10, 18));
    // An odd base is a unit modulo 2^256 whose order divides 2^254.
    try testing.expectEqual(@as(u256, 1), expBySquaring(3, 1 << 254));
    try testing.expectEqual(@as(u256, 3), expBySquaring(3, (1 << 254) + 1));
}

test "verified_ops: expBySquaring matches a plain multiplication loop and expRef over a seeded sweep" {
    var prng = std.Random.DefaultPrng.init(0x5eed_e4b0_0e00_0001);
    const random = prng.random();
    // Small exponents against repeated multiplication.
    for (0..2_000) |_| {
        const base = random.int(u256);
        const exponent = random.uintLessThan(u16, 600);
        var want: u256 = 1;
        for (0..exponent) |_| want *%= base;
        try testing.expectEqual(want, expBySquaring(base, exponent));
    }
    // Exponents of every bit length against the 256-bit shift loop.
    for (0..20_000) |round| {
        const base = if (round % 7 == 0) random.int(u256) | 1 else random.int(u256);
        const bit_length = random.uintLessThan(u16, 257);
        const exponent: u256 = if (bit_length == 0) 0 else random.int(u256) >> @intCast(256 - bit_length);
        try testing.expectEqual(expRef(base, exponent), expBySquaring(base, exponent));
    }
    // Sparse exponents: one or two set bits anywhere, which leaves whole limbs zero.
    for (0..256) |high| {
        const base = random.int(u256) | 1;
        const low = random.uintLessThan(u16, 256);
        const exponent = (@as(u256, 1) << @intCast(high)) | (@as(u256, 1) << @intCast(low));
        try testing.expectEqual(expRef(base, exponent), expBySquaring(base, exponent));
    }
}

test "verified_ops: pushDivU64 matches pushDivRef and keeps the operand order" {
    const max = std.math.maxInt(u256);
    const dividends = [_]u64{ 0, 1, 2, 7, 1 << 32, (1 << 63) + 5, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    const divisors = [_]u256{
        0,                  1,        2,             3,        7,
        1 << 32,            1 << 63,  (1 << 64) - 1, 1 << 64,  (1 << 64) + 1,
        @as(u256, 5) << 64, 1 << 128, 1 << 192,      1 << 255, max,
    };
    for (dividends) |dividend| {
        for (divisors) |divisor| {
            try std.testing.expectEqual(pushDivRef(dividend, divisor), @as(u256, pushDivU64(dividend, divisor)));
        }
        // Dividing by itself gives 1, except 0 / 0 = 0.
        try std.testing.expectEqual(@as(u64, @intFromBool(dividend != 0)), pushDivU64(dividend, dividend));
    }
    // The pushed value is the dividend: PUSH 100, DIV over a stack top of 7 is 100 / 7.
    try std.testing.expectEqual(@as(u64, 14), pushDivU64(100, 7));
    try std.testing.expectEqual(@as(u64, 0), pushDivU64(7, 100));
}

test "verified_ops: slot bitmap takes the lowest free slot and releases it again" {
    // 256 slots in four words: all free, none past the end.
    var words: [4]u64 = undefined;
    for (&words, 0..) |*word, index| word.* = slotBitmapFullWord(256, index);
    for (words) |word| try std.testing.expectEqual(~@as(u64, 0), word);
    try std.testing.expectEqual(@as(u64, 0), slotBitmapFullWord(256, 4));
    try std.testing.expectEqual(@as(u64, 0b111), slotBitmapFullWord(3, 0));
    try std.testing.expectEqual(@as(u64, 0), slotBitmapFullWord(3, 1));
    try std.testing.expectEqual(@as(u64, 1), slotBitmapFullWord(65, 1));

    var word: u64 = ~@as(u64, 0);
    var expected: usize = 0;
    while (slotBitmapLowest(word)) |slot| : (expected += 1) {
        try std.testing.expectEqual(expected, @as(usize, slot));
        const taken = slotBitmapTake(word, slot);
        try std.testing.expectEqual(@popCount(word) - 1, @popCount(taken));
        try std.testing.expectEqual(word, slotBitmapRelease(taken, slot));
        word = taken;
    }
    try std.testing.expectEqual(@as(usize, 64), expected);
    try std.testing.expectEqual(@as(?u6, null), slotBitmapLowest(0));
    // A slot index selects its bit modulo 64, whatever word it lives in.
    try std.testing.expectEqual(slotBitmapMask(5), slotBitmapMask(64 + 5));
}

test "W3-12: jumpTableInterpolationIndex stays in bounds where a 32-bit product wraps" {
    const max = std.math.maxInt(u32);
    // 0xFFFF_FFFE * 0xFFFF_FFFF wraps a 32-bit product to 2; the 64-bit one does not,
    // and dividing it by a range equal to the length gives the offset back.
    try testing.expectEqual(@as(u64, max - 1), jumpTableInterpolationIndex(max - 1, max, max));
    // A range one below the length: floor(0xFFFF_FFFD * 0xFFFF_FFFF / 0xFFFF_FFFE).
    try testing.expectEqual(@as(u64, max - 2), jumpTableInterpolationIndex(max - 2, max, max - 1));
    try testing.expectEqual(@as(u64, 0x8000_0000), jumpTableInterpolationIndex(0x8000_0000, max, max));
    // 65_536 * 65_536 is exactly 2^32: a 32-bit product is 0 and would pick entry 0.
    try testing.expectEqual(@as(u64, 32_768), jumpTableInterpolationIndex(65_536, 65_536, 131_072));
    try testing.expectEqual(@as(u64, 0), jumpTableInterpolationIndex(0, max, max));
}

test "W3-12: jumpTableInterpolationIndex clamps out-of-range targets and degenerate tables" {
    try testing.expectEqual(@as(u64, 0), jumpTableInterpolationIndex(7, 0, 100));
    try testing.expectEqual(@as(u64, 9), jumpTableInterpolationIndex(100, 10, 100));
    try testing.expectEqual(@as(u64, 9), jumpTableInterpolationIndex(std.math.maxInt(u32), 10, 100));
    try testing.expectEqual(@as(u64, 9), jumpTableInterpolationIndex(5, 10, 0));
    try testing.expectEqual(@as(u64, 0), jumpTableInterpolationIndex(0, 1, 1));
}

test "W3-12: jumpTableInterpolationIndex is below len for every in-range target" {
    var prng = std.Random.DefaultPrng.init(0x5733_1200);
    const random = prng.random();
    for (0..20_000) |_| {
        const len = random.int(u32) | 1;
        const pc_range = random.int(u32) | 1;
        const target_offset = random.uintLessThan(u32, pc_range);
        const index = jumpTableInterpolationIndex(target_offset, len, pc_range);
        try testing.expect(index < len);
        const exact = (@as(u128, target_offset) * len) / pc_range;
        try testing.expectEqual(@as(u128, index), exact);
    }
}

test "verified_ops: Wave 5 addmod64Reduced, divFastPath, remFastPath, expSpecialFast, limb byteFast" {
    // Exhaustive BYTE index 0..32 + wide index on patterned 256-bit word.
    const word: u256 = 0x0123456789abcdef_fedcba9876543210_1122334455667788_99aabbccddeeff00;
    for (0..35) |idx| {
        try testing.expectEqual(byteRef(idx, word), byteFast(idx, word));
    }
    try testing.expectEqual(@as(u256, 0), byteFast(std.math.maxInt(u256), word));

    // addmod64Reduced including a + b >= 2^64 carry cases.
    const max64 = std.math.maxInt(u64);
    const mod_cases = [_]u64{ 2, 3, 7, 1 << 63, max64 - 1, max64 };
    for (mod_cases) |m| {
        const vals = [_]u64{ 0, 1, m - 1, m >> 1 };
        for (vals) |a| {
            for (vals) |b| {
                const want: u64 = @intCast((@as(u128, a) + @as(u128, b)) % @as(u128, m));
                try testing.expectEqual(want, addmod64Reduced(a, b, m));
            }
        }
    }

    // divFastPath / remFastPath: every power of 2 (0..255) and quotient-1 boundaries.
    const max256 = std.math.maxInt(u256);
    for (0..256) |k| {
        const d: u256 = @as(u256, 1) << @intCast(k);
        for ([_]u256{ 0, 1, d - 1, d, d +% 1, word, max256 }) |n| {
            try testing.expectEqual(n / d, divFastPath(n, d).?);
            try testing.expectEqual(n % d, remFastPath(n, d).?);
        }
    }
    // Quotient-1 non-power-of-two cases (including MSB-set divisors where 2*d overflows u256).
    const q1_ds = [_]u256{ 3, 1_000_000_000_000_000_000, (@as(u256, 1) << 128) + 7, (@as(u256, 1) << 255) + 1, max256 };
    for (q1_ds) |d| {
        try testing.expectEqual(@as(?u256, 1), divFastPath(d, d));
        try testing.expectEqual(@as(?u256, 0), remFastPath(d, d));
        const hi = if (d <= (max256 >> 1)) (d * 2) - 1 else max256;
        try testing.expectEqual(@as(?u256, 1), divFastPath(hi, d));
        try testing.expectEqual(@as(?u256, hi - d), remFastPath(hi, d));
        if (d <= (max256 >> 1)) {
            try testing.expectEqual(@as(?u256, null), divFastPath(d * 2, d));
            try testing.expectEqual(@as(?u256, null), remFastPath(d * 2, d));
        }
    }

    // expSpecialFast: 0, 1, maxInt, 2^k, even^>=256 vs expRef.
    const special_bases = [_]u256{ 0, 1, 2, 4, 6, 10, @as(u256, 1) << 96, @as(u256, 1) << 255, max256 - 1, max256 };
    const special_exps = [_]u256{ 0, 1, 2, 3, 127, 128, 255, 256, 257, @as(u256, 1) << 64, max256 };
    for (special_bases) |b| {
        for (special_exps) |e| {
            if (expSpecialFast(b, e)) |fast| {
                try testing.expectEqual(expRef(b, e), fast);
            }
        }
    }
    try testing.expectEqual(@as(?u256, null), expSpecialFast(3, 5));
    try testing.expectEqual(@as(?u256, null), expSpecialFast(10, 18));
}
