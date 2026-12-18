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

/// Hot 64-byte (1-cache-line) Barrett entry scanned on every cache hit.
/// `modulus == 0` marks an empty slot since every cached 4-limb modulus is >= 2^192.
const HotModulus = struct {
    modulus: u256 = 0,
    mu_lo: u256 = 0,
};

/// Cold Knuth-D precomputation touched only on unreduced inputs (`a >= m or b >= m`).
const ColdModulus = struct {
    vn: [4]u64 = @splat(0),
    d_inv: u64 = 0,
};

comptime {
    if (@sizeOf(HotModulus) != 64) @compileError("HotModulus must fit in one 64-byte cache line");
}

/// Single thread-local struct so every lookup pays at most one `_tlv_get_addr`
/// call on Darwin/PIC platforms instead of one per way + shifts array.
const ModCache = struct {
    hot: [cache_ways]HotModulus = @splat(.{}),
    shifts: [cache_ways]u8 = @splat(0),
    clock: u8 = 0,
    cold: [cache_ways]ColdModulus = @splat(.{}),
    /// Second-hit admission candidate: a modulus must miss twice consecutively before
    /// paying `computeMuLo` and evicting an active cache way.
    last_miss_mod: u256 = 0,
};

threadlocal var mod_cache: ModCache = .{};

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
/// 4-entry thread-local hot cache; returns the way index or `null` on a miss.
/// `modulus == 0` marks an empty slot since every cached 4-limb modulus >= 2^192.
inline fn findCached(hot: *const [cache_ways]HotModulus, modulus: u256) ?usize {
    inline for (0..cache_ways) |i| {
        if (hot[i].modulus == modulus) return i;
    }
    return null;
}

noinline fn insertCached(cache: *ModCache, modulus: u256) usize {
    const slot: usize = cache.clock & (cache_ways - 1);
    cache.clock +%= 1;
    const entry = prepareModulus(modulus);
    invariant.assert(entry.valid and (entry.vn[3] >> 63) == 1, "barrett_mulmod: unnormalized");
    invariant.assert(entry.mu_lo >= 1, "barrett_mulmod.insertCached: Barrett mu_lo must be >= 1");
    cache.hot[slot] = .{ .modulus = entry.modulus, .mu_lo = entry.mu_lo };
    cache.shifts[slot] = entry.shift;
    cache.cold[slot] = .{ .vn = entry.vn, .d_inv = entry.d_inv };
    return slot;
}

noinline fn mulmod4LimbsSmallOrPow2(a: u256, b: u256, modulus: u256) u256 {
    return wide_arith.mulmod(a, b, modulus);
}

noinline fn mulmod4LimbsUnreduced(cache: *const ModCache, wide: u512, slot: usize) u256 {
    @branchHint(.cold);
    var product: [8]u64 = undefined;
    inline for (0..8) |i| product[i] = @truncate(wide >> (64 * i));
    const cold = &cache.cold[slot];
    return wide_arith.rem512By4LimbsPrecomp(product, cold.vn, cold.d_inv, @intCast(cache.shifts[slot]));
}

noinline fn mulmod4LimbsMiss(cache: *ModCache, wide: u512, modulus: u256, both_reduced: bool) u256 {
    if (modulus == cache.last_miss_mod) {
        cache.last_miss_mod = 0;
        const slot = insertCached(cache, modulus);
        if (both_reduced) {
            return reduceProductBarrett(wide, cache.hot[slot].modulus, cache.hot[slot].mu_lo, @intCast(cache.shifts[slot]));
        }
        return mulmod4LimbsUnreduced(cache, wide, slot);
    }
    cache.last_miss_mod = modulus;
    var product: [8]u64 = undefined;
    inline for (0..8) |i| product[i] = @truncate(wide >> (64 * i));
    return wide_arith.rem512By4Limbs(product, wide_arith.toLimbs(modulus));
}

