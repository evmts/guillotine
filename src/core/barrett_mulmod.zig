//! Cached normalized Barrett reduction for repeated-modulus 512-bit modular multiplication.
//!
//! Mainnet ZK verifiers and elliptic-curve / Poseidon contracts execute thousands of
//! consecutive `MULMOD(a, b, M)` operations with the same 256-bit modulus `M`. Recomputing
//! `@clz(M)`, normalizing `vn`, computing the 128-bit reciprocal `recip2by1(vn[3])`, and
//! running 4-step Knuth-D long division on every opcode accounted for ~4.0% of warm mainnet
//! CPU. A 4-entry thread-local cache stores `(shift, vn, d_inv, mu_lo)` per arbitrary
//! 4-limb non-power-of-two modulus `M in [2^192, 2^256 - 1)`.
//!
//! Mathematical invariant (formally verified in `verify/smt/proofs/` and `verify/lean/`):
//! - Let `s = @clz(M) in [0, 63]` and `M_n = M << s in (2^255, 2^256)` (non-power-of-two).
//! - Let `mu = floor(2^512 / M_n) = 2^256 + mu_lo`, with `mu_lo in [1, 2^256 - 2]`.
//! - When `a < M` and `b < M`, `X = a * b < M^2`, so `X_n = X << s < M * M_n < 2^512`.
//! - With `q_hi = floor(X_n / 2^256)` and `q_hat = q_hi + floor((q_hi * mu_lo) / 2^256)`:
//!   `q - 3 <= q_hat <= q`, where `q = floor(X / M) < M`.
//! - Hence `r = X - q_hat * M` satisfies `0 <= r < 4 * M < 2^258 < 2^320`, so exact
//!   `u320` subtraction followed by at most 3 conditional subtractions of `M` yields
//!   `X mod M` with zero divisions on every cache hit.

const std = @import("std");
const wide_arith = @import("wide_arith.zig");
const invariant = @import("../internal/invariant.zig");

const cache_ways = 4;

pub const CachedModulus = struct {
    modulus: u256 = 0,
    vn: [4]u64 = @splat(0),
    mu_lo: u256 = 0,
    d_inv: u64 = 0,
    shift: u6 = 0,
    valid: bool = false,
};

threadlocal var mod_cache: [cache_ways]CachedModulus = @splat(.{});
threadlocal var mod_cache_clock: u8 = 0;
/// Second-hit admission candidate: a modulus must miss twice consecutively before
/// paying `computeMuLo` and evicting an active cache way.
threadlocal var last_miss_mod: u256 = 0;

/// Compute `mu_lo = floor(2^512 / M_n) - 2^256` for normalized non-power-of-two
/// `M_n in (2^255, 2^256)` using 4 exact Knuth-D quotient steps on `2^512 - 2^256 * M_n`.
fn computeMuLo(vn: [4]u64, d_inv: u64) u256 {
    invariant.assert((vn[3] >> 63) == 1, "barrett_mulmod.computeMuLo: divisor top limb not normalized");
    // Dividend is 2^512 - 2^256 * M_n = (2^256 - M_n) * 2^256, which has
    // un[0..4] = 0 and un[4..8] = 2^256 - M_n (strictly < 2^255 < M_n).
    var un: [9]u64 = @splat(0);
    const neg_m: u256 = 0 -% wide_arith.fromLimbs(vn);
    const neg_limbs = wide_arith.toLimbs(neg_m);
    inline for (0..4) |i| un[4 + i] = neg_limbs[i];

    var q: [4]u64 = undefined;
    var j: usize = 3;
    while (true) {
        q[j] = knuthQuotStep(&un, vn, d_inv, j);
        if (j == 0) break;
        j -= 1;
    }
    const mu_lo = wide_arith.fromLimbs(q);
    invariant.assert(mu_lo >= 1, "barrett_mulmod.computeMuLo: Barrett mu_lo must be >= 1");
    return mu_lo;
}

