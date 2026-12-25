//! C-ABI export harness for direct LLVM 20 IR formal verification (`zig build verify-ir`).
//!
//! Compiles Guillotine's actual `src/core/verified_ops.zig` functions under `-fllvm -OReleaseFast`
//! to LLVM 20 IR (`.ll`), where `verify/llvm/llvm_ir_verify.py` verifies every `<name>_ref` vs
//! `<name>_fast` pair for:
//!   1. Bit-exact functional equivalence across ALL inputs (256-bit bitvectors).
//!   2. Zero LLVM poison / UB under `-OReleaseFast` (Alive2 value-level poison semantics).
const std = @import("std");
const ops = @import("verified_ops");
const fused = @import("fused_limb_ops");
const fast_lz = @import("fast_lz");
const fork_gas = @import("fork_gas");
const arb_chain_config = @import("arb_chain_config");
const jit_options = @import("jit_options");
const crypto = @import("crypto");
const bn254_fp = crypto.bn254.FpMont;
const voltaire = @import("voltaire");

/// 256-bit ABI wrapper (passed via `ptr` in aarch64/x86_64 C ABI, loaded as two i128 halves).
pub const U256Abi = extern struct {
    lo: u128,
    hi: u128,
};

inline fn fromAbi(x: U256Abi) u256 {
    return (@as(u256, x.hi) << 128) | @as(u256, x.lo);
}

// ============================================================================
// 1. Memory bounds checks (dynamic size, MLOAD/MSTORE size=32, MSTORE8 size=1)
// ============================================================================

export fn check_memory_bounds_dyn_ref(offset: U256Abi, size: u64) bool {
    return ops.checkMemoryBoundsRef(fromAbi(offset), size, 0xFFFFFF);
}
export fn check_memory_bounds_dyn_fast(offset: U256Abi, size: u64) bool {
    return ops.checkMemoryBoundsFast(fromAbi(offset), size, 0xFFFFFF);
}

export fn check_memory_bounds_word32_ref(offset: U256Abi) bool {
    return ops.checkMemoryBoundsRef(fromAbi(offset), 32, 0xFFFFFF);
}
export fn check_memory_bounds_word32_fast(offset: U256Abi) bool {
    return ops.checkMemoryBoundsFast(fromAbi(offset), 32, 0xFFFFFF);
}

export fn check_memory_bounds_byte1_ref(offset: U256Abi) bool {
    return ops.checkMemoryBoundsRef(fromAbi(offset), 1, 0xFFFFFF);
}
export fn check_memory_bounds_byte1_fast(offset: U256Abi) bool {
    return ops.checkMemoryBoundsFast(fromAbi(offset), 1, 0xFFFFFF);
}

// ============================================================================
// 2. Memory word-count & word-alignment (for byte_size <= 0xFFFFFF)
// ============================================================================

export fn memory_word_count_ref(byte_size: u32) u64 {
    return ops.memoryWordCountRef(byte_size);
}
export fn memory_word_count_fast(byte_size: u32) u64 {
    return ops.memoryWordCountFast(byte_size);
}

export fn align_up_32_ref(n: u32) u32 {
    if (n > 0xFFFFFF) return 0;
    const rem = n % 32;
    return if (rem == 0) n else n + (32 - rem);
}
export fn align_up_32_fast(n: u32) u32 {
    if (n > 0xFFFFFF) return 0;
    return ops.alignUp32(n);
}

// ============================================================================
// 3. Basic-block stack guard (single unsigned range check vs two-sided check)
// ============================================================================

export fn block_stack_guard_ref(size: u32, min_stack: u16, max_stack: u16) u8 {
    return @backingInt(ops.blockStackGuardRef(size, min_stack, max_stack, 1024));
}
export fn block_stack_guard_fast(size: u32, min_stack: u16, max_stack: u16) u8 {
    return @backingInt(ops.blockStackGuardFast(size, min_stack, max_stack, 1024));
}

// ============================================================================
// 4. Dense jump table single-compare bounds check (dense_len <= maxInt(u16)+1)
// ============================================================================

export fn dense_jump_bounds_u16_ref(dest: U256Abi, dense_len_raw: u32) bool {
    const dense_len: u32 = @min(dense_len_raw, @as(u32, std.math.maxInt(u16)) + 1);
    return ops.denseJumpInBoundsRef(fromAbi(dest), dense_len, u16);
}
export fn dense_jump_bounds_u16_fast(dest: U256Abi, dense_len_raw: u32) bool {
    const dense_len: u32 = @min(dense_len_raw, @as(u32, std.math.maxInt(u16)) + 1);
    return ops.denseJumpInBoundsFast(fromAbi(dest), dense_len);
}

export fn dense_jump_bounds_u32_ref(dest: U256Abi, dense_len: u32) bool {
    return ops.denseJumpInBoundsRef(fromAbi(dest), dense_len, u32);
}
export fn dense_jump_bounds_u32_fast(dest: U256Abi, dense_len: u32) bool {
    return ops.denseJumpInBoundsFast(fromAbi(dest), dense_len);
}

