//! secp256k1 scalar arithmetic modulo the group order n, the GLV scalar
//! decomposition, and width-w non-adjacent form recoding.
//!
//! Scalars are canonical `u256` values in [0, n).
//!
//! Variable-time public-input EVM consensus scalar arithmetic (ECRECOVER).
//! Do NOT use for secret-key signing or operations on private key material.

const std = @import("std");
const modinv = @import("secp256k1_modinv.zig");

pub const N: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

/// 2^256 mod n, a 129-bit value.
const n_fold: u256 = (1 << 256) - @as(comptime_int, N);

const half_n: u256 = N >> 1;

/// The eigenvalue of the curve endomorphism (x, y) -> (beta*x, y): a
/// primitive cube root of unity modulo n.
pub const lambda: u256 = 0x5363AD4CC05C30E0A5261C028812645A122E22EA20816678DF02967C1B23BD72;

// A reduced basis (a1, b1), (a2, b2) of the lattice of pairs (x, y) with
// x + y*lambda ≡ 0 (mod n). b1 is negative; its magnitude is stored.
const basis_a1: u256 = 0x3086D221A7D46BCDE86C90E49284EB15;
const basis_minus_b1: u256 = 0xE4437ED6010E88286F547FA90ABFE4C3;
const basis_a2: u256 = 0x114CA50F7A8E2F3F657C1108D9D44CFD8;
const basis_b2: u256 = basis_a1;

// round(2^384 * b2 / n) and round(2^384 * -b1 / n).
const round_g1: u256 = roundedQuotient(basis_b2);
const round_g2: u256 = roundedQuotient(basis_minus_b1);

fn roundedQuotient(comptime b: comptime_int) comptime_int {
    const n: comptime_int = N;
    return ((b << 384) + n / 2) / n;
}

comptime {
    const n: comptime_int = N;
    const l: comptime_int = lambda;
    if ((l * l + l + 1) % n != 0) @compileError("lambda is not a cube root of unity modulo n");
    const a1: comptime_int = basis_a1;
    const b1: comptime_int = -@as(comptime_int, basis_minus_b1);
    const a2: comptime_int = basis_a2;
    const b2: comptime_int = basis_b2;
    if (@mod(a1 + b1 * l, n) != 0) @compileError("(a1, b1) is not in the GLV lattice");
    if (@mod(a2 + b2 * l, n) != 0) @compileError("(a2, b2) is not in the GLV lattice");
    if (a1 * b2 - b1 * a2 != n) @compileError("GLV basis determinant must equal n");
    if ((a1 + a2) / 2 + 1 >= (1 << 128)) @compileError("GLV k1 magnitude bound exceeds 2^128");
    if ((basis_minus_b1 + b2) / 2 + 1 >= (1 << 128)) @compileError("GLV k2 magnitude bound exceeds 2^128");
}

/// Reduces a 512-bit value modulo n by folding 2^256 ≡ n_fold three times.
pub fn reduceWide(value: u512) u256 {
    const mask: u512 = std.math.maxInt(u256);
    // value < 2^512 and n_fold < 2^129, so the first fold is below 2^386,
    // the second below 2^260 and the third below 2^256 + 2^134.
    var t = (value & mask) + (value >> 256) * n_fold;
    t = (t & mask) + (t >> 256) * n_fold;
    t = (t & mask) + (t >> 256) * n_fold;

    const low: u256 = @truncate(t);
    // When bit 256 is set the low part is below 2^134, so adding n_fold
    // neither wraps nor reaches n.
    if (t >> 256 != 0) return low + n_fold;
    return if (low >= N) low - N else low;
}

/// Reduces a 256-bit value modulo n.
pub inline fn reduce(value: u256) u256 {
    // 2^256 < 2n, so one subtraction suffices.
    return if (value >= N) value - N else value;
}

/// Multiplies two 256-bit values modulo n.
pub noinline fn mul(a: u256, b: u256) u256 {
    return reduceWide(@as(u512, a) * b);
}

/// Subtracts canonical scalars.
pub inline fn sub(a: u256, b: u256) u256 {
    const diff = @subWithOverflow(a, b);
    return if (diff[1] != 0) diff[0] +% N else diff[0];
}

