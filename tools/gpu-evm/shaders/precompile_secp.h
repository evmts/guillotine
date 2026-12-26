// secp256k1: public key recovery for ECRECOVER (0x01) and for batch sender recovery.
//
// Field elements are 256-bit numbers modulo p = 2^256 - 2^32 - 977 that may lie between p and 2^256;
// secp_canon gives the value below p. Q = u1 G + u2 R is computed with one chain of 125 doublings:
// u2 splits into two halves of 129 bits (GLV) with 26 odd digits of 5 bits each, and u1 uses a signed
// comb with 8 teeth. No digit is zero, so all lanes of a SIMD group run the same steps.
#ifndef GE_PRECOMPILE_SECP_H
#define GE_PRECOMPILE_SECP_H
#include "keccak.h"
#include "precompile_curve.h"
#include "precompile_secp_table.h"

constant U256 GE_SECP_P = {
    {0xfffffc2f, 0xfffffffe, 0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff}};
constant U256 GE_SECP_N = {
    {0xd0364141, 0xbfd25e8c, 0xaf48a03b, 0xbaaedce6, 0xfffffffe, 0xffffffff, 0xffffffff, 0xffffffff}};
#define GE_SECP_P_INV 0x2ddacacfu  // p^-1 modulo 2^30
#define GE_SECP_N_INV 0x2a774ec1u  // n^-1 modulo 2^30
#define GE_SECP_FOLD 977u          // 2^256 = 2^32 + 977 modulo p

// ------------------------------------------------------------ field
// r + c 2^256 modulo p for c below 2^20.
GE_FN U256 secp_fold(U256 r, uint c) {
    uint low = c * GE_SECP_FOLD;
    r.l[0] += low;
    uint k = c + (r.l[0] < low ? 1u : 0u);
    r.l[1] += k;
    if (r.l[1] < k) {  // one case in 2^32
        k = 1u;
        GE_UNROLL for (uint i = 2; i < 8u; ++i) {
            r.l[i] += k;
            k = r.l[i] < k ? 1u : 0u;
        }
        // On a second overflow r is below c (2^32 + 977) and takes the constant without a carry into limb 2.
        low = k * GE_SECP_FOLD;
        r.l[0] += low;
        r.l[1] += k + (r.l[0] < low ? 1u : 0u);
    }
    return r;
}
GE_FN U256 secp_add(U256 a, U256 b) {
    U256 r;
    uint c = ge_add8(a, b, r);
    return secp_fold(r, c);
}
GE_FN U256 secp_sub(U256 a, U256 b) {
    U256 r;
    uint c = ge_sub8(a, b, r);
    uint low = c * GE_SECP_FOLD;
    uint k = c + (r.l[0] < low ? 1u : 0u);
    r.l[0] -= low;
    bool more = r.l[1] < k;
    r.l[1] -= k;
    if (more) {
        k = 1u;
        GE_UNROLL for (uint i = 2; i < 8u; ++i) {
            uint x = r.l[i];
            r.l[i] = x - k;
            k = x < k ? 1u : 0u;
        }
        low = k * GE_SECP_FOLD;
        k += r.l[0] < low ? 1u : 0u;
        r.l[0] -= low;
        r.l[1] -= k;
    }
    return r;
}
GE_FN U256 secp_reduce(GeWide w) {
    U256 r;
    uint c = 0u, prev = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint s = w.l[i] + c;
        uint k = s < c ? 1u : 0u;
        s += prev;
        k += s < prev ? 1u : 0u;
        prev = w.l[8u + i];
        ulong t = ulong(prev) * GE_SECP_FOLD + as_type<ulong>(uint2(s, k));
        r.l[i] = ge_lo(t);
        c = ge_hi(t);
    }
    // (high, low) 2^256 is left, below 2^33.
    uint low = c + prev;
    uint high = low < c ? 1u : 0u;
    ulong t = ulong(low) * GE_SECP_FOLD + r.l[0];
    r.l[0] = ge_lo(t);
    uint k = 0u;
    r.l[1] = ge_adc(r.l[1], low, k);
    uint x = ge_hi(t) + high * GE_SECP_FOLD;
    r.l[1] += x;
    k += high + (r.l[1] < x ? 1u : 0u);
    GE_UNROLL for (uint i = 2; i < 8u; ++i) {
        r.l[i] += k;
        k = r.l[i] < k ? 1u : 0u;
    }
    // On overflow the value is below 2^66.
    r.l[0] += k != 0u ? GE_SECP_FOLD : 0u;
    k += k != 0u && r.l[0] < GE_SECP_FOLD ? 1u : 0u;
    r.l[1] += k;
    r.l[2] += r.l[1] < k ? 1u : 0u;
    return r;
}
GE_CALL U256 secp_mul(U256 a, U256 b) { return secp_reduce(ge_wide_mul(a, b)); }
GE_CALL U256 secp_sqr(U256 a) { return secp_reduce(ge_wide_sqr(a)); }
GE_FN U256 secp_sqr_n(U256 a, uint n) {
    for (uint i = 0; i < n; ++i) a = secp_sqr(a);
    return a;
}
GE_FN U256 secp_canon(U256 a) {
    U256 r, p = GE_SECP_P;
    return ge_sub8(a, p, r) != 0u ? a : r;
}
GE_FN bool secp_is_zero(U256 a) { return u256_is_zero(secp_canon(a)); }
GE_FN U256 secp_small(U256 a, uint k) {
    uint c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) a.l[i] = ge_mac(a.l[i], k, 0u, c);
    return secp_fold(a, c);
}
GE_FN U256 secp_half(U256 a) {
    U256 p = GE_SECP_P, r;
    uint mask = 0u - (a.l[0] & 1u), c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = ge_adc(a.l[i], p.l[i] & mask, c);
    GE_UNROLL for (uint i = 0; i < 7u; ++i) r.l[i] = (r.l[i] >> 1) | (r.l[i + 1u] << 31);
    r.l[7] = (r.l[7] >> 1) | (c << 31);
    return r;
}
GE_FN U256 secp_inv(U256 a) { return ge_inv256(secp_canon(a), GE_SECP_P, GE_SECP_P_INV); }