// ============================================================================
// 5. Branchless 256-bit EVM arithmetic & bitwise cores (lo128 + hi128 outputs)
//    We verify both 128-bit halves (lo and hi) independently so the entire 256-bit
//    output is proven bit-exact in LLVM 20 IR!
// ============================================================================

export fn signextend_lo_ref(ext: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.signextendRef(fromAbi(ext), fromAbi(val)));
}
export fn signextend_lo_fast(ext: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.signextendFast(fromAbi(ext), fromAbi(val)));
}

export fn signextend_hi_ref(ext: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.signextendRef(fromAbi(ext), fromAbi(val)) >> 128);
}
export fn signextend_hi_fast(ext: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.signextendFast(fromAbi(ext), fromAbi(val)) >> 128);
}

export fn sar_lo_ref(shift: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.sarRef(fromAbi(shift), fromAbi(val)));
}
export fn sar_lo_fast(shift: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.sarFast(fromAbi(shift), fromAbi(val)));
}

export fn sar_hi_ref(shift: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.sarRef(fromAbi(shift), fromAbi(val)) >> 128);
}
export fn sar_hi_fast(shift: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.sarFast(fromAbi(shift), fromAbi(val)) >> 128);
}

export fn byte_lo_ref(idx: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.byteRef(fromAbi(idx), fromAbi(val)));
}
export fn byte_lo_fast(idx: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.byteFast(fromAbi(idx), fromAbi(val)));
}

export fn byte_hi_ref(idx: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.byteRef(fromAbi(idx), fromAbi(val)) >> 128);
}
export fn byte_hi_fast(idx: U256Abi, val: U256Abi) u128 {
    return @truncate(ops.byteFast(fromAbi(idx), fromAbi(val)) >> 128);
}

export fn clz_lo_ref(val: U256Abi) u128 {
    return @truncate(ops.clzRef(fromAbi(val)));
}
export fn clz_lo_fast(val: U256Abi) u128 {
    return @truncate(ops.clzFast(fromAbi(val)));
}

export fn clz_hi_ref(val: U256Abi) u128 {
    return @truncate(ops.clzRef(fromAbi(val)) >> 128);
}
export fn clz_hi_fast(val: U256Abi) u128 {
    return @truncate(ops.clzFast(fromAbi(val)) >> 128);
}

// ============================================================================
// 6. EXP exponent byte length (unrolled spec vs branchless @clz)
// ============================================================================

export fn exp_gas_byte_len_ref(exp: U256Abi) u32 {
    const v = fromAbi(exp);
    var byte_size: u32 = 0;
    inline for (0..32) |i| {
        if ((v >> @as(u8, @intCast(i * 8))) != 0) {
            byte_size = @intCast(i + 1);
        }
    }
    return byte_size;
}
export fn exp_gas_byte_len_fast(exp: U256Abi) u32 {
    return ops.expGasByteLenFast(fromAbi(exp));
}

// ============================================================================
// 7. Branchless two's-complement abs & sign application (SDIV/SMOD core)
// ============================================================================

export fn abs_two_comp_lo_ref(x: U256Abi) u128 {
    const v = fromAbi(x);
    const s: i256 = @bitCast(v);
    const r: u256 = if (s < 0) (@as(u256, 0) -% v) else v;
    return @truncate(r);
}
export fn abs_two_comp_lo_fast(x: U256Abi) u128 {
    return @truncate(ops.absTwoComp(fromAbi(x)));
}

export fn abs_two_comp_hi_ref(x: U256Abi) u128 {
    const v = fromAbi(x);
    const s: i256 = @bitCast(v);
    const r: u256 = if (s < 0) (@as(u256, 0) -% v) else v;
    return @truncate(r >> 128);
}
export fn abs_two_comp_hi_fast(x: U256Abi) u128 {
    return @truncate(ops.absTwoComp(fromAbi(x)) >> 128);
}

export fn sdiv_sign_lo_ref(top: U256Abi, sec: U256Abi, quot: U256Abi) u128 {
    const t: i256 = @bitCast(fromAbi(top));
    const s: i256 = @bitCast(fromAbi(sec));
    const q = fromAbi(quot);
    const neg = (t < 0) != (s < 0);
    const r = if (neg) (@as(u256, 0) -% q) else q;
    return @truncate(r);
}
export fn sdiv_sign_lo_fast(top: U256Abi, sec: U256Abi, quot: U256Abi) u128 {
    return @truncate(ops.sdivFromUnsignedQuotient(fromAbi(top), fromAbi(sec), fromAbi(quot)));
}

export fn sdiv_sign_hi_ref(top: U256Abi, sec: U256Abi, quot: U256Abi) u128 {
    const t: i256 = @bitCast(fromAbi(top));
    const s: i256 = @bitCast(fromAbi(sec));
    const q = fromAbi(quot);
    const neg = (t < 0) != (s < 0);
    const r = if (neg) (@as(u256, 0) -% q) else q;
    return @truncate(r >> 128);
}
export fn sdiv_sign_hi_fast(top: U256Abi, sec: U256Abi, quot: U256Abi) u128 {
    return @truncate(ops.sdivFromUnsignedQuotient(fromAbi(top), fromAbi(sec), fromAbi(quot)) >> 128);
}