/// One Knuth Algorithm D step returning the exact quotient limb `q_j` and
/// updating `un[j..j+5]` in place.
fn knuthQuotStep(un: *[9]u64, vn: [4]u64, d_inv: u64, j: usize) u64 {
    const v_top = vn[3];
    const v_next = vn[2];
    var qhat: u64 = undefined;
    var rhat: u64 = undefined;
    var rhat_fits = true;
    if (un[j + 4] >= v_top) {
        qhat = std.math.maxInt(u64);
        const sum = @addWithOverflow(un[j + 3], v_top);
        rhat = sum[0];
        rhat_fits = sum[1] == 0;
    } else {
        qhat = wide_arith.divWidePreinv(un[j + 4], un[j + 3], v_top, d_inv, &rhat);
    }
    while (rhat_fits) {
        const lhs = @as(u128, qhat) * v_next;
        const rhs = (@as(u128, rhat) << 64) | un[j + 2];
        if (lhs <= rhs) break;
        qhat -= 1;
        const sum = @addWithOverflow(rhat, v_top);
        rhat = sum[0];
        rhat_fits = sum[1] == 0;
    }

    var carry: u64 = 0;
    var borrow: u1 = 0;
    inline for (0..4) |i| {
        const prod = @as(u128, qhat) * vn[i] + carry;
        carry = @intCast(prod >> 64);
        const d1 = @subWithOverflow(un[j + i], @as(u64, @truncate(prod)));
        const d2 = @subWithOverflow(d1[0], @as(u64, borrow));
        un[j + i] = d2[0];
        borrow = d1[1] | d2[1];
    }
    const t1 = @subWithOverflow(un[j + 4], carry);
    const t2 = @subWithOverflow(t1[0], @as(u64, borrow));
    un[j + 4] = t2[0];

    if ((t1[1] | t2[1]) != 0) {
        qhat -= 1;
        var c: u1 = 0;
        inline for (0..4) |i| {
            const a1 = @addWithOverflow(un[j + i], vn[i]);
            const a2 = @addWithOverflow(a1[0], @as(u64, c));
            un[j + i] = a2[0];
            c = a1[1] | a2[1];
        }
        un[j + 4] +%= c;
    }
    return qhat;
}

/// Build a precomputed Barrett + Knuth-D descriptor for any 4-limb non-power-of-two `modulus`.
fn prepareModulus(modulus: u256) CachedModulus {
    const v = wide_arith.toLimbs(modulus);
    const s: u6 = @intCast(@clz(v[3]));
    var vn: [4]u64 = v;
    if (s != 0) {
        const right: u6 = @intCast(64 - @as(usize, s));
        vn[0] = v[0] << s;
        inline for (1..4) |i| vn[i] = (v[i] << s) | (v[i - 1] >> right);
    }
    const d_inv = wide_arith.recip2by1(vn[3]);
    return .{
        .modulus = modulus,
        .vn = vn,
        .mu_lo = computeMuLo(vn, d_inv),
        .d_inv = d_inv,
        .shift = s,
        .valid = true,
    };
}

/// Look up `modulus` (must have `v[3] != 0` and be non-power-of-two) in the
/// 4-entry thread-local cache; returns `null` on a miss.
inline fn findCached(modulus: u256) ?*const CachedModulus {
    inline for (0..cache_ways) |i| {
        if (mod_cache[i].valid and mod_cache[i].modulus == modulus) {
            return &mod_cache[i];
        }
    }
    return null;
}

noinline fn insertCached(modulus: u256) *const CachedModulus {
    const slot = mod_cache_clock & (cache_ways - 1);
    mod_cache_clock +%= 1;
    mod_cache[slot] = prepareModulus(modulus);
    invariant.assert(mod_cache[slot].valid and (mod_cache[slot].vn[3] >> 63) == 1, "barrett_mulmod: unnormalized");
    invariant.assert(mod_cache[slot].mu_lo >= 1, "barrett_mulmod.insertCached: Barrett mu_lo must be >= 1");
    return &mod_cache[slot];
}

noinline fn mulmod4LimbsMiss(a: u256, b: u256, wide: u512, modulus: u256) u256 {
    if (modulus == last_miss_mod) {
        last_miss_mod = 0;
        const entry = insertCached(modulus);
        if (a < modulus and b < modulus) {
            return reduceProductBarrett(wide, entry);
        }
        var product: [8]u64 = undefined;
        inline for (0..8) |i| product[i] = @truncate(wide >> (64 * i));
        return wide_arith.rem512By4LimbsPrecomp(product, entry.vn, entry.d_inv, entry.shift);
    }
    last_miss_mod = modulus;
    var product: [8]u64 = undefined;
    inline for (0..8) |i| product[i] = @truncate(wide >> (64 * i));
    return wide_arith.rem512By4Limbs(product, wide_arith.toLimbs(modulus));
}

/// Exact `(a * b) % entry.modulus` when `a < entry.modulus` and `b < entry.modulus`.
/// Uses normalized Barrett reduction with zero divisions and at most 3 subtractions.
inline fn reduceProductBarrett(wide: u512, entry: *const CachedModulus) u256 {
    const m = entry.modulus;
    const s = entry.shift;
    // X_n = wide << s < M * M_n < 2^512; q_hi = floor(X_n / 2^256).
    const q_hi: u256 = @truncate((wide << s) >> 256);
    const prod_hi: u256 = @truncate((@as(u512, q_hi) * entry.mu_lo) >> 256);
    const q_hat: u256 = q_hi +% prod_hi;

    // 0 <= wide - q_hat * m < 4 * m < 2^258 < 2^320, so low 320 bits are exact.
    const wide_lo: u320 = @truncate(wide);
    const qm_lo: u320 = @as(u320, q_hat) *% @as(u320, m);
    var r: u320 = wide_lo -% qm_lo;
    const m320: u320 = m;
    if (r >= m320) r -= m320;
    if (r >= m320) r -= m320;
    if (r >= m320) r -= m320;
    return @truncate(r);
}

