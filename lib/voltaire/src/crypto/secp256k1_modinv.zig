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

const Signed62 = [5]i64;
const M62: u64 = (1 << 62) - 1;
const M62_I64: i64 = @intCast(M62);

inline fn fromU256(a: u256) Signed62 {
    return .{
        @intCast(@as(u64, @truncate(a)) & M62),
        @intCast(@as(u64, @truncate(a >> 62)) & M62),
        @intCast(@as(u64, @truncate(a >> 124)) & M62),
        @intCast(@as(u64, @truncate(a >> 186)) & M62),
        @intCast(@as(u64, @truncate(a >> 248))),
    };
}

inline fn toU256(v: Signed62) u256 {
    return @as(u256, @as(u64, @intCast(v[0]))) |
        (@as(u256, @as(u64, @intCast(v[1]))) << 62) |
        (@as(u256, @as(u64, @intCast(v[2]))) << 124) |
        (@as(u256, @as(u64, @intCast(v[3]))) << 186) |
        (@as(u256, @as(u64, @intCast(v[4]))) << 248);
}

inline fn isZero62(v: Signed62) bool {
    return (v[0] | v[1] | v[2] | v[3] | v[4]) == 0;
}

inline fn addMod62(v: Signed62, comptime m: Signed62) Signed62 {
    var c: i64 = 0;
    var out: Signed62 = undefined;
    inline for (0..4) |i| {
        c += v[i] + m[i];
        out[i] = c & M62_I64;
        c >>= 62;
    }
    out[4] = v[4] + m[4] + c;
    return out;
}

inline fn subMod62(v: Signed62, comptime m: Signed62) Signed62 {
    var c: i64 = 0;
    var out: Signed62 = undefined;
    inline for (0..4) |i| {
        c += v[i] - m[i];
        out[i] = c & M62_I64;
        c >>= 62;
    }
    out[4] = v[4] - m[4] + c;
    return out;
}

// Computes (u*f + v*g) >> 62 for exact multiples of 2^62.
inline fn updateFG62(u: i64, v: i64, f: Signed62, g: Signed62) Signed62 {
    var c: i128 = @as(i128, u) * f[0] + @as(i128, v) * g[0];
    c >>= 62;
    var out: Signed62 = undefined;
    inline for (1..5) |i| {
        c += @as(i128, u) * f[i] + @as(i128, v) * g[i];
        out[i - 1] = @intCast(@as(u64, @truncate(@as(u128, @bitCast(c)))) & M62);
        c >>= 62;
    }
    out[4] = @intCast(c);
    return out;
}

// (x*d + y*e) / 2^62 modulo `modulus`, keeping inputs and output in [0, modulus).
inline fn combine62(x: i64, y: i64, d: Signed62, e: Signed62, comptime modulus: u256) Signed62 {
    const m = comptime fromU256(modulus);
    const neg_inv = comptime negatedInverse62(modulus);
    var c: i128 = @as(i128, x) * d[0] + @as(i128, y) * e[0];
    const k: i64 = @intCast((@as(u64, @truncate(@as(u128, @bitCast(c)))) *% neg_inv) & M62);
    c += @as(i128, k) * m[0];
    c >>= 62;
    var out: Signed62 = undefined;
    inline for (1..5) |i| {
        c += @as(i128, x) * d[i] + @as(i128, y) * e[i] + @as(i128, k) * m[i];
        out[i - 1] = @intCast(@as(u64, @truncate(@as(u128, @bitCast(c)))) & M62);
        c >>= 62;
    }
    out[4] = @intCast(c);
    if (out[4] < 0) return addMod62(out, m);
    const reduced = subMod62(out, m);
    return if (reduced[4] >= 0) reduced else out;
}

/// Inverts `a` modulo the odd prime `modulus` (above 2^253) with the
/// safegcd division-step algorithm of Bernstein and Yang, in batches of 62
/// steps. Returns null unless `a` is in [1, modulus).
pub fn inverse(a: u256, comptime modulus: u256) ?u256 {
    comptime {
        if (modulus & 1 == 0 or modulus >> 253 == 0) @compileError("modulus must be odd and above 2^253");
    }
    if (a == 0 or a >= modulus) return null;

    var f: Signed62 = comptime fromU256(modulus);
    var g: Signed62 = fromU256(a);
    var d: Signed62 = .{ 0, 0, 0, 0, 0 };
    var e: Signed62 = .{ 1, 0, 0, 0, 0 };
    var eta: i64 = -1;
    // 256-bit inputs need at most 744 division steps, which is 12 batches.
    var budget: usize = 12;
    while (!isZero62(g)) {
        if (budget == 0) return null;
        budget -= 1;

        const t = divsteps62(&eta, @bitCast(f[0]), @bitCast(g[0]));
        const next_f = updateFG62(t.u, t.v, f, g);
        const next_g = updateFG62(t.q, t.r, f, g);
        const next_d = combine62(t.u, t.v, d, e, modulus);
        e = combine62(t.q, t.r, d, e, modulus);
        d = next_d;
        f = next_f;
        g = next_g;
    }

    // g is 0 and f is ±gcd(a, modulus).
    if (f[0] == 1 and (f[1] | f[2] | f[3] | f[4]) == 0) return toU256(d);
    if (f[0] == M62_I64 and f[1] == M62_I64 and f[2] == M62_I64 and f[3] == M62_I64 and f[4] == -1) {
        const res = toU256(d);
        return if (res == 0) 0 else modulus - res;
    }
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