/// Low 320 bits (5 limbs) of `a * b` without `u320`/`i512` LLVM legalization:
/// computes 10 full 64x64->128 products plus 3 low-only 64x64->64 products for limb 4.
inline fn mul256Low5(a: [4]u64, b: [4]u64) [5]u64 {
    const p00 = @as(u128, a[0]) * b[0];
    const r0: u64 = @truncate(p00);
    const c1: u64 = @truncate(p00 >> 64);

    const t1 = @as(u128, a[0]) * b[1] + c1;
    const t2 = @as(u128, a[1]) * b[0] + @as(u64, @truncate(t1));
    const r1: u64 = @truncate(t2);
    const c2: u128 = @as(u128, @as(u64, @truncate(t1 >> 64))) + @as(u64, @truncate(t2 >> 64));

    const s0 = @as(u128, a[0]) * b[2] + @as(u64, @truncate(c2));
    const s1 = @as(u128, a[1]) * b[1] + @as(u64, @truncate(s0));
    const s2 = @as(u128, a[2]) * b[0] + @as(u64, @truncate(s1));
    const r2: u64 = @truncate(s2);
    const c3: u128 = @as(u128, @as(u64, @truncate(c2 >> 64))) +
        @as(u64, @truncate(s0 >> 64)) + @as(u64, @truncate(s1 >> 64)) + @as(u64, @truncate(s2 >> 64));

    const w0 = @as(u128, a[0]) * b[3] + @as(u64, @truncate(c3));
    const w1 = @as(u128, a[1]) * b[2] + @as(u64, @truncate(w0));
    const w2 = @as(u128, a[2]) * b[1] + @as(u64, @truncate(w1));
    const w3 = @as(u128, a[3]) * b[0] + @as(u64, @truncate(w2));
    const r3: u64 = @truncate(w3);
    const c4: u64 = @as(u64, @truncate(c3 >> 64)) +%
        @as(u64, @truncate(w0 >> 64)) +% @as(u64, @truncate(w1 >> 64)) +%
        @as(u64, @truncate(w2 >> 64)) +% @as(u64, @truncate(w3 >> 64));

    const r4: u64 = c4 +% (a[1] *% b[3]) +% (a[2] *% b[2]) +% (a[3] *% b[1]);
    return .{ r0, r1, r2, r3, r4 };
}

/// Branchless single-pass 5-limb conditional subtraction: `if (r >= m) r -= m`
/// where `m` is a 4-limb value (`m[4] == 0`). Eliminates LLVM's `u320 -> i512`
/// legalization and double subtraction (`ngcs`).
inline fn sub5Cond(r: *[5]u64, m: [4]u64) void {
    const d0 = @subWithOverflow(r[0], m[0]);
    const d1a = @subWithOverflow(r[1], m[1]);
    const d1 = @subWithOverflow(d1a[0], @as(u64, d0[1]));
    const b1: u1 = d1a[1] | d1[1];
    const d2a = @subWithOverflow(r[2], m[2]);
    const d2 = @subWithOverflow(d2a[0], @as(u64, b1));
    const b2: u1 = d2a[1] | d2[1];
    const d3a = @subWithOverflow(r[3], m[3]);
    const d3 = @subWithOverflow(d3a[0], @as(u64, b2));
    const b3: u1 = d3a[1] | d3[1];
    const d4 = @subWithOverflow(r[4], @as(u64, b3));
    const keep_sub = d4[1] == 0;
    r[0] = if (keep_sub) d0[0] else r[0];
    r[1] = if (keep_sub) d1[0] else r[1];
    r[2] = if (keep_sub) d2[0] else r[2];
    r[3] = if (keep_sub) d3[0] else r[3];
    r[4] = if (keep_sub) d4[0] else r[4];
}

/// Extract `q_hi = floor((wide << s) / 2^256)` directly from the top 5 limbs
/// `w[3..8]` of `wide`, eliminating LLVM's 512-bit variable shift and 128B stack spill.
inline fn extractQHi(w: [8]u64, s: u6) [4]u64 {
    if (s == 0) return .{ w[4], w[5], w[6], w[7] };
    const rs: u6 = @intCast(64 - @as(u7, s));
    return .{
        (w[4] << s) | (w[3] >> rs),
        (w[5] << s) | (w[4] >> rs),
        (w[6] << s) | (w[5] >> rs),
        (w[7] << s) | (w[6] >> rs),
    };
}

