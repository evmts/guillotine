//! Modular inversion for the secp256k1 field and scalar moduli.
//!
//! WARNING: UNAUDITED and variable time. Use only on public data such as
//! signature recovery inputs.

const std = @import("std");

// A transition matrix of up to 62 division steps:
// (f', g') = (u*f + v*g, q*f + r*g) / 2^62, with |u| + |v| and |q| + |r|
// at most 2^62.
const Matrix = struct {
    u: i64,
    v: i64,
    q: i64,
    r: i64,
};

// Runs 62 Bernstein-Yang division steps on the low limbs of f (odd) and g,
// which determine every decision of those steps. `eta` is the negated
// delta of the safegcd paper. Runs of zero bits in g are removed together.
fn divsteps62(eta: *i64, f0: u64, g0: u64) Matrix {
    var f = f0;
    var g = g0;
    // Matrix entries in two's complement.
    var u: u64 = 1;
    var v: u64 = 0;
    var q: u64 = 0;
    var r: u64 = 1;
    var e = eta.*;
    var remaining: u6 = 62;
    while (true) {
        // Halve g while it is even, at most `remaining` times.
        const zeros: u6 = @intCast(@ctz(g | (@as(u64, std.math.maxInt(u64)) << remaining)));
        g >>= zeros;
        u <<= zeros;
        v <<= zeros;
        e -= zeros;
        remaining -= zeros;
        if (remaining == 0) break;

        // g is odd. When eta is negative, replace (f, g) by (g, -f) and
        // negate eta, without a branch: the sign of eta is unpredictable.
        const swap: u64 = @bitCast(e >> 63);
        e = (e ^ @as(i64, @bitCast(swap))) -% @as(i64, @bitCast(swap));
        const fg = (f ^ g) & swap;
        f ^= fg;
        g = ((g ^ fg) ^ swap) -% swap;
        const uq = (u ^ q) & swap;
        u ^= uq;
        q = ((q ^ uq) ^ swap) -% swap;
        const vr = (v ^ r) & swap;
        v ^= vr;
        r = ((r ^ vr) ^ swap) -% swap;

        // Both are odd, so the sum is even and the next pass halves it.
        g +%= f;
        q +%= u;
        r +%= v;
    }
    eta.* = e;
    return .{ .u = @bitCast(u), .v = @bitCast(v), .q = @bitCast(q), .r = @bitCast(r) };
}

// -modulus⁻¹ modulo 2^62, by Newton iteration from a 3-bit seed.
fn negatedInverse62(comptime modulus: u256) u64 {
    const low: u64 = @truncate(modulus);
    var inv: u64 = low;
    for (0..5) |_| inv *%= 2 -% low *% inv;
    return (0 -% inv) & ((1 << 62) - 1);
}

// (x*d + y*e) / 2^62 modulo `modulus`, for d and e in [0, modulus) and
// |x| + |y| at most 2^62.
inline fn combine(x: i64, y: i64, d: u256, e: u256, comptime modulus: u256) u256 {
    const m: i320 = modulus;
    // |sum| is at most 2^62 * modulus. Adding k * modulus with k below 2^62
    // makes it a multiple of 2^62 and keeps it inside (-2^318, 2^319).
    const sum = @as(i320, x) * @as(i320, d) + @as(i320, y) * @as(i320, e);
    const low: u64 = @truncate(@as(u320, @bitCast(sum)));
    const k: u64 = (low *% comptime negatedInverse62(modulus)) & ((1 << 62) - 1);
    // The quotient lies in (-modulus, 2*modulus).
    const quotient = (sum + @as(i320, k) * m) >> 62;
    if (quotient < 0) return @intCast(quotient + m);
    if (quotient >= m) return @intCast(quotient - m);
    return @intCast(quotient);
}

/// Inverts `a` modulo the odd prime `modulus` (above 2^255) with the
/// safegcd division-step algorithm of Bernstein and Yang, in batches of 62
/// steps. Returns null unless `a` is in [1, modulus).
pub fn inverse(a: u256, comptime modulus: u256) ?u256 {
    comptime {
        if (modulus & 1 == 0 or modulus >> 255 == 0) @compileError("modulus must be odd and above 2^255");
    }
    if (a == 0 or a >= modulus) return null;

    // Invariants: d*a ≡ f and e*a ≡ g (mod modulus), f is odd, and
    // |f|, |g| <= modulus.
    var f: i320 = modulus;
    var g: i320 = a;
    var d: u256 = 0;
    var e: u256 = 1;
    var eta: i64 = -1;
    // 256-bit inputs need at most 744 division steps, which is 12 batches.
    var budget: usize = 12;
    while (g != 0) {
        if (budget == 0) return null;
        budget -= 1;

        const t = divsteps62(&eta, @truncate(@as(u320, @bitCast(f))), @truncate(@as(u320, @bitCast(g))));
        // Both combinations are exact multiples of 2^62.
        const next_f = (@as(i320, t.u) * f + @as(i320, t.v) * g) >> 62;
        const next_g = (@as(i320, t.q) * f + @as(i320, t.r) * g) >> 62;
        const next_d = combine(t.u, t.v, d, e, modulus);
        e = combine(t.q, t.r, d, e, modulus);
        d = next_d;
        f = next_f;
        g = next_g;
    }

    // g is 0 and f is ±gcd(a, modulus).
    if (f == 1) return d;
    if (f == -1) return if (d == 0) 0 else modulus - d;
    return null;
}

test "inverse times the operand is one for the secp256k1 moduli" {
    const moduli = [_]u256{
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F,
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141,
    };
    var prng = std.Random.DefaultPrng.init(0x6d6f64696e76);
    const random = prng.random();
    inline for (moduli) |m| {
        try std.testing.expectEqual(@as(?u256, null), inverse(0, m));
        try std.testing.expectEqual(@as(?u256, null), inverse(m, m));
        try std.testing.expectEqual(@as(?u256, null), inverse(std.math.maxInt(u256), m));
        try std.testing.expectEqual(@as(?u256, 1), inverse(1, m));
        try std.testing.expectEqual(@as(?u256, m - 1), inverse(m - 1, m));
        try std.testing.expectEqual(@as(?u256, (m >> 1) + 1), inverse(2, m));
        try std.testing.expectEqual(@as(?u256, 2), inverse((m >> 1) + 1, m));

        // Structured operands: powers of two, their neighbours and negations.
        for (0..255) |bit| {
            const power = @as(u256, 1) << @intCast(bit);
            for ([_]u256{ power, power + 1, power - 1, m - power, m - power - 1, power | 1, (power << 1) -% 1 }) |a| {
                if (a == 0 or a >= m) continue;
                const inv = inverse(a, m) orelse return error.TestUnexpectedResult;
                try std.testing.expect(inv < m);
                try std.testing.expectEqual(@as(u512, 1), @as(u512, a) * inv % m);
            }
        }

        for (0..3000) |i| {
            var a = random.int(u256) % m;
            if (i % 5 == 1) a >>= @intCast(random.uintLessThan(u16, 250));
            if (i % 5 == 2) a = m - 1 - (a >> 200);
            if (i % 5 == 3) a = @as(u256, 1) << @intCast(random.uintLessThan(u16, 255));
            if (i % 5 == 4) a = m - (@as(u256, 1) << @intCast(random.uintLessThan(u16, 255)));
            if (a == 0) a = 1;
            const inv = inverse(a, m) orelse return error.TestUnexpectedResult;
            try std.testing.expect(inv < m);
            try std.testing.expectEqual(@as(u512, 1), @as(u512, a) * inv % m);
        }
    }
}
