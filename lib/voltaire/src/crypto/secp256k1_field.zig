//! secp256k1 base field arithmetic modulo p = 2^256 - 2^32 - 977.
//!
//! Field elements are canonical `u256` values in [0, p). Multiplication and
//! squaring work on four 64-bit limbs and reduce with the Solinas identity
//! 2^256 ≡ 0x1000003D1 (mod p), so no operation divides.
//!
//! WARNING: UNAUDITED and variable time. Use only on public data such as
//! signature recovery inputs.

const std = @import("std");
const modinv = @import("secp256k1_modinv.zig");

pub const P: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;

/// 2^256 mod p.
pub const fold: u64 = 0x1000003D1;

/// A primitive cube root of unity modulo p. The map (x, y) -> (beta*x, y)
/// is the curve endomorphism that multiplies a point by `scalar.lambda`.
pub const beta: u256 = 0x7AE96A2B657C07106E64479EAC3434E99CF0497512F58995C1396C28719501EE;

/// Adds canonical field elements.
pub inline fn feAdd(a: u256, b: u256) u256 {
    return reduceOnce(@addWithOverflow(a, b));
}

// Reduces a 257-bit value below 2p, given as its low 256 bits and bit 256.
// With p = 2^256 - fold, the value is at least p exactly when adding fold
// reaches 2^256, and then the wrapped sum is the value minus p.
inline fn reduceOnce(value: struct { u256, u1 }) u256 {
    const shifted = @addWithOverflow(value[0], @as(u256, fold));
    return if (value[1] | shifted[1] != 0) shifted[0] else value[0];
}

/// Subtracts canonical field elements.
pub inline fn feSub(a: u256, b: u256) u256 {
    const diff = @subWithOverflow(a, b);
    return if (diff[1] != 0) diff[0] +% P else diff[0];
}

/// Halves a canonical field element: (a + p) / 2 when a is odd.
pub inline fn feHalf(a: u256) u256 {
    const odd: u256 = 0 -% (a & 1);
    const sum = @addWithOverflow(a, P & odd);
    return (sum[0] >> 1) | (@as(u256, sum[1]) << 255);
}

/// Negates a canonical field element.
pub inline fn feNeg(a: u256) u256 {
    return if (a == 0) 0 else P - a;
}

inline fn limbs(a: u256) [4]u64 {
    return .{
        @truncate(a),
        @truncate(a >> 64),
        @truncate(a >> 128),
        @truncate(a >> 192),
    };
}

inline fn pack(l: [4]u64) u256 {
    return @as(u256, l[0]) | (@as(u256, l[1]) << 64) | (@as(u256, l[2]) << 128) | (@as(u256, l[3]) << 192);
}

// a * b for a 256-bit a and a 64-bit b, as five limbs.
inline fn mulLimb(a: [4]u64, b: u64) [5]u64 {
    var low: [4]u64 = undefined;
    var high: [4]u64 = undefined;
    inline for (0..4) |i| {
        const wide = @as(u128, a[i]) * b;
        low[i] = @truncate(wide);
        high[i] = @truncate(wide >> 64);
    }
    // The product is low[0] + upper * 2^64. It is below 2^320, so the sum
    // of the two staggered limb rows fits in four limbs.
    const upper = limbs(pack(.{ low[1], low[2], low[3], high[3] }) + pack(.{ high[0], high[1], high[2], 0 }));
    return .{ low[0], upper[0], upper[1], upper[2], upper[3] };
}

