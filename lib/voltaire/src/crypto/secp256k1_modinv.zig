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

// Runs up to 62 variable-time Pornin/Wuille division steps on the low limbs of
// f (odd) and g. Cancelling up to `min(remaining, min(6, eta + 1))` low bits per
// step (with a 2-bit floor for eta <= 1) cuts inner iterations nearly in half
// while keeping |u| + |v| <= 2^62 and |q| + |r| <= 2^62.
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

        // g is odd. Swap (f, g) to (g, -f) when eta < 0; using an unpredictable
        // branch here outperforms bit-mask swaps because cmov/branch mispredicts less
        // than the 15-instruction mask chain.
        if (e < 0) {
            e = -e;
            const tf = f;
            f = g;
            g = 0 -% tf;
            const tu = u;
            u = q;
            q = 0 -% tu;
            const tv = v;
            v = r;
            r = 0 -% tv;
        }

        // Cancel up to `limit` low bits of g with an odd multiplier w in (-2^(limit-1), 2^(limit-1)].
        // Since |w| <= 2^(limit-1) - 1 (or 1 when limit == 1), the subsequent shift by >= limit
        // preserves |u| + |v| <= 2^(62 - remaining') and |q| + |r| <= 2^(62 - remaining').
        const max_bits: u6 = if (e >= 5) 6 else if (e <= 1) 2 else @intCast(e + 1);
        const limit: u6 = @min(remaining, max_bits);
        if (limit <= 2) {
            if (((f ^ g) & 2) == 0) {
                g -%= f;
                q -%= u;
                r -%= v;
            } else {
                g +%= f;
                q +%= u;
                r +%= v;
            }
        } else {
            // For odd f, f^2 ≡ 1 (mod 8), so one Newton step gives f^-1 mod 64.
            const f_inv = f *% (2 -% f *% f);
            const mask: u64 = (@as(u64, 1) << limit) - 1;
            const half: u64 = @as(u64, 1) << (limit - 1);
            const w_u: u64 = (0 -% (g *% f_inv)) & mask;
            const w: u64 = if (w_u > half) w_u -% (mask +% 1) else w_u;
            g +%= w *% f;
            q +%= w *% u;
            r +%= w *% v;
        }
    }
    eta.* = e;
    return .{ .u = @bitCast(u), .v = @bitCast(v), .q = @bitCast(q), .r = @bitCast(r) };
}

// -modulus⁻¹ modulo 2^64, by Newton iteration from a 3-bit seed.
fn negatedInverse64(comptime modulus: u256) u64 {
    const low: u64 = @truncate(modulus);
    var inv: u64 = low;
    for (0..5) |_| inv *%= 2 -% low *% inv;
    return 0 -% inv;
}

// -modulus⁻¹ modulo 2^62.
fn negatedInverse62(comptime modulus: u256) u64 {
    return negatedInverse64(modulus) & ((1 << 62) - 1);
}