/// Negates a canonical scalar.
pub inline fn neg(a: u256) u256 {
    return if (a == 0) 0 else N - a;
}

/// Inverts a canonical scalar. Returns null for 0, the only scalar without
/// an inverse.
pub fn inv(a: u256) ?u256 {
    return modinv.inverse(a, N);
}

/// A scalar magnitude below 2^129 with its sign.
pub const Half = struct {
    magnitude: u256,
    negative: bool,
};

pub const Split = struct {
    k1: Half,
    k2: Half,
};

/// Upper bound (exclusive) on the magnitudes `splitLambda` produces for
/// every scalar the tests exercise. Callers check it and take a path that
/// does not depend on the bound when it fails.
pub const half_bound: u256 = 1 << 129;

inline fn mulShift384(k: u256, g: u256) u256 {
    return @truncate((@as(u512, k) * g + (1 << 383)) >> 384);
}

inline fn signed(value: u256) Half {
    if (value > half_n) return .{ .magnitude = N - value, .negative = true };
    return .{ .magnitude = value, .negative = false };
}

/// Splits a canonical scalar k into k1 + k2*lambda ≡ k (mod n) with short
/// k1 and k2 (Babai rounding against the reduced lattice basis).
///
/// Since a1*b2 - a2*b1 == n and |k1|, |k2| < 2^128 over Z for all k in [0, n),
/// both halves are exact in two's complement mod 2^256 without modulo-n folds.
pub fn splitLambda(k: u256) Split {
    const kr = if (k >= N) k % N else k;
    const c1 = mulShift384(kr, round_g1);
    const c2 = mulShift384(kr, round_g2);
    const raw_k1: u256 = kr -% (c1 *% basis_a1 +% c2 *% basis_a2);
    const raw_k2: u256 = (c1 *% basis_minus_b1) -% (c2 *% basis_b2);
    const k1_neg = (raw_k1 >> 255) != 0;
    const k2_neg = (raw_k2 >> 255) != 0;
    return .{
        .k1 = .{ .magnitude = if (k1_neg) 0 -% raw_k1 else raw_k1, .negative = k1_neg },
        .k2 = .{ .magnitude = if (k2_neg) 0 -% raw_k2 else raw_k2, .negative = k2_neg },
    };
}

/// Digit capacity for wNAF recodings of scalars below `half_bound`.
pub const wnaf_len = 136;

/// Recodes `scalar` (below `half_bound`) into width-`w` non-adjacent form:
/// scalar = sum(digits[i] * 2^i) where each nonzero digit is odd, has
/// magnitude below 2^(w-1), and is followed by at least w-1 zeros.
/// `negative` negates every digit. Returns the number of digits used, or
/// null when the scalar does not fit.
pub fn wnaf(digits: *[wnaf_len]i8, scalar: u256, negative: bool, comptime w: u4) ?usize {
    comptime {
        if (w < 2 or w > 8) @compileError("wNAF width must be in 2..8");
    }
    return wnafWide(i8, digits, scalar, negative, w);
}

/// Generic-width wNAF recoding supporting wider windows (up to `w = 15` with `i16` digits).
pub fn wnafWide(comptime Digit: type, digits: *[wnaf_len]Digit, scalar: u256, negative: bool, comptime w: u4) ?usize {
    comptime {
        if (w < 2 or w > @bitSizeOf(Digit)) @compileError("wNAF width exceeds digit bit width");
    }
    @memset(digits, 0);
    if (scalar >= half_bound) return null;

    if (scalar < (@as(u256, 1) << 128)) {
        const window: u128 = @as(u128, 1) << w;
        var k: u128 = @truncate(scalar);
        var i: usize = 0;
        var len: usize = 0;
        while (k != 0) {
            const zeros: u7 = @intCast(@ctz(k));
            k >>= zeros;
            i += zeros;
            if (i >= wnaf_len) return null;

            const low: u32 = @intCast(k & (window - 1));
            var digit: i32 = @intCast(low);
            if (low >= window / 2) {
                digit -= @as(i32, 1) << w;
                const add_res = @addWithOverflow(k, window - low);
                k = add_res[0];
                if (add_res[1] != 0) {
                    if (i + 128 >= wnaf_len) return null;
                    digits[i] = @intCast(if (negative) -digit else digit);
                    digits[i + 128] = if (negative) -1 else 1;
                    return i + 129;
                }
            } else {
                k -= low;
            }
            digits[i] = @intCast(if (negative) -digit else digit);
            len = i + 1;
        }
        return len;
    }

    const window: u256 = @as(u256, 1) << w;
    var k = scalar;
    var i: usize = 0;
    var len: usize = 0;
    while (k != 0) {
        const zeros: u8 = @intCast(@ctz(k));
        k >>= zeros;
        i += zeros;
        if (i >= wnaf_len) return null;

        // k is odd. Take its low w bits as a signed digit and clear them.
        const low: u32 = @intCast(k & (window - 1));
        var digit: i32 = @intCast(low);
        if (low >= window / 2) {
            digit -= @as(i32, 1) << w;
            k += window - low;
        } else {
            k -= low;
        }
        digits[i] = @intCast(if (negative) -digit else digit);
        len = i + 1;
    }
    return len;
}