// Reduces a 512-bit product (little-endian limbs) to a canonical element.
inline fn reduceWide(t: [8]u64) u256 {
    // The high half carries a factor of 2^256 ≡ fold. The fold is 33 bits,
    // so the fifth limb of high * fold is below 2^33.
    const folded = mulLimb(.{ t[4], t[5], t[6], t[7] }, fold);
    const first = @addWithOverflow(pack(.{ t[0], t[1], t[2], t[3] }), pack(.{ folded[0], folded[1], folded[2], folded[3] }));
    // The fifth limb folds again. Its product with fold is below 2^66 and is
    // added without waiting for the carry of the first sum.
    const second = @addWithOverflow(first[0], @as(u256, @as(u128, folded[4]) * fold));
    const s = limbs(second[0]);

    // Each carry out is one more 2^256 ≡ fold, at most 2^34 in total. Adding
    // it almost never carries past the low limb, and the result is at least
    // p only when the top limb is all ones, so the common case ends here.
    const carries = @as(u64, first[1]) + second[1];
    const low = @addWithOverflow(s[0], carries * fold);
    if (low[1] != 0 or s[3] == std.math.maxInt(u64)) {
        @branchHint(.unlikely);
        return reduceCarries(second[0], carries);
    }
    return pack(.{ low[0], s[1], s[2], s[3] });
}

// Canonical value of low + carries * 2^256 for carries of at most 2.
fn reduceCarries(low: u256, carries: u64) u256 {
    const first = @addWithOverflow(low, @as(u256, carries * fold));
    // A wrap leaves less than 2^35, so one more fold cannot wrap.
    const second = first[0] + @as(u256, first[1]) * fold;
    return if (second >= P) second - P else second;
}

/// Reduces a 512-bit value modulo p.
pub fn reduce512(value: u512) u256 {
    var t: [8]u64 = undefined;
    inline for (0..8) |i| t[i] = @truncate(value >> (64 * i));
    return reduceWide(t);
}

/// Multiplies two 256-bit values modulo p. Inputs need not be canonical;
/// the result is.
pub fn feMul(a: u256, b: u256) u256 {
    const x = limbs(a);
    const y = limbs(b);
    var t: [8]u64 = undefined;
    // Limbs i..i+3 of the partial product after row i-1.
    var window: [4]u64 = @splat(0);
    inline for (0..4) |i| {
        const row = mulLimb(x, y[i]);
        const sum = @addWithOverflow(pack(window), pack(.{ row[0], row[1], row[2], row[3] }));
        const s = limbs(sum[0]);
        t[i] = s[0];
        // The partial product x * y[0..i] is below 2^(64*(i+5)), so its top
        // limb absorbs the carry without wrapping.
        window = .{ s[1], s[2], s[3], row[4] + sum[1] };
    }
    inline for (0..4) |i| t[4 + i] = window[i];
    return reduceWide(t);
}

/// Squares a 256-bit value modulo p. The six cross products are computed
/// once and doubled, so squaring takes ten limb products instead of sixteen.
pub fn feSqr(a: u256) u256 {
    const x = limbs(a);

    // Cross products x[i]*x[j] for i < j, as rows at limbs 1, 3 and 5:
    // x0*(x1, x2, x3), x1*(x2, x3) and x2*x3. Each row is exact in its width.
    const w01 = @as(u128, x[0]) * x[1];
    const w02 = @as(u128, x[0]) * x[2];
    const w03 = @as(u128, x[0]) * x[3];
    const w12 = @as(u128, x[1]) * x[2];
    const w13 = @as(u128, x[1]) * x[3];
    const w23 = @as(u128, x[2]) * x[3];
    const row0: u256 = @as(u256, w01) + (@as(u256, w02) << 64) + (@as(u256, w03) << 128);
    const row1: u192 = @as(u192, w12) + (@as(u192, w13) << 64);
    // Their sum is below 2^384 and sits at limb 1 of the square.
    const cross: u384 = @as(u384, row0) + (@as(u384, row1) << 128) + (@as(u384, w23) << 256);

    // The diagonal squares x[i]^2 tile the eight limbs without overlap.
    var diagonal: u512 = 0;
    inline for (0..4) |i| diagonal |= @as(u512, @as(u128, x[i]) * x[i]) << (128 * i);

    // a^2 = diagonal + 2 * cross * 2^64, which is below 2^512.
    const square = diagonal + (@as(u512, cross) << 65);
    var t: [8]u64 = undefined;
    inline for (0..8) |i| t[i] = @truncate(square >> (64 * i));
    return reduceWide(t);
}