export fn smod_sign_lo_ref(top: U256Abi, rem: U256Abi) u128 {
    const t: i256 = @bitCast(fromAbi(top));
    const q = fromAbi(rem);
    const r = if (t < 0) (@as(u256, 0) -% q) else q;
    return @truncate(r);
}
export fn smod_sign_lo_fast(top: U256Abi, rem: U256Abi) u128 {
    return @truncate(ops.smodFromUnsignedRem(fromAbi(top), fromAbi(rem)));
}

export fn smod_sign_hi_ref(top: U256Abi, rem: U256Abi) u128 {
    const t: i256 = @bitCast(fromAbi(top));
    const q = fromAbi(rem);
    const r = if (t < 0) (@as(u256, 0) -% q) else q;
    return @truncate(r >> 128);
}
export fn smod_sign_hi_fast(top: U256Abi, rem: U256Abi) u128 {
    return @truncate(ops.smodFromUnsignedRem(fromAbi(top), fromAbi(rem)) >> 128);
}

// ============================================================================
// 8. Synthetic Fusion Limb-Level Kernels (`src/instructions/fused_limb_ops.zig`)
// ============================================================================

inline fn wordToLimbs(w: u256) fused.Limbs {
    return .{
        @truncate(w),
        @truncate(w >> 64),
        @truncate(w >> 128),
        @truncate(w >> 192),
    };
}

inline fn limbsToWord(ls: fused.Limbs) u256 {
    return @as(u256, ls[0]) |
        (@as(u256, ls[1]) << 64) |
        (@as(u256, ls[2]) << 128) |
        (@as(u256, ls[3]) << 192);
}

export fn fused_mask_address_lo_ref(x: U256Abi) u128 {
    const mask160: u256 = (@as(u256, 1) << 160) - 1;
    return @truncate(fromAbi(x) & mask160);
}
export fn fused_mask_address_lo_fast(x: U256Abi) u128 {
    return @truncate(limbsToWord(fused.maskAddressLimbs(wordToLimbs(fromAbi(x)))));
}

export fn fused_mask_address_hi_ref(x: U256Abi) u128 {
    const mask160: u256 = (@as(u256, 1) << 160) - 1;
    return @truncate((fromAbi(x) & mask160) >> 128);
}
export fn fused_mask_address_hi_fast(x: U256Abi) u128 {
    return @truncate(limbsToWord(fused.maskAddressLimbs(wordToLimbs(fromAbi(x)))) >> 128);
}

export fn fused_eq_limbs_ref(a: U256Abi, b: U256Abi) bool {
    return fromAbi(a) == fromAbi(b);
}
export fn fused_eq_limbs_fast(a: U256Abi, b: U256Abi) bool {
    return fused.eqLimbs(wordToLimbs(fromAbi(a)), wordToLimbs(fromAbi(b)));
}

export fn fused_lt_limbs_ref(a: U256Abi, b: U256Abi) bool {
    return fromAbi(a) < fromAbi(b);
}
export fn fused_lt_limbs_fast(a: U256Abi, b: U256Abi) bool {
    return fused.ltLimbs(wordToLimbs(fromAbi(a)), wordToLimbs(fromAbi(b)));
}

export fn fused_shl_limbs_lo_ref(x: U256Abi, shift: u8) u128 {
    return @truncate(fromAbi(x) << shift);
}
export fn fused_shl_limbs_lo_fast(x: U256Abi, shift: u8) u128 {
    return @truncate(limbsToWord(fused.shlLimbs(wordToLimbs(fromAbi(x)), shift)));
}

export fn fused_shl_limbs_hi_ref(x: U256Abi, shift: u8) u128 {
    return @truncate((fromAbi(x) << shift) >> 128);
}
export fn fused_shl_limbs_hi_fast(x: U256Abi, shift: u8) u128 {
    return @truncate(limbsToWord(fused.shlLimbs(wordToLimbs(fromAbi(x)), shift)) >> 128);
}

export fn fused_shr_limbs_lo_ref(x: U256Abi, shift: u8) u128 {
    return @truncate(fromAbi(x) >> shift);
}
export fn fused_shr_limbs_lo_fast(x: U256Abi, shift: u8) u128 {
    return @truncate(limbsToWord(fused.shrLimbs(wordToLimbs(fromAbi(x)), shift)));
}

export fn fused_shr_limbs_hi_ref(x: U256Abi, shift: u8) u128 {
    return @truncate((fromAbi(x) >> shift) >> 128);
}
export fn fused_shr_limbs_hi_fast(x: U256Abi, shift: u8) u128 {
    return @truncate(limbsToWord(fused.shrLimbs(wordToLimbs(fromAbi(x)), shift)) >> 128);
}

