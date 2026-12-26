// P256VERIFY (0x100, EIP-7951): ECDSA verification over secp256r1.
//
// Field elements are Montgomery residues x 2^288 modulo p = 2^256 - 2^224 + 2^192 + 2^96 - 1. They fit
// in 256 bits and may lie between p and 2^256. The factor 2^288 makes the reduction free of
// multiplications: -1/p = 1 modulo 2^96, so three words of the product are cancelled at a time.
#ifndef GE_PRECOMPILE_P256_H
#define GE_PRECOMPILE_P256_H
#include "precompile_curve.h"
#include "precompile_p256_table.h"

constant U256 GE_P256_P = {{0xffffffff, 0xffffffff, 0xffffffff, 0, 0, 0, 1, 0xffffffff}};
constant U256 GE_P256_N = {{0xfc632551, 0xf3b9cac2, 0xa7179e84, 0xbce6faad, 0xffffffff, 0xffffffff, 0, 0xffffffff}};
#define GE_P256_N_INV 0x11ff43b1u  // n^-1 modulo 2^30
#define GE_P256_P_INV 0x3fffffffu  // p^-1 modulo 2^30

// r + c 2^256 modulo p for a small signed c, with 2^256 = 2^224 - 2^192 - 2^96 + 1.
// The second round is rare and leaves no carry.
GE_FN U256 p256_fold(U256 r, int c) {
    for (uint n = 0; n < 2u && c != 0; ++n) {
        long s = 0;
        GE_UNROLL for (uint i = 0; i < 8u; ++i) {
            s += long(r.l[i]);
            if (i == 0u || i == 7u) s += c;
            if (i == 3u || i == 6u) s -= c;
            r.l[i] = uint(s);
            s >>= 32;
        }
        c = int(s);
    }
    return r;
}
GE_FN U256 p256_add(U256 a, U256 b) {
    U256 r;
    uint c = ge_add8(a, b, r);
    return p256_fold(r, int(c));
}
GE_FN U256 p256_sub(U256 a, U256 b) {
    U256 r;
    uint c = ge_sub8(a, b, r);
    return p256_fold(r, -int(c));
}
// t / 2^288 modulo p. The words 0..2, then 3..5, then 6..8 are the multipliers of p.
GE_FN U256 p256_reduce(GeWide t) {
    uint a = t.l[0], b = t.l[1], c = t.l[2], k = 0u;
    uint d = ge_adc(t.l[3], a, k), e = ge_adc(t.l[4], b, k), f = ge_adc(t.l[5], c, k);
    U256 r;
    long s = long(k) + t.l[6] + a + d;
    uint g = uint(s);
    s = (s >> 32) + t.l[7] + b + e - a;
    uint h = uint(s);
    s = (s >> 32) + t.l[8] + c + f + a - b;
    uint i = uint(s);
    s = (s >> 32) + t.l[9] + b + d + g - c;
    r.l[0] = uint(s);
    s = (s >> 32) + t.l[10] + c + e + h - d;
    r.l[1] = uint(s);
    s = (s >> 32) + t.l[11] + f + d + i - e;
    r.l[2] = uint(s);
    s = (s >> 32) + t.l[12] + e + g - f;
    r.l[3] = uint(s);
    s = (s >> 32) + t.l[13] + f + h - g;
    r.l[4] = uint(s);
    s = (s >> 32) + t.l[14] + i + g - h;
    r.l[5] = uint(s);
    s = (s >> 32) + t.l[15] + h - i;
    r.l[6] = uint(s);
    s = (s >> 32) + long(i);
    r.l[7] = uint(s);
    return p256_fold(r, int(s >> 32));
}
GE_CALL U256 p256_mul(U256 a, U256 b) { return p256_reduce(ge_wide_mul(a, b)); }
GE_CALL U256 p256_sqr(U256 a) { return p256_reduce(ge_wide_sqr(a)); }
GE_FN U256 p256_canon(U256 a) {
    U256 r, p = GE_P256_P;
    return ge_sub8(a, p, r) != 0u ? a : r;
}
GE_FN U256 p256_small(U256 a, uint k) {
    uint c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) a.l[i] = ge_mac(a.l[i], k, 0u, c);
    return p256_fold(a, int(c));
}
GE_FN U256 p256_half(U256 a) {
    U256 p = GE_P256_P, r;
    uint mask = 0u - (a.l[0] & 1u), c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = ge_adc(a.l[i], p.l[i] & mask, c);
    GE_UNROLL for (uint i = 0; i < 7u; ++i) r.l[i] = (r.l[i] >> 1) | (r.l[i + 1u] << 31);
    r.l[7] = (r.l[7] >> 1) | (c << 31);
    return r;
}
// 2^288 and 2^576 modulo p.
GE_FN U256 p256_one() {
    return U256{{0, 1, 0, 0, 0xffffffff, 0xffffffff, 0xffffffff, 0xfffffffe}};
}
GE_FN U256 p256_enter(U256 a) {
    U256 r2 = {{2, 5, 3, 0xfffffffe, 0xfffffff9, 0xfffffffb, 0xfffffffc, 0xfffffffc}};
    return p256_mul(a, r2);
}
// The residue of 1 / a, 0 for a = 0.
GE_FN U256 p256_inv(U256 a) {
    U256 i = ge_inv256(p256_canon(a), GE_P256_P, GE_P256_P_INV);
    return p256_enter(p256_enter(i));
}

