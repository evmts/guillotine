//! Pure, Zean-admissible 256-bit EVM opcode kernels matching `EthLib.Execution.Evm`.
//!
//! Design constraints:
//! - Uses only Zig AIR primitives admitted by Zean (`memory`/`loops`/`call-loops` profiles):
//!   unsigned/signed comparisons, wrapping/checked/unchecked add/sub/mul, unsigned division,
//!   unsigned shifts, bitwise and/or/xor, and bitcasts.
//! - Zero allocators, zero `*anyopaque`, zero indirect calls, zero inline assembly, zero panics.
//! - Every function is verified against `ethereum/EthLib` (`EthLib.Execution.Evm`) directly on
//!   the Zean-lifted Zig 0.17.1 AIR (`verify/lean/GuillotineEthLib/`).
const std = @import("std");
const verified_ops = @import("verified_ops.zig");

/// EVM ADD (0x01): `(x + y) mod 2^256`.
pub inline fn evmAdd(x: u256, y: u256) u256 {
    return x +% y;
}

/// EVM MUL (0x02): `(x * y) mod 2^256`.
pub inline fn evmMul(x: u256, y: u256) u256 {
    return x *% y;
}

/// EVM SUB (0x03): `(x - y) mod 2^256`.
pub inline fn evmSub(x: u256, y: u256) u256 {
    return x -% y;
}

/// EVM DIV (0x04): `floor(x / y)` or `0` when `y == 0`.
pub inline fn evmDiv(x: u256, y: u256) u256 {
    if (y == 0) return 0;
    return x / y;
}

/// EVM MOD (0x06): `x mod y` or `0` when `y == 0`.
/// Expressed via unsigned division so AIR lowers to `divideUnsigned` + `mul` + `sub`.
pub inline fn evmMod(x: u256, y: u256) u256 {
    if (y == 0) return 0;
    return x -% (x / y) *% y;
}

/// EVM SDIV (0x05): signed truncating division, `0` if `y == 0`, `-2^255` on `-2^255 / -1`.
pub inline fn evmSdiv(x: u256, y: u256) u256 {
    const abs_x = verified_ops.absTwoComp(x);
    const abs_y = verified_ops.absTwoComp(y);
    return verified_ops.sdivFromUnsignedQuotient(x, y, evmDiv(abs_x, abs_y));
}

/// EVM SMOD (0x07): signed remainder with dividend sign, `0` if `y == 0`.
pub inline fn evmSmod(x: u256, y: u256) u256 {
    const abs_x = verified_ops.absTwoComp(x);
    const abs_y = verified_ops.absTwoComp(y);
    return verified_ops.smodFromUnsignedRem(x, evmMod(abs_x, abs_y));
}

/// Modular addition for already-reduced operands `a < m`, `b < m` (`m > 0`).
pub inline fn evmAddmodReduced(a: u256, b: u256, m: u256) u256 {
    const room = m - b;
    return if (a >= room) a - room else a + b;
}

/// EVM ADDMOD (0x08): `(x + y) mod m` over arbitrary-precision integers, `0` if `m == 0`.
pub inline fn evmAddmod(x: u256, y: u256, m: u256) u256 {
    if (m == 0) return 0;
    return evmAddmodReduced(evmMod(x, m), evmMod(y, m), m);
}

/// EVM MULMOD (0x09): `(x * y) mod m` over arbitrary-precision integers, `0` if `m == 0`.
/// Russian peasant modular doubling in pure `u256` (overflow-free, <= 256 iterations).
pub inline fn evmMulmod(x: u256, y: u256, m: u256) u256 {
    if (m == 0) return 0;
    var a = evmMod(x, m);
    var b = evmMod(y, m);
    var acc: u256 = 0;
    while (b != 0) {
        if ((b & 1) != 0) acc = evmAddmodReduced(acc, a, m);
        a = evmAddmodReduced(a, a, m);
        b >>= 1;
    }
    return acc;
}

/// EVM EXP (0x0a): `(base ^ exponent) mod 2^256`, with `0^0 = 1` (<= 256 iterations).
pub inline fn evmExp(base: u256, exponent: u256) u256 {
    var acc: u256 = 1;
    var b = base;
    var e = exponent;
    while (e != 0) {
        if ((e & 1) != 0) acc *%= b;
        b *%= b;
        e >>= 1;
    }
    return acc;
}