export fn fused_sar_limbs_lo_ref(x: U256Abi, shift: u8) u128 {
    const s: i256 = @bitCast(fromAbi(x));
    return @truncate(@as(u256, @bitCast(s >> shift)));
}
export fn fused_sar_limbs_lo_fast(x: U256Abi, shift: u8) u128 {
    return @truncate(limbsToWord(fused.sarLimbs(wordToLimbs(fromAbi(x)), shift)));
}

export fn fused_sar_limbs_hi_ref(x: U256Abi, shift: u8) u128 {
    const s: i256 = @bitCast(fromAbi(x));
    return @truncate(@as(u256, @bitCast(s >> shift)) >> 128);
}
export fn fused_sar_limbs_hi_fast(x: U256Abi, shift: u8) u128 {
    return @truncate(limbsToWord(fused.sarLimbs(wordToLimbs(fromAbi(x)), shift)) >> 128);
}

export fn addmod64_reduced_ref(a: u64, b: u64, m: u64) u64 {
    if (a >= m or b >= m) return 0;
    return @intCast((@as(u128, a) + @as(u128, b)) % @as(u128, m));
}
export fn addmod64_reduced_fast(a: u64, b: u64, m: u64) u64 {
    if (a >= m or b >= m) return 0;
    return ops.addmod64Reduced(a, b, m);
}

export fn div_quot1_fast_ref(n: U256Abi, d: U256Abi) bool {
    const nv = fromAbi(n);
    const dv = fromAbi(d);
    if (dv == 0 or nv < dv) return true;
    const sum = @addWithOverflow(dv, dv);
    const lt_2d = sum[1] != 0 or nv < sum[0];
    if (!lt_2d) return true;
    // Quotient must be 1 and remainder must be nv - dv < dv.
    return (nv - dv) < dv;
}
export fn div_quot1_fast_fast(n: U256Abi, d: U256Abi) bool {
    const nv = fromAbi(n);
    const dv = fromAbi(d);
    if (dv == 0 or nv < dv) return true;
    const sum = @addWithOverflow(dv, dv);
    const lt_2d = sum[1] != 0 or nv < sum[0];
    if (!lt_2d) return true;
    const q = ops.divFastPath(nv, dv) orelse return false;
    const r = ops.remFastPath(nv, dv) orelse return false;
    return q == 1 and r == (nv - dv);
}

export fn div_pow2_fast_ref(n: U256Abi, k: u8) bool {
    const nv = fromAbi(n);
    const d: u256 = @as(u256, 1) << k;
    const q = nv >> k;
    const r = nv & (d - 1);
    return ((q << k) | r) == nv and r < d;
}
export fn div_pow2_fast_fast(n: U256Abi, k: u8) bool {
    const nv = fromAbi(n);
    const d: u256 = @as(u256, 1) << k;
    const q = ops.divFastPath(nv, d) orelse return false;
    const r = ops.remFastPath(nv, d) orelse return false;
    return ((q << k) | r) == nv and r < d;
}

export fn exp_special_pow2_lo_ref(k: u8, e: u8) u128 {
    if (k == 0 or e == 0) return 1;
    const prod: u16 = @as(u16, k) * @as(u16, e);
    const res: u256 = if (prod >= 256) 0 else @as(u256, 1) << @as(u8, @intCast(prod));
    return @truncate(res);
}
export fn exp_special_pow2_lo_fast(k: u8, e: u8) u128 {
    const base: u256 = @as(u256, 1) << k;
    const res = ops.expSpecialFast(base, e) orelse return 0;
    return @truncate(res);
}

export fn exp_special_pow2_hi_ref(k: u8, e: u8) u128 {
    if (k == 0 or e == 0) return 0;
    const prod: u16 = @as(u16, k) * @as(u16, e);
    const res: u256 = if (prod >= 256) 0 else @as(u256, 1) << @as(u8, @intCast(prod));
    return @truncate(res >> 128);
}
export fn exp_special_pow2_hi_fast(k: u8, e: u8) u128 {
    const base: u256 = @as(u256, 1) << k;
    const res = ops.expSpecialFast(base, e) orelse return 0;
    return @truncate(res >> 128);
}

// ============================================================================
// 9. JIT Lowering & Memory Safety Kernels (UB/Poison-Freedom in LLVM 20 IR)
// ============================================================================

export fn jit_mul_by_bit_lo_ref(x: U256Abi, cond: bool) u128 {
    const b: u256 = if (cond) 1 else 0;
    return @truncate(fromAbi(x) *% b);
}
export fn jit_mul_by_bit_lo_fast(x: U256Abi, cond: bool) u128 {
    const b: u64 = if (cond) 1 else 0;
    const mask: u64 = 0 -% b;
    const ls = wordToLimbs(fromAbi(x));
    return @truncate(limbsToWord(.{ ls[0] & mask, ls[1] & mask, ls[2] & mask, ls[3] & mask }));
}