test "scalar multiplication and reduction match wide modular arithmetic" {
    const max: u256 = std.math.maxInt(u256);
    const edge = [_]u256{ 0, 1, 2, n_fold, N - 1, N, N + 1, max, 1 << 255, lambda, half_n, half_n + 1 };
    for (edge) |a| {
        try std.testing.expectEqual(a % N, reduce(a));
        for (edge) |b| {
            try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * b % N)), mul(a, b));
        }
    }
    const wide_max: u512 = std.math.maxInt(u512);
    try std.testing.expectEqual(@as(u256, @intCast(wide_max % N)), reduceWide(wide_max));
    try std.testing.expectEqual(@as(u256, 0), reduceWide(@as(u512, N) * N));
    try std.testing.expectEqual(N - 1, reduceWide(@as(u512, N) * N - 1));

    var prng = std.Random.DefaultPrng.init(0x7363616c6172);
    const random = prng.random();
    for (0..2000) |i| {
        var a = random.int(u256);
        const b = random.int(u256);
        if (i % 3 == 1) a = max - (a >> 180);
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * b % N)), mul(a, b));
        const wide = (@as(u512, a) << 256) | b;
        try std.testing.expectEqual(@as(u256, @intCast(wide % N)), reduceWide(wide));
        const x = a % N;
        const y = b % N;
        try std.testing.expectEqual(@as(u256, @intCast((@as(u512, x) + N - y) % N)), sub(x, y));
        try std.testing.expectEqual(sub(0, x), neg(x));
    }
}

test "scalar inversion" {
    try std.testing.expectEqual(@as(?u256, null), inv(0));
    try std.testing.expectEqual(@as(?u256, null), inv(N));
    try std.testing.expectEqual(@as(?u256, 1), inv(1));
    try std.testing.expectEqual(@as(?u256, N - 1), inv(N - 1));
    try std.testing.expectEqual(@as(?u256, half_n + 1), inv(2));

    var prng = std.Random.DefaultPrng.init(0x696e76);
    const random = prng.random();
    for (0..500) |i| {
        var a = random.int(u256) % N;
        if (i % 5 == 1) a >>= @intCast(random.uintLessThan(u16, 250));
        if (i % 5 == 2) a = N - 1 - (a >> 200);
        if (i % 5 == 3) a = @as(u256, 1) << @intCast(random.uintLessThan(u16, 256));
        if (a == 0) a = 1;
        const inverse = inv(a) orelse return error.TestUnexpectedResult;
        try std.testing.expect(inverse < N);
        try std.testing.expectEqual(@as(u256, 1), mul(a, inverse));
    }
}

fn expectSplit(k: u256) !void {
    const split = splitLambda(k);
    try std.testing.expect(split.k1.magnitude < (1 << 128));
    try std.testing.expect(split.k2.magnitude < (1 << 128));
    const k1 = if (split.k1.negative) neg(split.k1.magnitude) else split.k1.magnitude;
    const k2 = if (split.k2.negative) neg(split.k2.magnitude) else split.k2.magnitude;
    const sum = (@as(u512, k1) + @as(u512, k2) * lambda) % N;
    try std.testing.expectEqual(k, @as(u256, @intCast(sum)));
}