// (2^256)⁻¹ modulo `modulus`, computed at comptime via extended Euclid.
fn comptimeRInv(comptime modulus: u256) u256 {
    @setEvalBranchQuota(100_000);
    const m: comptime_int = modulus;
    var r0: comptime_int = m;
    var r1: comptime_int = @mod(@as(comptime_int, 1) << 256, m);
    var t0: comptime_int = 0;
    var t1: comptime_int = 1;
    while (r1 != 0) {
        const q = @divFloor(r0, r1);
        const r2 = r0 - q * r1;
        r0 = r1;
        r1 = r2;
        const t2 = t0 - q * t1;
        t0 = t1;
        t1 = t2;
    }
    if (r0 != 1) @compileError("modulus must be odd");
    const inv: u256 = @intCast(@mod(t0, m));
    if (@mod(@as(comptime_int, inv) * (@as(comptime_int, 1) << 256), m) != 1) {
        @compileError("comptime R^-1 mod modulus verification failed");
    }
    return inv;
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

inline fn negMod62(v: Signed62) Signed62 {
    var c: i64 = 0;
    var out: Signed62 = undefined;
    inline for (0..4) |i| {
        c -= v[i];
        out[i] = c & M62_I64;
        c >>= 62;
    }
    out[4] = c - v[4];
    return out;
}

// Computes (u*f + v*g) >> 62 for exact multiples of 2^62 across all 5 limbs.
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

// Computes (u*f + v*g) >> 62 when high limbs f[len..5] and g[len..5] are zero,
// sign-extending negative outputs across remaining limbs so Signed62 invariants hold.
inline fn updateFG62Len(u: i64, v: i64, f: Signed62, g: Signed62, comptime len: usize) Signed62 {
    var c: i128 = @as(i128, u) * f[0] + @as(i128, v) * g[0];
    c >>= 62;
    var out: Signed62 = .{ 0, 0, 0, 0, 0 };
    inline for (1..len) |i| {
        c += @as(i128, u) * f[i] + @as(i128, v) * g[i];
        out[i - 1] = @intCast(@as(u64, @truncate(@as(u128, @bitCast(c)))) & M62);
        c >>= 62;
    }
    out[len - 1] = @intCast(@as(u64, @truncate(@as(u128, @bitCast(c)))) & M62);
    var top: i64 = @intCast(c >> 62);
    if (top < 0) {
        inline for (len..4) |j| {
            out[j] = top & M62_I64;
            top >>= 62;
        }
        out[4] = top;
    } else {
        out[len] = top;
    }
    return out;
}

// Specialized batch-0 combine62 when d == 0 and e == 1: computes (y / 2^62) mod modulus.
inline fn combine62Unit(y: i64, comptime modulus: u256) Signed62 {
    const m = comptime fromU256(modulus);
    const neg_inv = comptime negatedInverse62(modulus);
    var c: i128 = @as(i128, y);
    const k: i64 = @intCast((@as(u64, @truncate(@as(u128, @bitCast(c)))) *% neg_inv) & M62);
    c += @as(i128, k) * m[0];
    c >>= 62;
    var out: Signed62 = undefined;
    inline for (1..5) |i| {
        c += @as(i128, k) * m[i];
        out[i - 1] = @intCast(@as(u64, @truncate(@as(u128, @bitCast(c)))) & M62);
        c >>= 62;
    }
    out[4] = @intCast(c);
    if (out[4] >= m[4]) {
        const reduced = subMod62(out, m);
        if (reduced[4] >= 0) return reduced;
    }
    return out;
}

// (x*d + y*e) / 2^62 modulo `modulus`, keeping d and e in (-modulus, modulus).
// Because |x| + |y| <= 2^62 and k in [0, 2^62), the output lies in (-modulus, 2*modulus);
// skipping addMod62 and guarding subMod62 by top-limb comparison avoids ~99% of subtractions.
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
    if (out[4] >= m[4]) {
        const reduced = subMod62(out, m);
        if (reduced[4] >= 0) return reduced;
    }
    return out;
}

/// Total fallback modular inverse via Fermat's Little Theorem: `a^(modulus - 2) mod modulus`.
/// Used if the bounded division-step loop ever exhausts its batch budget or fails
/// the exact product verification, guaranteeing consensus-safe inversion for all
/// `a in [1, modulus)` when `modulus` is prime.
fn fermatInverse(a: u256, comptime modulus: u256) u256 {
    var result: u256 = 1;
    var base: u256 = a;
    var exp: u256 = modulus - 2;
    while (exp != 0) : (exp >>= 1) {
        if ((exp & 1) != 0) {
            result = @intCast((@as(u512, result) * base) % modulus);
        }
        base = @intCast((@as(u512, base) * base) % modulus);
    }
    return result;
}