/// Exact `(a * b) % m` when `a < m` and `b < m`.
/// Uses normalized Barrett reduction with zero divisions, 5-limb branchless
/// subtraction (no `u320`/`i512` legalization), and at most 3 conditional subtractions.
inline fn reduceProductBarrett(wide: u512, m: u256, mu_lo: u256, s: u6) u256 {
    var w: [8]u64 = undefined;
    inline for (0..8) |i| w[i] = @truncate(wide >> (64 * i));
    // X_n = wide << s < M * M_n < 2^512; q_hi = floor(X_n / 2^256).
    const q_hi = wide_arith.fromLimbs(extractQHi(w, s));
    const prod_hi: u256 = @truncate((@as(u512, q_hi) * mu_lo) >> 256);
    const q_hat: u256 = q_hi +% prod_hi;

    // 0 <= wide - q_hat * m < 4 * m < 2^258 < 2^320, so low 5 limbs are exact.
    const m_limbs = wide_arith.toLimbs(m);
    const qm = mul256Low5(wide_arith.toLimbs(q_hat), m_limbs);
    var r: [5]u64 = undefined;
    var borrow: u1 = 0;
    inline for (0..5) |i| {
        const d1 = @subWithOverflow(w[i], qm[i]);
        const d2 = @subWithOverflow(d1[0], @as(u64, borrow));
        r[i] = d2[0];
        borrow = d1[1] | d2[1];
    }
    sub5Cond(&r, m_limbs);
    sub5Cond(&r, m_limbs);
    sub5Cond(&r, m_limbs);
    return wide_arith.fromLimbs(.{ r[0], r[1], r[2], r[3] });
}

/// Out-of-line core receiving `cache` in a register so macOS/PIC resolves
/// `_tlv_get_addr` at most once in the caller instead of once per cache way,
/// and passing `both_reduced` (1 bit) instead of `(a, b)` (64 bytes).
noinline fn mulmod4LimbsWithCache(cache: *ModCache, wide: u512, modulus: u256, both_reduced: bool) u256 {
    var slot: usize = cache_ways;
    inline for (0..cache_ways) |i| {
        if (cache.hot[i].modulus == modulus) {
            slot = i;
            break;
        }
    }
    if (slot == cache_ways) {
        @branchHint(.unlikely);
        return mulmod4LimbsMiss(cache, wide, modulus, both_reduced);
    }
    if (both_reduced) {
        @branchHint(.likely);
        return reduceProductBarrett(wide, cache.hot[slot].modulus, cache.hot[slot].mu_lo, @intCast(cache.shifts[slot]));
    }
    return mulmod4LimbsUnreduced(cache, wide, slot);
}

/// Prechecked fast path for callers (`wide_arith.mulmod`) that have already verified
/// `(modulus >> 192) != 0` and `(modulus & (modulus - 1)) != 0`.
pub inline fn mulmod4LimbsPrechecked(wide: u512, modulus: u256, both_reduced: bool) u256 {
    return mulmod4LimbsWithCache(&mod_cache, wide, modulus, both_reduced);
}

/// Fast path for 4-limb non-power-of-two `mulmod(a, b, modulus)`:
/// - On cache hit with `a < modulus and b < modulus`: division-free cached Barrett reduction.
/// - On cache hit with unreduced inputs: Knuth-D using cached `(shift, vn, d_inv)`.
/// - On first cache miss: one-shot Knuth-D without paying `computeMuLo` or evicting
///   hot cached primes; promotes into `mod_cache` on the second consecutive hit.
pub fn mulmod4Limbs(a: u256, b: u256, wide: u512, modulus: u256) u256 {
    if ((modulus >> 192) == 0 or (modulus & (modulus - 1)) == 0) {
        @branchHint(.unlikely);
        return mulmod4LimbsSmallOrPow2(a, b, modulus);
    }
    return mulmod4LimbsWithCache(&mod_cache, wide, modulus, a < modulus and b < modulus);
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
            const actual = reduceProductBarrett(wide, entry.modulus, entry.mu_lo, entry.shift);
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
    mod_cache = .{};

    const bn254_p: u256 = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;
    const oneshot: u256 = (@as(u256, 1) << 250) + 1234567;
    const repeated: u256 = (@as(u256, 1) << 251) + 7654321;

    // Two consecutive hits admit bn254_p into mod_cache.
    _ = mulmod4Limbs(7, 11, 77, bn254_p);
    try std.testing.expect(findCached(&mod_cache.hot, bn254_p) == null);
    _ = mulmod4Limbs(13, 17, 221, bn254_p);
    try std.testing.expect(findCached(&mod_cache.hot, bn254_p) != null);

    // One-shot modulus must NOT enter mod_cache or evict bn254_p.
    const a: u256 = oneshot - 3;
    const b: u256 = oneshot - 5;
    const wide = @as(u512, a) * b;
    var prod: [8]u64 = undefined;
    inline for (0..8) |i| prod[i] = @truncate(wide >> (64 * i));
    const expected = wide_arith.rem512By4Limbs(prod, wide_arith.toLimbs(oneshot));
    try std.testing.expectEqual(expected, mulmod4Limbs(a, b, wide, oneshot));
    try std.testing.expect(findCached(&mod_cache.hot, oneshot) == null);
    try std.testing.expect(findCached(&mod_cache.hot, bn254_p) != null);

    // Second consecutive hit on a different modulus admits it cleanly.
    _ = mulmod4Limbs(3, 5, 15, repeated);
    try std.testing.expect(findCached(&mod_cache.hot, repeated) == null);
    _ = mulmod4Limbs(3, 5, 15, repeated);
    try std.testing.expect(findCached(&mod_cache.hot, repeated) != null);
    try std.testing.expect(findCached(&mod_cache.hot, bn254_p) != null);
}