test "GLV split recombines and yields halves below 2^128" {
    const edge = [_]u256{
        0,              1,        2,              N - 1,      N - 2,      half_n,
        half_n + 1,     lambda,   N - lambda,     lambda + 1, lambda - 1, basis_a1,
        basis_minus_b1, basis_a2, N - basis_a1,   1 << 127,   1 << 128,   1 << 129,
        (1 << 128) - 1, 1 << 255, (1 << 255) - 1, n_fold,     N - n_fold, round_g1,
        round_g2,
    };
    for (edge) |k| try expectSplit(k);

    var prng = std.Random.DefaultPrng.init(0x676c76);
    const random = prng.random();
    for (0..20000) |i| {
        var k = random.int(u256) % N;
        if (i % 4 == 1) k >>= @intCast(random.uintLessThan(u16, 250));
        if (i % 4 == 2) k = N - 1 - (k >> @intCast(random.uintLessThan(u16, 250)));
        try expectSplit(k);
    }
}

fn expectWnaf(scalar: u256, negative: bool, comptime w: u4) !void {
    var digits: [wnaf_len]i8 = undefined;
    const len = wnaf(&digits, scalar, negative, w) orelse return error.TestUnexpectedResult;
    var sum: i512 = 0;
    var last: ?usize = null;
    for (digits, 0..) |digit, i| {
        if (i >= len) try std.testing.expectEqual(@as(i8, 0), digit);
        if (digit == 0) continue;
        try std.testing.expect(@mod(digit, 2) == 1);
        try std.testing.expect(@abs(digit) < (@as(u16, 1) << (w - 1)));
        if (last) |previous| try std.testing.expect(i - previous >= w);
        last = i;
        sum += @as(i512, digit) << @intCast(i);
    }
    if (scalar != 0) try std.testing.expect(digits[len - 1] != 0);
    const expected: i512 = if (negative) -@as(i512, scalar) else scalar;
    try std.testing.expectEqual(expected, sum);
}

test "wNAF recoding reconstructs the scalar" {
    var digits: [wnaf_len]i8 = undefined;
    try std.testing.expectEqual(@as(?usize, 0), wnaf(&digits, 0, false, 5));
    try std.testing.expectEqual(@as(?usize, null), wnaf(&digits, half_bound, false, 5));
    try std.testing.expectEqual(@as(?usize, null), wnaf(&digits, N - 1, true, 8));

    const edge = [_]u256{
        1,                                  2,              3,              15,             16,             17,
        127,                                128,            129,            255,            256,            (1 << 128) - 1,
        1 << 128,                           (1 << 128) + 1, half_bound - 1, half_bound - 2, (1 << 127) - 1, 0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA,
        0x55555555555555555555555555555555,
    };
    inline for (.{ 2, 4, 5, 6, 8 }) |w| {
        for (edge) |scalar| {
            try expectWnaf(scalar, false, w);
            try expectWnaf(scalar, true, w);
        }
    }

    var prng = std.Random.DefaultPrng.init(0x776e6166);
    const random = prng.random();
    for (0..3000) |i| {
        const scalar = random.int(u256) >> @intCast(127 + random.uintLessThan(u16, 129));
        try expectWnaf(scalar, i % 2 == 0, 5);
        try expectWnaf(scalar, i % 2 == 1, 8);
    }
}

test "splitLambda handles non-canonical scalars k >= N by reducing mod N" {
    const cases = [_]u256{
        N,
        N + 1,
        N + 2,
        N + 0x123456789ABCDEF,
        std.math.maxInt(u256),
        std.math.maxInt(u256) - 1,
    };
    for (cases) |k| {
        const sp = splitLambda(k);
        try std.testing.expect(sp.k1.magnitude < half_bound);
        try std.testing.expect(sp.k2.magnitude < half_bound);
        const k1_mod = if (sp.k1.negative) sub(0, sp.k1.magnitude) else sp.k1.magnitude % N;
        const k2_mod = if (sp.k2.negative) sub(0, sp.k2.magnitude) else sp.k2.magnitude % N;
        const reconstructed = reduceWide(@as(u512, k1_mod) + mul(k2_mod, lambda));
        try std.testing.expectEqual(k % N, reconstructed);
    }
}