// Exact 4-limb CIOS Montgomery product: `a * b * 2^-256 mod modulus` in [0, modulus)
// for canonical `a, b < modulus` and any odd `modulus < 2^256`.
pub inline fn montMul4(a: u256, b: u256, comptime modulus: u256) u256 {
    const m_limbs = comptime [4]u64{
        @truncate(modulus),
        @truncate(modulus >> 64),
        @truncate(modulus >> 128),
        @truncate(modulus >> 192),
    };
    const neg_m_inv = comptime negatedInverse64(modulus);
    const a_limbs = [4]u64{
        @truncate(a),
        @truncate(a >> 64),
        @truncate(a >> 128),
        @truncate(a >> 192),
    };
    const b_limbs = [4]u64{
        @truncate(b),
        @truncate(b >> 64),
        @truncate(b >> 128),
        @truncate(b >> 192),
    };

    var t: [5]u64 = .{ 0, 0, 0, 0, 0 }; // invariant: t < 2 * modulus < 2^257 (so t[4] <= 1)
    inline for (0..4) |i| {
        const bi = b_limbs[i];
        var carry: u64 = 0;
        inline for (0..4) |j| {
            const prod = @as(u128, a_limbs[j]) * bi + t[j] + carry;
            t[j] = @truncate(prod);
            carry = @intCast(prod >> 64);
        }
        const sum4 = @as(u128, t[4]) + carry;
        t[4] = @truncate(sum4);
        const t5: u64 = @intCast(sum4 >> 64);

        const k = t[0] *% neg_m_inv;
        const p0 = @as(u128, k) * m_limbs[0] + t[0];
        carry = @intCast(p0 >> 64);
        inline for (1..4) |j| {
            const prod = @as(u128, k) * m_limbs[j] + t[j] + carry;
            t[j - 1] = @truncate(prod);
            carry = @intCast(prod >> 64);
        }
        const hi = @as(u128, t[4]) + carry;
        t[3] = @truncate(hi);
        t[4] = t5 + @as(u64, @intCast(hi >> 64));
    }

    const lo: u256 = @as(u256, t[0]) |
        (@as(u256, t[1]) << 64) |
        (@as(u256, t[2]) << 128) |
        (@as(u256, t[3]) << 192);
    if (t[4] != 0) return lo -% modulus;
    return if (lo >= modulus) lo - modulus else lo;
}

// Verifies `a * candidate ≡ 1 (mod modulus)` without 512-bit division:
// since `gcd(2^256, modulus) = 1`, `a * candidate * 2^-256 ≡ 2^-256 (mod modulus)`
// iff `a * candidate ≡ 1 (mod modulus)`.
pub inline fn verifyInverse(a: u256, candidate: u256, comptime modulus: u256) bool {
    if (a == 0 or a >= modulus or candidate == 0 or candidate >= modulus) return false;
    return montMul4(a, candidate, modulus) == comptime comptimeRInv(modulus);
}