struct P256Field {
    typedef U256 E;
    static constexpr constant bool A3 = true;
    static E zero() { return u256_zero(); }
    static E one() { return p256_one(); }
    static E add(E a, E b) { return p256_add(a, b); }
    static E sub(E a, E b) { return p256_sub(a, b); }
    static E small(E a, uint k) { return p256_small(a, k); }
    static E halve(E a) { return p256_half(a); }
    static E mul(E a, E b) { return p256_mul(a, b); }
    static E sqr(E a) { return p256_sqr(a); }
    static bool is_zero(E a) { return u256_is_zero(p256_canon(a)); }
    static bool maybe_zero(E a) { return a.l[0] + 1u <= 1u; }
};

// Odd multiples 1 .. 31 of a point as affine points.
GE_FN void p256_table(U256 x, U256 y, thread GeTable<P256Field, 16>& t) {
    U256 i = p256_inv(curve_table<P256Field, 16>(x, y, t));
    U256 ii = p256_sqr(i);
    i = p256_mul(ii, i);
    for (uint k = 0; k < 16u; ++k) {
        t.x[k] = p256_mul(t.x[k], ii);
        t.y[k] = p256_mul(t.y[k], i);
    }
}
// u1 G + u2 (x, y) for u2 != 0.
GE_FN GePoint<P256Field> p256_combine(U256 u1, U256 u2, U256 x, U256 y) {
    GeTable<P256Field, 16> t;
    p256_table(x, y, t);
    U256 comb = curve_comb_bits(u1, GE_P256_N);
    uint flip = 0u;
    if ((u2.l[0] & 1u) == 0u) {  // the digits need an odd scalar
        u2 = u256_sub(GE_P256_N, u2);
        flip = 1u;
    }
    uint sign = flip, at = curve_digit(u2, 52u, 51u, sign);
    GePoint<P256Field> r = {t.x[at], t.y[at], p256_one(), 0u};
    if (sign != 0u) r.y = field_neg<P256Field>(r.y);
    for (uint step = 1; step < 256u; ++step) {
        uint bit = 255u - step;
        curve_double<P256Field>(r);
        for (uint part = 0; part < 2u; ++part) {
            U256 px, py;
            if (part == 0u) {
                if (bit % 5u != 0u) continue;
                sign = flip;
                at = curve_digit(u2, 52u, bit / 5u, sign);
                px = t.x[at];
                py = t.y[at];
            } else {
                if (bit > 31u) continue;
                at = curve_comb_column(comb, bit, sign);
                px = curve_table_word(GE_P256_COMB + at * 16u);
                py = curve_table_word(GE_P256_COMB + at * 16u + 8u);
            }
            if (sign != 0u) py = field_neg<P256Field>(py);
            curve_add_affine<P256Field>(r, px, py, px, false);
        }
    }
    return r;
}
// True when (r, s) is a signature of h under the key (x, y).
GE_CALL bool p256_verify(U256 h, U256 r, U256 s, U256 x, U256 y) {
    U256 n = GE_P256_N, p = GE_P256_P;
    if (u256_is_zero(r) || u256_is_zero(s) || !u256_lt(r, n) || !u256_lt(s, n)) return false;
    if (!u256_lt(x, p) || !u256_lt(y, p)) return false;
    x = p256_enter(x);
    y = p256_enter(y);
    U256 b = {{0xdc30061d, 0x29c4bddf, 0xd89cdf62, 0x9c542a73, 0xacf005cc, 0xf7212ed6, 0x09721a8e, 0xe0b74e51}};
    U256 rhs = p256_add(p256_mul(p256_sub(p256_sqr(x), p256_small(p256_one(), 3u)), x), b);
    if (!P256Field::is_zero(p256_sub(p256_sqr(y), rhs))) return false;
    U256 w = ge_inv256(s, n, GE_P256_N_INV);
    GePoint<P256Field> q = p256_combine(u256_mulmod(h, w, n), u256_mulmod(r, w, n), x, y);
    if (q.inf != 0u) return false;
    // The x coordinate is below p < 2 n, so it is r or r + n.
    U256 zz = p256_sqr(q.z);
    if (P256Field::is_zero(p256_sub(q.x, p256_mul(p256_enter(r), zz)))) return true;
    U256 rn;
    if (u256_add_carry(r, n, rn) || !u256_lt(rn, p)) return false;
    return P256Field::is_zero(p256_sub(q.x, p256_mul(p256_enter(rn), zz)));
}

// P256VERIFY for an input of 160 bytes. Returns the output length: 32 (the number 1) or 0.
template <typename In>
GE_FN uint p256verify_run(thread const In& in, uint len, thread uint* out) {
    U256 h = pre_u256(in, len, 0u), r = pre_u256(in, len, 8u), s = pre_u256(in, len, 16u);
    U256 x = pre_u256(in, len, 24u), y = pre_u256(in, len, 32u);
    if (!p256_verify(h, r, s, x, y)) return 0u;
    pre_put(out, 0u, u256_one());
    return 32u;
}
#endif