/// Squares `a` `n` times.
pub fn feSqrN(a: u256, n: usize) u256 {
    var result = a;
    for (0..n) |_| result = feSqr(result);
    return result;
}

// Build powers a^(2^k-1) and the common 246-bit exponent prefix of
// p-2 and (p+1)/4 (223 one bits, a zero bit, then 22 one bits).
fn fePowerPrefix(a: u256, x2: u256) u256 {
    const x3 = feMul(feSqr(x2), a);
    const x6 = feMul(feSqrN(x3, 3), x3);
    const x9 = feMul(feSqrN(x6, 3), x3);
    const x11 = feMul(feSqrN(x9, 2), x2);
    const x22 = feMul(feSqrN(x11, 11), x11);
    const x44 = feMul(feSqrN(x22, 22), x22);
    const x88 = feMul(feSqrN(x44, 44), x44);
    const x176 = feMul(feSqrN(x88, 88), x88);
    const x220 = feMul(feSqrN(x176, 44), x44);
    const x223 = feMul(feSqrN(x220, 3), x3);
    return feMul(feSqrN(x223, 23), x22);
}

/// Inverts a field element. Returns 0 for 0; the input need not be canonical.
pub fn feInv(a: u256) u256 {
    const canonical = if (a >= P) a - P else a;
    return modinv.inverse(canonical, P) orelse 0;
}

// a^(p-2) by Fermat's theorem: the common prefix with 0000101101 appended,
// for 255 squarings and 15 multiplications. Kept as an independent check on
// `feInv`.
fn feInvFermat(a: u256) u256 {
    const x2 = feMul(feSqr(a), a);
    const prefix = fePowerPrefix(a, x2);
    const t = feMul(feSqrN(prefix, 5), a);
    const u = feMul(feSqrN(t, 3), x2);
    return feMul(feSqrN(u, 2), a);
}

/// Returns a square root of the canonical element `a`, or null when `a` is
/// not a quadratic residue.
pub fn feSqrt(a: u256) ?u256 {
    // p ≡ 3 mod 4. Append 00001100 for a^((p+1)/4).
    const x2 = feMul(feSqr(a), a);
    const prefix = fePowerPrefix(a, x2);
    const root = feSqrN(feMul(feSqrN(prefix, 6), x2), 2);
    return if (feSqr(root) == a) root else null;
}

test "field multiplication and squaring match wide modular arithmetic" {
    const max: u256 = std.math.maxInt(u256);
    const wide_fold: u256 = fold;
    const edge = [_]u256{
        0,
        1,
        2,
        wide_fold,
        P - 1,
        P,
        P + 1,
        max,
        max - wide_fold,
        1 << 255,
        (1 << 128) - 1,
        (1 << 192) - 1,
        std.math.maxInt(u64),
        1 << 64,
        max ^ ((1 << 64) - 1),
        max >> 1,
        0xFFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000,
    };
    for (edge) |a| {
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * a % P)), feSqr(a));
        for (edge) |b| {
            try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * b % P)), feMul(a, b));
        }
    }

    var prng = std.Random.DefaultPrng.init(0x6669656c64);
    const random = prng.random();
    for (0..4000) |i| {
        // Mix dense, sparse and near-boundary operands.
        var a = random.int(u256);
        var b = random.int(u256);
        if (i % 4 == 1) a |= max << 128;
        if (i % 4 == 2) b = max - (b >> 200);
        if (i % 4 == 3) a = P - (a >> 220);
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * b % P)), feMul(a, b));
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * a % P)), feSqr(a));
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, b) * b % P)), feSqr(b));
    }
}