export fn jit_mul_by_bit_hi_ref(x: U256Abi, cond: bool) u128 {
    const b: u256 = if (cond) 1 else 0;
    return @truncate((fromAbi(x) *% b) >> 128);
}
export fn jit_mul_by_bit_hi_fast(x: U256Abi, cond: bool) u128 {
    const b: u64 = if (cond) 1 else 0;
    const mask: u64 = 0 -% b;
    const ls = wordToLimbs(fromAbi(x));
    return @truncate(limbsToWord(.{ ls[0] & mask, ls[1] & mask, ls[2] & mask, ls[3] & mask }) >> 128);
}

export fn jit_fast_bounds_check_ref(offset: U256Abi, width: u32, length: u64) bool {
    const off = fromAbi(offset);
    if (off >= (@as(u256, 1) << 64)) return false;
    return @as(u128, @truncate(off)) + @as(u128, width) <= @as(u128, length);
}
export fn jit_fast_bounds_check_fast(offset: U256Abi, width: u32, length: u64) bool {
    const ls = wordToLimbs(fromAbi(offset));
    if ((ls[1] | ls[2] | ls[3]) != 0) return false;
    if (length < width) return false;
    return ls[0] <= length - width;
}

export fn memory_be_roundtrip_lo_ref(x: U256Abi) u128 {
    return @truncate(fromAbi(x));
}
export fn memory_be_roundtrip_lo_fast(x: U256Abi) u128 {
    const v = fromAbi(x);
    const b3 = @byteSwap(@as(u64, @truncate(v >> 192)));
    const b2 = @byteSwap(@as(u64, @truncate(v >> 128)));
    const b1 = @byteSwap(@as(u64, @truncate(v >> 64)));
    const b0 = @byteSwap(@as(u64, @truncate(v)));
    const loaded = (@as(u256, @byteSwap(b3)) << 192) |
        (@as(u256, @byteSwap(b2)) << 128) |
        (@as(u256, @byteSwap(b1)) << 64) |
        @as(u256, @byteSwap(b0));
    return @truncate(loaded);
}

export fn memory_be_roundtrip_hi_ref(x: U256Abi) u128 {
    return @truncate(fromAbi(x) >> 128);
}
export fn memory_be_roundtrip_hi_fast(x: U256Abi) u128 {
    const v = fromAbi(x);
    const b3 = @byteSwap(@as(u64, @truncate(v >> 192)));
    const b2 = @byteSwap(@as(u64, @truncate(v >> 128)));
    const b1 = @byteSwap(@as(u64, @truncate(v >> 64)));
    const b0 = @byteSwap(@as(u64, @truncate(v)));
    const loaded = (@as(u256, @byteSwap(b3)) << 192) |
        (@as(u256, @byteSwap(b2)) << 128) |
        (@as(u256, @byteSwap(b1)) << 64) |
        @as(u256, @byteSwap(b0));
    return @truncate(loaded >> 128);
}

// ============================================================================
// 10. Precompiles, L2 Fee Conservation, Arbitrum Alias & EIP-3529 Refund Cap
// ============================================================================

export fn modexp_padded_copy_len_ref(input_len: u64, start: u64, seg_len: u64) u64 {
    if (start >= input_len) return 0;
    const avail = input_len - start;
    return if (seg_len < avail) seg_len else avail;
}
export fn modexp_padded_copy_len_fast(input_len: u64, start: u64, seg_len: u64) u64 {
    if (start < input_len) {
        return @min(seg_len, input_len - start);
    }
    return 0;
}

export fn layer2_base_fee_conserved_ref(
    gas_limit_raw: u32,
    gas_used_raw: u32,
    base_fee_raw: u32,
    gas_price_raw: u32,
    l1_fee: u64,
    op_limit: u64,
    op_used_raw: u64,
) u128 {
    const gas_limit: u128 = gas_limit_raw;
    const gas_price: u128 = @max(gas_price_raw, base_fee_raw);
    _ = gas_used_raw;
    _ = op_used_raw;
    return gas_limit * gas_price + @as(u128, l1_fee) + @as(u128, op_limit);
}
export fn layer2_base_fee_conserved_fast(
    gas_limit_raw: u32,
    gas_used_raw: u32,
    base_fee_raw: u32,
    gas_price_raw: u32,
    l1_fee: u64,
    op_limit: u64,
    op_used_raw: u64,
) u128 {
    const gas_limit: u128 = gas_limit_raw;
    const gas_used: u128 = @min(gas_used_raw, gas_limit_raw);
    const base_fee: u128 = base_fee_raw;
    const gas_price: u128 = @max(gas_price_raw, base_fee_raw);
    const op_used: u128 = @min(op_used_raw, op_limit);
    const seq_vault = gas_used * (gas_price - base_fee);
    const base_vault = gas_used * base_fee;
    const refund = (gas_limit - gas_used) * gas_price + (@as(u128, op_limit) - op_used);
    return seq_vault + base_vault + @as(u128, l1_fee) + op_used + refund;
}