/// EVM SIGNEXTEND (0x0b): sign-extend low `byte_num + 1` bytes of `value`.
/// Uses `xor maxInt(u256)` instead of bitwise `~` so AIR stays in Zean's bitXor vocabulary.
pub inline fn evmSignextend(byte_num: u256, value: u256) u256 {
    if (byte_num >= 31) return value;
    const byte_index: u8 = @intCast(byte_num);
    const bit_index: u8 = byte_index * 8 + 7;
    const sign_bit_mask = @as(u256, 1) << bit_index;
    const value_mask = sign_bit_mask - 1;
    if ((value & sign_bit_mask) != 0) {
        return value | (value_mask ^ std.math.maxInt(u256));
    }
    return value & value_mask;
}

/// EVM LT (0x10): `1` if `x < y` (unsigned), else `0`.
pub inline fn evmLt(x: u256, y: u256) u256 {
    return if (x < y) 1 else 0;
}

/// EVM GT (0x11): `1` if `x > y` (unsigned), else `0`.
pub inline fn evmGt(x: u256, y: u256) u256 {
    return if (x > y) 1 else 0;
}

/// EVM SLT (0x12): `1` if `x < y` (two's-complement signed), else `0`.
pub inline fn evmSlt(x: u256, y: u256) u256 {
    return if (@as(i256, @bitCast(x)) < @as(i256, @bitCast(y))) 1 else 0;
}

/// EVM SGT (0x13): `1` if `x > y` (two's-complement signed), else `0`.
pub inline fn evmSgt(x: u256, y: u256) u256 {
    return if (@as(i256, @bitCast(x)) > @as(i256, @bitCast(y))) 1 else 0;
}

/// EVM EQ (0x14): `1` if `x == y`, else `0`.
pub inline fn evmEq(x: u256, y: u256) u256 {
    return if (x == y) 1 else 0;
}

/// EVM ISZERO (0x15): `1` if `x == 0`, else `0`.
pub inline fn evmIszero(x: u256) u256 {
    return if (x == 0) 1 else 0;
}

/// EVM AND (0x16).
pub inline fn evmAnd(x: u256, y: u256) u256 {
    return x & y;
}

/// EVM OR (0x17).
pub inline fn evmOr(x: u256, y: u256) u256 {
    return x | y;
}

/// EVM XOR (0x18).
pub inline fn evmXor(x: u256, y: u256) u256 {
    return x ^ y;
}

/// EVM NOT (0x19).
pub inline fn evmNot(x: u256) u256 {
    return x ^ std.math.maxInt(u256);
}

/// EVM BYTE (0x1a).
pub inline fn evmByte(index: u256, value: u256) u256 {
    return verified_ops.byteRef(index, value);
}

/// EVM SHL (0x1b, EIP-145): `value << shift` or `0` if `shift >= 256`.
pub inline fn evmShl(shift: u256, value: u256) u256 {
    if (shift >= 256) return 0;
    const s: u8 = @intCast(shift);
    return value << s;
}

/// EVM SHR (0x1c, EIP-145): logical right shift or `0` if `shift >= 256`.
pub inline fn evmShr(shift: u256, value: u256) u256 {
    if (shift >= 256) return 0;
    const s: u8 = @intCast(shift);
    return value >> s;
}

/// EVM SAR (0x1d, EIP-145): arithmetic right shift using only unsigned shifts.
pub inline fn evmSar(shift: u256, value: u256) u256 {
    const neg = (value >> 255) != 0;
    if (shift >= 256) return if (neg) std.math.maxInt(u256) else 0;
    const s: u8 = @intCast(shift);
    if (s == 0 or !neg) return value >> s;
    const fill_shift: u8 = @intCast(@as(u16, 256) - s);
    const all_ones: u256 = std.math.maxInt(u256);
    return (value >> s) | (all_ones << fill_shift);
}