// The square root of x^3 + 7 with the given parity. False when x is not on the curve.
GE_FN bool secp_lift(U256 x, uint odd, thread U256& y) {
    U256 a = secp_add(secp_mul(secp_sqr(x), x), u256_u32(7u));
    // a^((p + 1) / 4). xN stands for a^(2^N - 1).
    U256 x2 = secp_mul(secp_sqr(a), a);
    U256 x3 = secp_mul(secp_sqr(x2), a);
    U256 x6 = secp_mul(secp_sqr_n(x3, 3u), x3);
    U256 x9 = secp_mul(secp_sqr_n(x6, 3u), x3);
    U256 x11 = secp_mul(secp_sqr_n(x9, 2u), x2);
    U256 x22 = secp_mul(secp_sqr_n(x11, 11u), x11);
    U256 x44 = secp_mul(secp_sqr_n(x22, 22u), x22);
    U256 x88 = secp_mul(secp_sqr_n(x44, 44u), x44);
    U256 x176 = secp_mul(secp_sqr_n(x88, 88u), x88);
    U256 x220 = secp_mul(secp_sqr_n(x176, 44u), x44);
    U256 x223 = secp_mul(secp_sqr_n(x220, 3u), x3);
    U256 t = secp_mul(secp_sqr_n(x223, 23u), x22);
    t = secp_mul(secp_sqr_n(t, 6u), x2);
    y = secp_canon(secp_sqr_n(t, 2u));
    if (!secp_is_zero(secp_sub(secp_sqr(y), a))) return false;
    if ((y.l[0] & 1u) != odd) y = u256_sub(GE_SECP_P, y);
    return true;
}

struct SecpField {
    typedef U256 E;
    static constexpr constant bool A3 = false;
    static E zero() { return u256_zero(); }
    static E one() { return u256_one(); }
    static E add(E a, E b) { return secp_add(a, b); }
    static E sub(E a, E b) { return secp_sub(a, b); }
    static E small(E a, uint k) { return secp_small(a, k); }
    static E halve(E a) { return secp_half(a); }
    static E mul(E a, E b) { return secp_mul(a, b); }
    static E sqr(E a) { return secp_sqr(a); }
    static bool is_zero(E a) { return secp_is_zero(a); }
    static bool maybe_zero(E a) { return a.l[0] == 0u || a.l[0] == 0u - GE_SECP_FOLD; }
};

// ------------------------------------------------------------ scalars
// k = k1 + k2 lambda modulo n with odd k1, k2 of at most 129 bits and a sign (1 = negative).
struct SecpSplit { U256 k1; U256 k2; uint s1; uint s2; };

GE_FN U256 secp_round384(U256 k, U256 g) {
    GeWide w = ge_wide_mul(k, g);
    U256 r = u256_zero();
    uint c = w.l[11] >> 31;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) r.l[i] = ge_adc(w.l[12u + i], 0u, c);
    r.l[4] = c;
    return r;
}
GE_FN SecpSplit secp_split(U256 k) {
    // Short vectors (a1, -b1) and (a2, a1) of the lattice x + y lambda = 0 modulo n.
    U256 a1 = {{0x9284eb15, 0xe86c90e4, 0xa7d46bcd, 0x3086d221, 0, 0, 0, 0}};
    U256 b1 = {{0x0abfe4c3, 0x6f547fa9, 0x010e8828, 0xe4437ed6, 0, 0, 0, 0}};
    U256 a2 = {{0x9d44cfd8, 0x57c1108d, 0xa8e2f3f6, 0x14ca50f7, 1, 0, 0, 0}};
    U256 g1 = {{0x45dbb031, 0xe893209a, 0x71e8ca7f, 0x3daa8a14, 0x9284eb15, 0xe86c90e4, 0xa7d46bcd, 0x3086d221}};
    U256 g2 = {{0x8ac47f71, 0x1571b4ae, 0x9df506c6, 0x221208ac, 0x0abfe4c4, 0x6f547fa9, 0x010e8828, 0xe4437ed6}};
    U256 c1 = secp_round384(k, g1);
    U256 c2 = secp_round384(k, g2);
    U256 k1 = u256_sub(k, u256_add(u256_mul(c1, a1), u256_mul(c2, a2)));
    U256 k2 = u256_sub(u256_mul(c1, b1), u256_mul(c2, a1));
    // Adding a lattice vector changes the parity but not the value.
    if ((k1.l[0] & 1u) == 0u) {
        k1 = u256_add(k1, a1);
        k2 = u256_sub(k2, b1);
    }
    if ((k2.l[0] & 1u) == 0u) {
        k1 = u256_add(k1, a2);
        k2 = u256_add(k2, a1);
    }
    return SecpSplit{u256_abs(k1), u256_abs(k2), k1.l[7] >> 31, k2.l[7] >> 31};
}