export fn arb_alias_roundtrip_lo_ref(addr: U256Abi) u128 {
    const mask160: u256 = (@as(u256, 1) << 160) - 1;
    return @truncate(fromAbi(addr) & mask160);
}
export fn arb_alias_roundtrip_lo_fast(addr: U256Abi) u128 {
    const raw: u160 = @truncate(fromAbi(addr));
    var a: voltaire.Address = undefined;
    std.mem.writeInt(u160, &a.bytes, raw, .big);
    const roundtrip = arb_chain_config.undoL1ToL2Alias(arb_chain_config.applyL1ToL2Alias(a));
    return @truncate(std.mem.readInt(u160, &roundtrip.bytes, .big));
}

// Transaction gas settlement: `fast` runs the production `fork_gas.settleGas` that
// `tx_runner` calls. The refund pair states the cap as `quotient * refund <= spent`;
// the gas pair then states the subtraction and the floor without `-|`, `@min` or `@max`.
export fn settle_gas_refund_ref(gas_limit: u64, gas_left: u64, refund: u64, floor: u64, eip3529_raw: u8) u64 {
    _ = floor;
    const spent: u64 = if (gas_left < gas_limit) gas_limit - gas_left else 0;
    const quotient: u64 = if (eip3529_raw != 0) 5 else 2;
    return if (@as(u128, refund) * quotient <= spent) refund else spent / quotient;
}
export fn settle_gas_refund_fast(gas_limit: u64, gas_left: u64, refund: u64, floor: u64, eip3529_raw: u8) u64 {
    return fork_gas.settleGas(gas_limit, gas_left, refund, floor, eip3529_raw != 0).refund;
}

export fn settle_gas_used_ref(gas_limit: u64, gas_left: u64, refund: u64, floor: u64, eip3529_raw: u8) u64 {
    const spent: u64 = if (gas_left < gas_limit) gas_limit - gas_left else 0;
    const cap = spent / @as(u64, if (eip3529_raw != 0) 5 else 2);
    const applied = if (refund < cap) refund else cap;
    const net = spent - applied;
    return if (net < floor) floor else net;
}
export fn settle_gas_used_fast(gas_limit: u64, gas_left: u64, refund: u64, floor: u64, eip3529_raw: u8) u64 {
    return fork_gas.settleGas(gas_limit, gas_left, refund, floor, eip3529_raw != 0).gas_used;
}

// ============================================================================
// 11. Real Production Kernels: fork_gas.sstoreCost, fast_lz.literals & flzMatch
// ============================================================================

export fn fork_gas_sstore_london_gas_ref(orig: U256Abi, curr: U256Abi, new_val: U256Abi, is_cold_raw: u8) u64 {
    const o = fromAbi(orig);
    const c = fromAbi(curr);
    const n = fromAbi(new_val);
    const is_cold = is_cold_raw != 0;
    const cold: u64 = if (is_cold) 2100 else 0;
    if (c == n) return cold + 100;
    if (o == c) return cold + (if (o == 0) @as(u64, 20000) else @as(u64, 2900));
    return cold + 100;
}
export fn fork_gas_sstore_london_gas_fast(orig: U256Abi, curr: U256Abi, new_val: U256Abi, is_cold_raw: u8) u64 {
    return fork_gas.sstoreCost(.OSAKA, fromAbi(orig), fromAbi(curr), fromAbi(new_val), is_cold_raw != 0).gas;
}

export fn fork_gas_sstore_london_refund_ref(orig: U256Abi, curr: U256Abi, new_val: U256Abi, is_cold_raw: u8) i64 {
    _ = is_cold_raw;
    const o = fromAbi(orig);
    const c = fromAbi(curr);
    const n = fromAbi(new_val);
    if (c == n) return 0;
    if (o == c) return if (o != 0 and n == 0) 4800 else 0;
    var r: i64 = 0;
    if (o != 0) {
        if (c == 0) r -= 4800 else if (n == 0) r += 4800;
    }
    if (o == n) r += if (o == 0) 19900 else 2800;
    return r;
}
export fn fork_gas_sstore_london_refund_fast(orig: U256Abi, curr: U256Abi, new_val: U256Abi, is_cold_raw: u8) i64 {
    return fork_gas.sstoreCost(.OSAKA, fromAbi(orig), fromAbi(curr), fromAbi(new_val), is_cold_raw != 0).refund;
}