test "mul256Low5 and sub5Cond match exact 320-bit arithmetic across edge carry/borrow cases" {
    var prng = std.Random.DefaultPrng.init(0x511b_50b5_ba22_e771);
    const rng = prng.random();
    const edge_words = [_]u256{
        0,
        1,
        std.math.maxInt(u64),
        @as(u256, 1) << 64,
        (@as(u256, 1) << 128) - 1,
        (@as(u256, 1) << 192) + 1,
        std.math.maxInt(u256),
        std.math.maxInt(u256) - 1,
    };
    for (edge_words) |a| {
        for (edge_words) |b| {
            const got = mul256Low5(wide_arith.toLimbs(a), wide_arith.toLimbs(b));
            const exact: u320 = @truncate(@as(u512, a) * b);
            inline for (0..5) |i| {
                try std.testing.expectEqual(@as(u64, @truncate(exact >> (64 * i))), got[i]);
            }
        }
    }
    const m: u256 = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;
    const m_limbs = wide_arith.toLimbs(m);
    for (0..256) |_| {
        const a = rng.int(u256);
        const b = rng.int(u256);
        const got = mul256Low5(wide_arith.toLimbs(a), wide_arith.toLimbs(b));
        const exact: u320 = @truncate(@as(u512, a) * b);
        inline for (0..5) |i| {
            try std.testing.expectEqual(@as(u64, @truncate(exact >> (64 * i))), got[i]);
        }
        // Test sub5Cond across multiples 0*m..4*m - 1.
        const mult: u320 = rng.intRangeAtMost(u320, 0, 3);
        const rem: u320 = rng.int(u256) % m;
        const val: u320 = mult * m + rem;
        var limbs: [5]u64 = undefined;
        inline for (0..5) |i| limbs[i] = @truncate(val >> (64 * i));
        sub5Cond(&limbs, m_limbs);
        sub5Cond(&limbs, m_limbs);
        sub5Cond(&limbs, m_limbs);
        try std.testing.expectEqual(@as(u64, 0), limbs[4]);
        try std.testing.expectEqual(@as(u256, @intCast(rem)), wide_arith.fromLimbs(.{ limbs[0], limbs[1], limbs[2], limbs[3] }));
    }
}

test "extractQHi matches 512-bit shift across all 64 shift counts and seeded inputs" {
    var prng = std.Random.DefaultPrng.init(0x5eed_9410_b007);
    const rng = prng.random();
    for (0..64) |s_usize| {
        const s: u6 = @intCast(s_usize);
        for (0..32) |round| {
            const wide: u512 = switch (round) {
                0 => 0,
                1 => std.math.maxInt(u512),
                2 => @as(u512, 1) << 255,
                3 => @as(u512, 1) << 256,
                4 => (@as(u512, 1) << 511),
                else => rng.int(u512),
            };
            var w: [8]u64 = undefined;
            inline for (0..8) |i| w[i] = @truncate(wide >> (64 * i));
            const got = wide_arith.fromLimbs(extractQHi(w, s));
            const want: u256 = @truncate((wide << s) >> 256);
            try std.testing.expectEqual(want, got);
        }
    }
}