/// EVM CLZ (0x1e, EIP-7939): count leading zero bits (`256` for `0`).
/// Uses 8-step binary search over unsigned shifts so Zean AIR needs no `@clz` intrinsic.
pub inline fn evmClz(value: u256) u256 {
    if (value == 0) return 256;
    var v = value;
    var n: u256 = 0;
    if ((v >> 128) == 0) {
        n += 128;
        v <<= 128;
    }
    if ((v >> 192) == 0) {
        n += 64;
        v <<= 64;
    }
    if ((v >> 224) == 0) {
        n += 32;
        v <<= 32;
    }
    if ((v >> 240) == 0) {
        n += 16;
        v <<= 16;
    }
    if ((v >> 248) == 0) {
        n += 8;
        v <<= 8;
    }
    if ((v >> 252) == 0) {
        n += 4;
        v <<= 4;
    }
    if ((v >> 254) == 0) {
        n += 2;
        v <<= 2;
    }
    if ((v >> 255) == 0) {
        n += 1;
    }
    return n;
}

/// Number of significant bytes in an EXP exponent (`0` for `0`, else `ceil(bitlen / 8)`).
pub inline fn evmExpByteLen(exponent: u256) u64 {
    const clz_val: u64 = @intCast(evmClz(exponent));
    return (263 - clz_val) >> 3;
}

/// Incremental gas cost for expanding memory from `old_len` to `new_len` bytes
/// (both 32-byte aligned, `<= 0xFFFFFF`). Returns `0` when `new_len <= old_len`.
pub inline fn evmMemoryExpansionCost(old_len: u32, new_len: u32) u64 {
    if (new_len <= old_len) return 0;
    const old_cost = verified_ops.memoryGasCost(verified_ops.memoryWordCountFast(old_len));
    const new_cost = verified_ops.memoryGasCost(verified_ops.memoryWordCountFast(new_len));
    return new_cost - old_cost;
}

test "verified_evm_ops arithmetic and edge cases" {
    const max_u256: u256 = std.math.maxInt(u256);
    const min_i256_u: u256 = @as(u256, 1) << 255;

    try std.testing.expectEqual(@as(u256, 0), evmAdd(max_u256, 1));
    try std.testing.expectEqual(max_u256, evmSub(0, 1));
    try std.testing.expectEqual(@as(u256, 0), evmDiv(42, 0));
    try std.testing.expectEqual(@as(u256, 0), evmMod(42, 0));
    try std.testing.expectEqual(@as(u256, 7), evmDiv(50, 7));
    try std.testing.expectEqual(@as(u256, 1), evmMod(50, 7));

    // SDIV / SMOD edge cases including MIN_I256 / -1
    try std.testing.expectEqual(min_i256_u, evmSdiv(min_i256_u, max_u256));
    try std.testing.expectEqual(@as(u256, 0), evmSmod(min_i256_u, max_u256));
    try std.testing.expectEqual(@as(u256, 0), evmSdiv(10, 0));
    try std.testing.expectEqual(@as(u256, 0), evmSmod(10, 0));

    // ADDMOD / MULMOD overflow-free over full u256
    try std.testing.expectEqual(@as(u256, 0), evmAddmod(max_u256, max_u256, 2));
    try std.testing.expectEqual(@as(u256, 1), evmMulmod(max_u256, max_u256, max_u256 - 1));
    try std.testing.expectEqual(@as(u256, 0), evmAddmod(1, 2, 0));
    try std.testing.expectEqual(@as(u256, 0), evmMulmod(1, 2, 0));

    // EXP
    try std.testing.expectEqual(@as(u256, 1), evmExp(0, 0));
    try std.testing.expectEqual(@as(u256, 0), evmExp(2, 256));
    try std.testing.expectEqual(@as(u256, 1024), evmExp(2, 10));

    // SAR / CLZ / EXP byte len
    try std.testing.expectEqual(max_u256, evmSar(256, min_i256_u));
    try std.testing.expectEqual(@as(u256, 0), evmSar(256, min_i256_u - 1));
    try std.testing.expectEqual(verified_ops.sarFast(13, min_i256_u | 0x12345), evmSar(13, min_i256_u | 0x12345));
    try std.testing.expectEqual(@as(u256, 256), evmClz(0));
    try std.testing.expectEqual(@as(u256, 255), evmClz(1));
    try std.testing.expectEqual(@as(u256, 0), evmClz(min_i256_u));
    try std.testing.expectEqual(@as(u64, 0), evmExpByteLen(0));
    try std.testing.expectEqual(@as(u64, 1), evmExpByteLen(0xff));
    try std.testing.expectEqual(@as(u64, 2), evmExpByteLen(0x100));
    try std.testing.expectEqual(@as(u64, 32), evmExpByteLen(max_u256));
}