export fn fast_lz_literals_u32_ref(r: u32, size: u32) u32 {
    const rem: u64 = @as(u64, r) % 32;
    const add_bytes: u64 = (@as(u64, r) / 32) * 33 + (if (rem != 0) rem + 1 else 0);
    const sum: u64 = @as(u64, size) + add_bytes;
    return if (sum > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(sum);
}
export fn fast_lz_literals_u32_fast(r: u32, size: u32) u32 {
    return fast_lz.literals(r, size);
}

export fn fast_lz_match_u32_ref(l_raw: u32, size: u32) u32 {
    const l: u32 = if (l_raw == 0) 1 else l_raw;
    const adj: u64 = @as(u64, l - 1);
    const extra: u64 = if (adj % 262 >= 6) 3 else 2;
    const sum: u64 = @as(u64, size) + 3 * (adj / 262) + extra;
    return if (sum > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(sum);
}
export fn fast_lz_match_u32_fast(l_raw: u32, size: u32) u32 {
    const l: u32 = if (l_raw == 0) 1 else l_raw;
    return fast_lz.flzMatch(l, size);
}

// ============================================================================
// 12. Wave 3 Perf Kernels: JIT Options/InlineReturn/SIGNEXTEND/ExpPow2 & BN254 FpMont
// ============================================================================

/// `flags` carries one bit per `bool` field of `jit.Options` in declaration
/// order, most significant first: bit 20 is `call_scan`, bit 0 is
/// `trampolines_nonnull`. The reference is the closed form of the packing; the
/// fast side runs the production `Options.bits`. The comptime check compares the
/// production field names, order, and types with `jit_options_flag_names`, so
/// the build fails when `Options` gains, loses, renames, reorders, or retypes a
/// field and this pair cannot go stale silently.
const jit_options_flag_names = [_][]const u8{
    "call_scan",
    "push0",
    "mcopy",
    "clz",
    "shifts",
    "revert",
    "delegatecall",
    "byzantium_stateful",
    "constantinople_stateful",
    "istanbul_stateful",
    "london_stateful",
    "cancun_stateful",
    "amsterdam_slotnum",
    "bogota_frame",
    "keccak256",
    "replay_exceptional_halts",
    "stateful",
    "instruction_budget",
    "inline_return",
    "inline_storage",
    "trampolines_nonnull",
};
const jit_options_flag_count = jit_options_flag_names.len;
comptime {
    @setEvalBranchQuota(10_000);
    const stale = "jit.Options changed: update jit_options_bits_pack_ref/_fast in verify/zig/verify_exports.zig";
    const info = @typeInfo(jit_options.Options).@"struct";
    if (info.field_names.len != jit_options_flag_count + 1) @compileError(stale);
    for (jit_options_flag_names, 0..) |name, index| {
        if (!std.mem.eql(u8, info.field_names[index], name)) @compileError(stale);
        if (info.field_types[index] != bool) @compileError(stale);
    }
    if (!std.mem.eql(u8, info.field_names[jit_options_flag_count], "exp_byte_gas")) @compileError(stale);
    if (info.field_types[jit_options_flag_count] != u8) @compileError(stale);
}
export fn jit_options_bits_pack_ref(flags: u32, exp_byte_gas: u8) u64 {
    const mask: u64 = (1 << jit_options_flag_count) - 1;
    return ((@as(u64, flags) & mask) << 8) | @as(u64, exp_byte_gas);
}
export fn jit_options_bits_pack_fast(flags: u32, exp_byte_gas: u8) u64 {
    const opts = jit_options.Options{
        .call_scan = ((flags >> 20) & 1) != 0,
        .push0 = ((flags >> 19) & 1) != 0,
        .mcopy = ((flags >> 18) & 1) != 0,
        .clz = ((flags >> 17) & 1) != 0,
        .shifts = ((flags >> 16) & 1) != 0,
        .revert = ((flags >> 15) & 1) != 0,
        .delegatecall = ((flags >> 14) & 1) != 0,
        .byzantium_stateful = ((flags >> 13) & 1) != 0,
        .constantinople_stateful = ((flags >> 12) & 1) != 0,
        .istanbul_stateful = ((flags >> 11) & 1) != 0,
        .london_stateful = ((flags >> 10) & 1) != 0,
        .cancun_stateful = ((flags >> 9) & 1) != 0,
        .amsterdam_slotnum = ((flags >> 8) & 1) != 0,
        .bogota_frame = ((flags >> 7) & 1) != 0,
        .keccak256 = ((flags >> 6) & 1) != 0,
        .replay_exceptional_halts = ((flags >> 5) & 1) != 0,
        .stateful = ((flags >> 4) & 1) != 0,
        .instruction_budget = ((flags >> 3) & 1) != 0,
        .inline_return = ((flags >> 2) & 1) != 0,
        .inline_storage = ((flags >> 1) & 1) != 0,
        .trampolines_nonnull = ((flags >> 0) & 1) != 0,
        .exp_byte_gas = exp_byte_gas,
    };
    return opts.bits();
}

export fn jit_inline_return_bounds_ref(offset: U256Abi, size: U256Abi, memory_len: u64) bool {
    const off = fromAbi(offset);
    const sz = fromAbi(size);
    if (sz == 0) return true;
    const sum: u257 = @as(u257, off) + @as(u257, sz);
    return sum <= @as(u257, memory_len);
}
export fn jit_inline_return_bounds_fast(offset: U256Abi, size: U256Abi, memory_len: u64) bool {
    const sl = wordToLimbs(fromAbi(size));
    if ((sl[1] | sl[2] | sl[3]) != 0) return false;
    if (sl[0] == 0) return true;
    const ol = wordToLimbs(fromAbi(offset));
    if ((ol[1] | ol[2] | ol[3]) != 0) return false;
    if (memory_len < sl[0]) return false;
    return ol[0] <= memory_len - sl[0];
}

export fn jit_signextend_const_w0_lo_ref(b_raw: u8, val: U256Abi) u128 {
    const b: u8 = b_raw & 7;
    return @truncate(ops.signextendRef(@as(u256, b), fromAbi(val)));
}
export fn jit_signextend_const_w0_lo_fast(b_raw: u8, val: U256Abi) u128 {
    const b: u8 = b_raw & 7;
    const bit_in_limb: u7 = @intCast((@as(u16, b) + 1) * 8);
    var lo: u64 = @truncate(fromAbi(val));
    if (bit_in_limb < 64) {
        const sh: u6 = @intCast(64 - bit_in_limb);
        lo = @bitCast(@as(i64, @bitCast(lo << sh)) >> sh);
    }
    const sign_ext: u64 = @bitCast(@as(i64, @bitCast(lo)) >> 63);
    return (@as(u128, sign_ext) << 64) | @as(u128, lo);
}

export fn jit_signextend_const_w0_hi_ref(b_raw: u8, val: U256Abi) u128 {
    const b: u8 = b_raw & 7;
    return @truncate(ops.signextendRef(@as(u256, b), fromAbi(val)) >> 128);
}
export fn jit_signextend_const_w0_hi_fast(b_raw: u8, val: U256Abi) u128 {
    const b: u8 = b_raw & 7;
    const bit_in_limb: u7 = @intCast((@as(u16, b) + 1) * 8);
    var lo: u64 = @truncate(fromAbi(val));
    if (bit_in_limb < 64) {
        const sh: u6 = @intCast(64 - bit_in_limb);
        lo = @bitCast(@as(i64, @bitCast(lo << sh)) >> sh);
    }
    const sign_ext: u64 = @bitCast(@as(i64, @bitCast(lo)) >> 63);
    return (@as(u128, sign_ext) << 64) | @as(u128, sign_ext);
}

export fn jit_x86_exp_pow2_bounds_ref(k_raw: u8, e: u64) bool {
    const k: u128 = if (k_raw == 0) 1 else k_raw;
    return @as(u128, e) * k <= 255;
}
export fn jit_x86_exp_pow2_bounds_fast(k_raw: u8, e: u64) bool {
    const k: u32 = if (k_raw == 0) 1 else k_raw;
    const max_e: u64 = 255 / k;
    return e <= max_e;
}

export fn bn254_fp_add_lo_ref(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const sum: u257 = @as(u257, av) + @as(u257, bv);
    const res: u256 = @intCast(if (sum >= bn254_fp.FP_MOD) sum - bn254_fp.FP_MOD else sum);
    return @truncate(res);
}
export fn bn254_fp_add_lo_fast(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const fa = bn254_fp.FpMont{ .value = av };
    const fb = bn254_fp.FpMont{ .value = bv };
    return @truncate(fa.add(&fb).value);
}

export fn bn254_fp_add_hi_ref(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const sum: u257 = @as(u257, av) + @as(u257, bv);
    const res: u256 = @intCast(if (sum >= bn254_fp.FP_MOD) sum - bn254_fp.FP_MOD else sum);
    return @truncate(res >> 128);
}
export fn bn254_fp_add_hi_fast(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const fa = bn254_fp.FpMont{ .value = av };
    const fb = bn254_fp.FpMont{ .value = bv };
    return @truncate(fa.add(&fb).value >> 128);
}

export fn bn254_fp_sub_lo_ref(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const res: u256 = if (av >= bv) av - bv else (av + bn254_fp.FP_MOD) - bv;
    return @truncate(res);
}
export fn bn254_fp_sub_lo_fast(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const fa = bn254_fp.FpMont{ .value = av };
    const fb = bn254_fp.FpMont{ .value = bv };
    return @truncate(fa.sub(&fb).value);
}

export fn bn254_fp_sub_hi_ref(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const res: u256 = if (av >= bv) av - bv else (av + bn254_fp.FP_MOD) - bv;
    return @truncate(res >> 128);
}
export fn bn254_fp_sub_hi_fast(a: U256Abi, b: U256Abi) u128 {
    const av = fromAbi(a);
    const bv = fromAbi(b);
    if (av >= bn254_fp.FP_MOD or bv >= bn254_fp.FP_MOD) return 0;
    const fa = bn254_fp.FpMont{ .value = av };
    const fb = bn254_fp.FpMont{ .value = bv };
    return @truncate(fa.sub(&fb).value >> 128);
}

export fn calldata_tokens_osaka_ref(len_raw: u32, zeros_raw: u32) u64 {
    const len: u64 = len_raw;
    const zeros: u64 = @min(zeros_raw, len_raw);
    const nonzeros: u64 = len - zeros;
    return zeros + nonzeros * 4;
}
export fn calldata_tokens_osaka_fast(len_raw: u32, zeros_raw: u32) u64 {
    const len: u64 = len_raw;
    const zeros: u64 = @min(zeros_raw, len_raw);
    return len * 4 - zeros * 3;
}