// ------------------------------------------------------------ recovery
// u1 G + u2 (x, y).
GE_FN GePoint<SecpField> secp_combine(U256 u1, U256 u2, U256 x, U256 y) {
    GeTable<SecpField, 16> t;
    U256 bx[16];  // x coordinates of the multiples of lambda (x, y)
    U256 zg = curve_table<SecpField, 16>(x, y, t);
    U256 beta = {{0x719501ee, 0xc1396c28, 0x12f58995, 0x9cf04975, 0xac3434e9, 0x6e64479e, 0x657c0710, 0x7ae96a2b}};
    for (uint i = 0; i < 16u; ++i) bx[i] = secp_mul(t.x[i], beta);
    SecpSplit k = secp_split(u2);
    U256 comb = curve_comb_bits(u1, GE_SECP_N);
    uint sign = k.s1, at = curve_digit(k.k1, 26u, 25u, sign);
    GePoint<SecpField> r = {t.x[at], t.y[at], u256_one(), 0u};
    if (sign != 0u) r.y = field_neg<SecpField>(r.y);
    for (uint step = 0; step < 126u; ++step) {
        uint bit = 125u - step;
        if (step != 0u) curve_double<SecpField>(r);
        for (uint part = step == 0u ? 1u : 0u; part < 3u; ++part) {
            U256 px, py;
            if (part < 2u) {
                if (bit % 5u != 0u) continue;
                sign = part == 0u ? k.s1 : k.s2;
                at = curve_digit(part == 0u ? k.k1 : k.k2, 26u, bit / 5u, sign);
                px = part == 0u ? t.x[at] : bx[at];
                py = t.y[at];
            } else {
                if (bit > 31u) continue;
                at = curve_comb_column(comb, bit, sign);
                px = curve_table_word(GE_SECP_COMB + at * 16u);
                py = curve_table_word(GE_SECP_COMB + at * 16u + 8u);
            }
            if (sign != 0u) py = field_neg<SecpField>(py);
            curve_add_affine<SecpField>(r, px, py, zg, part == 2u);
        }
    }
    r.z = secp_mul(r.z, zg);
    return r;
}
// Public key of the signature (r, s) over the hash z. `odd` is the parity of the y coordinate of
// the nonce point, whose x coordinate is r. False when there is no such key.
GE_CALL bool secp_recover(U256 z, U256 r, U256 s, uint odd, thread U256& x, thread U256& y) {
    U256 n = GE_SECP_N, ry;
    if (u256_is_zero(r) || u256_is_zero(s) || !u256_lt(r, n) || !u256_lt(s, n)) return false;
    if (!secp_lift(r, odd & 1u, ry)) return false;
    U256 w = ge_inv256(r, n, GE_SECP_N_INV);
    if (!u256_lt(z, n)) z = u256_sub(z, n);
    if (!u256_is_zero(z)) z = u256_sub(n, z);
    GePoint<SecpField> q = secp_combine(u256_mulmod(z, w, n), u256_mulmod(s, w, n), r, ry);
    if (q.inf != 0u) return false;
    U256 i = secp_inv(q.z);
    U256 ii = secp_sqr(i);
    x = secp_canon(secp_mul(q.x, ii));
    y = secp_canon(secp_mul(q.y, secp_mul(ii, i)));
    return true;
}
// The address of a public key as a number.
GE_FN U256 secp_address(U256 x, U256 y) { return u256_addr(addr_u256(keccak_words64(x, y))); }

// ECRECOVER for an input whose v is 27 or 28 (ecrecover_v_ok). Returns the output length, 0 or 32.
template <typename In>
GE_FN uint ecrecover_run(thread const In& in, uint len, thread uint* out) {
    U256 z = pre_u256(in, len, 0u), r = pre_u256(in, len, 16u), s = pre_u256(in, len, 24u);
    uint odd = (bswap32(pre_word(in, len, 15u)) & 1u) ^ 1u;
    U256 x, y;
    if (!secp_recover(z, r, s, odd, x, y)) return 0u;
    pre_put(out, 0u, secp_address(x, y));
    return 32u;
}
#endif