/// Inverts `a` modulo the odd prime `modulus` (above 2^253) with variable-time
/// Pornin/Bernstein-Yang division steps in batches of 62, verified against
/// `a * inv == 1 (mod modulus)` with an exact Fermat fallback. Returns null
/// unless `a` is in `[1, modulus)`.
pub noinline fn inverse(a: u256, comptime modulus: u256) ?u256 {
    comptime {
        if (modulus & 1 == 0 or modulus >> 253 == 0) @compileError("modulus must be odd and above 2^253");
    }
    if (a == 0 or a >= modulus) return null;

    const m = comptime fromU256(modulus);
    const g0 = fromU256(a);
    var eta: i64 = -1;

    // Batch 0 specialized for initial (d = 0, e = 1).
    const t0 = divsteps62(&eta, @bitCast(m[0]), @bitCast(g0[0]));
    var f: Signed62 = updateFG62(t0.u, t0.v, m, g0);
    var g: Signed62 = updateFG62(t0.q, t0.r, m, g0);
    var d: Signed62 = combine62Unit(t0.v, modulus);
    var e: Signed62 = if (!isZero62(g)) combine62Unit(t0.r, modulus) else .{ 0, 0, 0, 0, 0 };

    // 256-bit inputs converge in <= 10 batches; 15 remaining gives generous headroom.
    // If the budget ever expires, fall back to exact Fermat inversion below.
    var budget: usize = 15;
    while (!isZero62(g)) {
        if (budget == 0) {
            const fallback = fermatInverse(a, modulus);
            return if (verifyInverse(a, fallback, modulus)) fallback else null;
        }
        budget -= 1;

        const t = divsteps62(&eta, @bitCast(f[0]), @bitCast(g[0]));
        const next_f, const next_g = if (f[4] != 0 or g[4] != 0)
            .{ updateFG62(t.u, t.v, f, g), updateFG62(t.q, t.r, f, g) }
        else if (f[3] != 0 or g[3] != 0)
            .{ updateFG62Len(t.u, t.v, f, g, 4), updateFG62Len(t.q, t.r, f, g, 4) }
        else if (f[2] != 0 or g[2] != 0)
            .{ updateFG62Len(t.u, t.v, f, g, 3), updateFG62Len(t.q, t.r, f, g, 3) }
        else if (f[1] != 0 or g[1] != 0)
            .{ updateFG62Len(t.u, t.v, f, g, 2), updateFG62Len(t.q, t.r, f, g, 2) }
        else
            .{ updateFG62Len(t.u, t.v, f, g, 1), updateFG62Len(t.q, t.r, f, g, 1) };
        const next_d = combine62(t.u, t.v, d, e, modulus);
        f = next_f;
        g = next_g;
        if (isZero62(g)) {
            d = next_d;
            break;
        }
        e = combine62(t.q, t.r, d, e, modulus);
        d = next_d;
    }

    // g is 0 and f is ±gcd(a, modulus); normalize d into [0, modulus).
    var candidate: ?u256 = null;
    if (f[0] == 1 and (f[1] | f[2] | f[3] | f[4]) == 0) {
        if (d[4] < 0) d = addMod62(d, m);
        candidate = toU256(d);
    } else if (f[0] == M62_I64 and f[1] == M62_I64 and f[2] == M62_I64 and f[3] == M62_I64 and f[4] == -1) {
        if (d[4] < 0) {
            candidate = toU256(negMod62(d));
        } else {
            const res = toU256(d);
            candidate = if (res == 0) 0 else modulus - res;
        }
    }
    if (candidate) |res| {
        if (verifyInverse(a, res, modulus)) return res;
    }
    const fallback = fermatInverse(a, modulus);
    return if (verifyInverse(a, fallback, modulus)) fallback else null;
}

test "inverse times the operand is one for the secp256k1 moduli" {
    const moduli = [_]u256{
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F, // secp256k1 P
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141, // secp256k1 N
        0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47, // BN254 P
        0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001, // BN254 R
        0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF, // P-256 P
        0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551, // P-256 N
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
            if (power >= m) continue;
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
            if (i % 5 == 3) a = @as(u256, 1) << @intCast(random.uintLessThan(u16, 253));
            if (i % 5 == 4) a = m - (@as(u256, 1) << @intCast(random.uintLessThan(u16, 253)));
            if (a == 0) a = 1;
            const inv = inverse(a, m) orelse return error.TestUnexpectedResult;
            try std.testing.expect(inv < m);
            try std.testing.expectEqual(@as(u512, 1), @as(u512, a) * inv % m);
        }
        // Fermat fallback matches primary inverse across edge and random inputs.
        for ([_]u256{ 1, 2, 3, m - 1, m - 2, (m >> 1) + 1 }) |a| {
            try std.testing.expectEqual(inverse(a, m).?, fermatInverse(a, m));
        }

        // Montgomery multiplication & verifyInverse exactness across boundaries and seeded fuzz.
        const r_inv = comptime comptimeRInv(m);
        const edge_vals = [_]u256{ 0, 1, 2, m - 1, m - 2, m >> 1, (m >> 1) + 1, (1 << 128) - 1, (1 << 192) - 1 };
        for (edge_vals) |a| {
            if (a >= m) continue;
            for (edge_vals) |b| {
                if (b >= m) continue;
                const got = montMul4(a, b, m);
                try std.testing.expect(got < m);
                const expected: u256 = @intCast((@as(u512, a) * b % m) * r_inv % m);
                try std.testing.expectEqual(expected, got);
            }
        }
        try std.testing.expect(!verifyInverse(0, 1, m));
        try std.testing.expect(!verifyInverse(1, 0, m));
        try std.testing.expect(!verifyInverse(m, 1, m));
        try std.testing.expect(!verifyInverse(1, m, m));
        try std.testing.expect(verifyInverse(1, 1, m));
        try std.testing.expect(verifyInverse(m - 1, m - 1, m));
        try std.testing.expect(!verifyInverse(2, 2, m));
    }
}