test "512-bit reduction matches wide modular arithmetic on carry boundaries" {
    const max: u256 = std.math.maxInt(u256);
    const wide_fold: u256 = fold;
    const lows = [_]u256{
        0,                   1,                      P - 1,               P,
        P + 1,               max,                    max - 1,             max - wide_fold,
        max - wide_fold + 1, max - (wide_fold << 1), max - (1 << 35),     max - (1 << 66),
        max - (1 << 67),     max << 64,              (max << 64) | 0x3D0, (max << 64) | (wide_fold - 1),
        max >> 1,            (max << 64) - 1,        wide_fold,           (1 << 255) + 5,
    };
    const highs = [_]u256{
        0,               1,                   2,                   3,             wide_fold, max,
        max - 1,         max >> 1,            P,                   P - 1,         1 << 255,  (1 << 224) - 1,
        max / wide_fold, max / wide_fold + 1, max / wide_fold - 1, (1 << 64) - 1, 1 << 64,   1 << 192,
    };
    for (lows) |low| {
        for (highs) |high| {
            const value = (@as(u512, high) << 256) | low;
            try std.testing.expectEqual(@as(u256, @intCast(value % P)), reduce512(value));
        }
    }
    for ([_]u256{ 0, 1, 2, P - 1, P, P + 1, max, max - wide_fold, max - (wide_fold << 1) + 1 }) |low| {
        for ([_]u64{ 0, 1, 2 }) |carries| {
            const value = (@as(u512, carries) << 256) | low;
            try std.testing.expectEqual(@as(u256, @intCast(value % P)), reduceCarries(low, carries));
        }
    }

    var prng = std.Random.DefaultPrng.init(0x726564756365);
    const random = prng.random();
    for (0..4000) |i| {
        var low = random.int(u256);
        var high = random.int(u256);
        if (i % 4 == 1) low |= max << 64;
        if (i % 4 == 2) low = max - (low >> 190);
        if (i % 4 == 3) high = max - (high >> 190);
        const value = (@as(u512, high) << 256) | low;
        try std.testing.expectEqual(@as(u256, @intCast(value % P)), reduce512(value));
    }
}

test "field addition, negation, inversion and square roots" {
    try std.testing.expectEqual(@as(u256, 0), feAdd(P - 1, 1));
    try std.testing.expectEqual(P - 2, feAdd(P - 1, P - 1));
    try std.testing.expectEqual(P - 1, feSub(0, 1));
    try std.testing.expectEqual(@as(u256, 0), feNeg(0));
    try std.testing.expectEqual(@as(u256, 0), feHalf(0));
    try std.testing.expectEqual((P + 1) / 2, feHalf(1));
    try std.testing.expectEqual((P - 1) / 2, feHalf(P - 1));
    try std.testing.expectEqual(@as(u256, 1), feNeg(P - 1));
    try std.testing.expectEqual(@as(u256, 0), feInv(0));
    try std.testing.expectEqual(@as(u256, 1), feInv(1));
    try std.testing.expectEqual(P - 1, feInv(P - 1));
    try std.testing.expectEqual(@as(u256, 0), feInv(P));
    try std.testing.expectEqual(@as(u256, 1), feInv(P + 1));
    try std.testing.expectEqual(@as(u256, 0), feInvFermat(0));
    try std.testing.expectEqual(@as(?u256, 0), feSqrt(0));
    try std.testing.expectEqual(@as(?u256, null), feSqrt(P - 1));

    // beta is a primitive cube root of unity.
    try std.testing.expect(beta != 1);
    try std.testing.expectEqual(@as(u256, 1), feMul(feSqr(beta), beta));

    var prng = std.Random.DefaultPrng.init(0x736563703235366b);
    const random = prng.random();
    for (0..200) |_| {
        const a = random.int(u256) % P;
        const b = random.int(u256) % P;
        try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) + b) % P)), feAdd(a, b));
        try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) + P - b) % P)), feSub(a, b));
        try std.testing.expectEqual(feSub(0, a), feNeg(a));
        try std.testing.expectEqual(a, feAdd(feHalf(a), feHalf(a)));
        try std.testing.expect(feHalf(a) < P);
        if (a != 0) try std.testing.expectEqual(@as(u256, 1), feMul(a, feInv(a)));
        try std.testing.expectEqual(feInvFermat(a), feInv(a));
        const squared = feSqr(a);
        const root = feSqrt(squared) orelse return error.TestUnexpectedResult;
        try std.testing.expect(root == a or root == feNeg(a));
    }
}