/// Fast path for 4-limb non-power-of-two `mulmod(a, b, modulus)`:
/// - On cache hit with `a < modulus and b < modulus`: division-free cached Barrett reduction.
/// - On cache hit with unreduced inputs: Knuth-D using cached `(shift, vn, d_inv)`.
/// - On first cache miss: one-shot Knuth-D without paying `computeMuLo` or evicting
///   hot cached primes; promotes into `mod_cache` on the second consecutive hit.
pub fn mulmod4Limbs(a: u256, b: u256, wide: u512, modulus: u256) u256 {
    if ((modulus >> 192) == 0 or (modulus & (modulus - 1)) == 0) {
        return wide_arith.mulmod(a, b, modulus);
    }
    const entry = findCached(modulus) orelse return mulmod4LimbsMiss(a, b, wide, modulus);
    if (a < modulus and b < modulus) {
        return reduceProductBarrett(wide, entry);
    }
    var product: [8]u64 = undefined;
    inline for (0..8) |i| product[i] = @truncate(wide >> (64 * i));
    return wide_arith.rem512By4LimbsPrecomp(product, entry.vn, entry.d_inv, entry.shift);
}

test "Barrett mulmod matches Knuth-D on curve primes and boundary moduli" {
    const moduli = [_]u256{
        // BN254 Fp and Fr
        0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47,
        0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001,
        // secp256k1 P and N
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F,
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141,
        // BLS12-381 Fr
        0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001,
        // Boundary 4-limb non-power-of-two moduli
        (@as(u256, 1) << 192) + 1,
        (@as(u256, 1) << 255) + 1,
        (@as(u256, 1) << 255) + 7,
        std.math.maxInt(u256) - 1,
    };

    var prng = std.Random.DefaultPrng.init(0x5eed_cafe_beef_1234);
    const rand = prng.random();

    for (moduli) |m| {
        const entry = prepareModulus(m);
        const edge_pairs = [_][2]u256{
            .{ m - 1, m - 1 },
            .{ m - 1, m - 2 },
            .{ m - 1, 1 },
            .{ m - 1, 2 },
            .{ 1, 1 },
            .{ m >> 1, m - 1 },
        };
        for (edge_pairs) |pair| {
            const wide = @as(u512, pair[0]) * pair[1];
            var prod: [8]u64 = undefined;
            inline for (0..8) |i| prod[i] = @truncate(wide >> (64 * i));
            const expected = wide_arith.rem512By4Limbs(prod, wide_arith.toLimbs(m));
            const actual = reduceProductBarrett(wide, &entry);
            try std.testing.expectEqual(expected, actual);
        }
        for (0..64) |_| {
            const a = rand.int(u256) % m;
            const b = rand.int(u256) % m;
            const wide = @as(u512, a) * b;
            var prod: [8]u64 = undefined;
            inline for (0..8) |i| prod[i] = @truncate(wide >> (64 * i));
            const expected = wide_arith.rem512By4Limbs(prod, wide_arith.toLimbs(m));
            const actual = mulmod4Limbs(a, b, wide, m);
            try std.testing.expectEqual(expected, actual);
        }
        // Also test unreduced inputs (a >= m or b >= m).
        const big_a = std.math.maxInt(u256);
        const big_b = std.math.maxInt(u256) - 17;
        const big_wide = @as(u512, big_a) * big_b;
        var big_prod: [8]u64 = undefined;
        inline for (0..8) |i| big_prod[i] = @truncate(big_wide >> (64 * i));
        const expected_big = wide_arith.rem512By4Limbs(big_prod, wide_arith.toLimbs(m));
        try std.testing.expectEqual(expected_big, mulmod4Limbs(big_a, big_b, big_wide, m));
    }
}

test "computeMuLo is exact across all 64 shifts and random 4-limb moduli" {
    var prng = std.Random.DefaultPrng.init(0xba12_3456_789a_bcde);
    const rand = prng.random();
    const two512: u513 = @as(u513, 1) << 512;

    // Cover every shift s in 0..63 plus boundary moduli like 2^192 + 1 and 2^256 - 1.
    for (0..64) |s_idx| {
        const bit: u8 = @intCast(255 - s_idx);
        const top_bit: u256 = @as(u256, 1) << bit;
        const low_mask: u256 = top_bit - 1;
        const cases = [_]u256{
            top_bit | 1,
            top_bit | low_mask,
            top_bit | (rand.int(u256) & low_mask) | 1,
            top_bit | (rand.int(u256) & low_mask) | 1,
        };
        for (cases) |m| {
            if ((m >> 192) == 0 or (m & (m - 1)) == 0) continue;
            const entry = prepareModulus(m);
            const mn: u513 = wide_arith.fromLimbs(entry.vn);
            const mu: u513 = (@as(u513, 1) << 256) + entry.mu_lo;
            // Exactness of mu = floor(2^512 / M_n): mu * M_n <= 2^512 < (mu + 1) * M_n.
            try std.testing.expect(mu * mn <= two512);
            try std.testing.expect((mu + 1) * mn > two512);

            for (0..4) |_| {
                const a = rand.int(u256) % m;
                const b = rand.int(u256) % m;
                const wide = @as(u512, a) * b;
                var prod: [8]u64 = undefined;
                inline for (0..8) |i| prod[i] = @truncate(wide >> (64 * i));
                const expected = wide_arith.rem512By4Limbs(prod, wide_arith.toLimbs(m));
                try std.testing.expectEqual(expected, mulmod4Limbs(a, b, wide, m));
            }
        }
    }
    // Verify safe fallback when direct caller passes power-of-two or < 4-limb modulus.
    const pow2: u256 = @as(u256, 1) << 200;
    const a_p: u256 = (@as(u256, 1) << 250) + 17;
    const b_p: u256 = (@as(u256, 1) << 240) + 99;
    try std.testing.expectEqual(
        wide_arith.mulmod(a_p, b_p, pow2),
        mulmod4Limbs(a_p, b_p, @as(u512, a_p) * b_p, pow2),
    );
}

test "4-way cache thrashing across rotating moduli and maxInt(u256) modulus" {
    const rotating = [_]u256{
        0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47, // BN254 p
        0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001, // BN254 r
        0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f, // secp256k1 p
        0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141, // secp256k1 n
        (@as(u256, 1) << 255) - 19, // Curve25519 p
        (@as(u256, 1) << 192) + 1, // smallest 4-limb non-pow2
        std.math.maxInt(u256), // 2^256 - 1 (s = 0, mu_lo = 1)
    };
    var prng = std.Random.DefaultPrng.init(0x7468_7261_7368_cafe);
    const rand = prng.random();

    // Rotate through all 7 moduli (> cache_ways = 4) for 32 rounds to force continuous evictions.
    for (0..32) |round| {
        for (rotating) |m| {
            const a = if (round == 0) m - 1 else rand.int(u256);
            const b = if (round == 0) m - 1 else rand.int(u256);
            const wide = @as(u512, a) * b;
            var prod: [8]u64 = undefined;
            inline for (0..8) |i| prod[i] = @truncate(wide >> (64 * i));
            const expected = wide_arith.rem512By4Limbs(prod, wide_arith.toLimbs(m));
            const actual = mulmod4Limbs(a, b, wide, m);
            try std.testing.expectEqual(expected, actual);
        }
    }
}

test "second-hit admission gate preserves hot cached primes against one-shot moduli" {
    mod_cache = @splat(.{});
    mod_cache_clock = 0;
    last_miss_mod = 0;

    const bn254_p: u256 = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;
    const oneshot: u256 = (@as(u256, 1) << 250) + 1234567;
    const repeated: u256 = (@as(u256, 1) << 251) + 7654321;

    // Two consecutive hits admit bn254_p into mod_cache.
    _ = mulmod4Limbs(7, 11, 77, bn254_p);
    try std.testing.expect(findCached(bn254_p) == null);
    _ = mulmod4Limbs(13, 17, 221, bn254_p);
    try std.testing.expect(findCached(bn254_p) != null);

    // One-shot modulus must NOT enter mod_cache or evict bn254_p.
    const a: u256 = oneshot - 3;
    const b: u256 = oneshot - 5;
    const wide = @as(u512, a) * b;
    var prod: [8]u64 = undefined;
    inline for (0..8) |i| prod[i] = @truncate(wide >> (64 * i));
    const expected = wide_arith.rem512By4Limbs(prod, wide_arith.toLimbs(oneshot));
    try std.testing.expectEqual(expected, mulmod4Limbs(a, b, wide, oneshot));
    try std.testing.expect(findCached(oneshot) == null);
    try std.testing.expect(findCached(bn254_p) != null);

    // Second consecutive hit on a different modulus admits it cleanly.
    _ = mulmod4Limbs(3, 5, 15, repeated);
    try std.testing.expect(findCached(repeated) == null);
    _ = mulmod4Limbs(3, 5, 15, repeated);
    try std.testing.expect(findCached(repeated) != null);
    try std.testing.expect(findCached(bn254_p) != null);
}
