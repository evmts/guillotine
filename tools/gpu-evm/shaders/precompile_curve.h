// Points on y^2 = x^3 + a x + b with a = 0 or a = -3, over any field.
//
// F describes the field: `typedef E` (the element), `A3` (true for a = -3) and the static functions
// zero, one, add, sub, small (times a small integer), halve, mul, sqr, is_zero and maybe_zero (cheap;
// may say true for a non-zero element, never false for zero).
//
// The formulas are complete: equal, opposite and infinite operands give the right result.
#ifndef GE_PRECOMPILE_CURVE_H
#define GE_PRECOMPILE_CURVE_H
#include "precompile_field.h"

// (x / z^2, y / z^3). The point at infinity has inf = 1 and z = 1.
template <typename F>
struct GePoint { typename F::E x; typename F::E y; typename F::E z; uint inf; };

template <typename F>
GE_FN GePoint<F> curve_infinity() { return GePoint<F>{F::one(), F::one(), F::one(), 1u}; }

template <typename F>
GE_FN typename F::E field_neg(typename F::E a) { return F::sub(F::zero(), a); }

// The slope (3 x^2 + a z^4) / 2.
template <typename F>
GE_FN typename F::E curve_slope(typename F::E x, typename F::E zz) {
    if (F::A3) return F::halve(F::small(F::mul(F::sub(x, zz), F::add(x, zz)), 3u));
    return F::halve(F::small(F::sqr(x), 3u));
}
// p = 2 p. 3M + 4S for a = 0, 4M + 4S for a = -3. The group has no point with y = 0.
template <typename F>
GE_CALL void curve_double(thread GePoint<F>& p) {
    typedef typename F::E E;
    if (p.inf != 0u) return;
    E y = p.y;
    E s = F::sqr(y);
    E l = curve_slope<F>(p.x, F::A3 ? F::sqr(p.z) : p.z);
    E t = F::mul(p.x, s);
    E x = F::sub(F::sub(F::sqr(l), t), t);
    p.z = F::mul(y, p.z);
    p.y = F::sub(F::mul(l, F::sub(t, x)), F::sqr(s));
    p.x = x;
}
// p = p + q when both x coordinates over a common z are known: u1, s1 belong to p, u2, s2 to q, z is
// the product of the z values. Neither point is infinite.
template <typename F>
GE_FN void curve_chord(thread GePoint<F>& p, typename F::E u1, typename F::E s1, typename F::E u2,
                       typename F::E s2, typename F::E z) {
    typedef typename F::E E;
    E h = F::sub(u2, u1);
    E e = F::sub(s2, s1);
    if (F::maybe_zero(h) && F::is_zero(h)) {
        if (F::is_zero(e)) curve_double<F>(p);
        else p = curve_infinity<F>();
        return;
    }
    E h2 = F::sqr(h);
    E h3 = F::mul(h, h2);
    E v = F::mul(u1, h2);
    E x = F::sub(F::sub(F::sub(F::sqr(e), h3), v), v);
    p.y = F::sub(F::mul(e, F::sub(v, x)), F::mul(s1, h3));
    p.x = x;
    p.z = F::mul(z, h);
}
// p = p + (x2, y2). With `scaled`, p lives on the isomorphic curve with factor `scale` (see
// curve_table) and the affine point on the original curve. 8M + 3S, one more M when scaled.
template <typename F>
GE_CALL void curve_add_affine(thread GePoint<F>& p, typename F::E x2, typename F::E y2, typename F::E scale,
                              bool scaled) {
    typedef typename F::E E;
    E z = p.z;
    if (scaled) z = F::mul(z, scale);
    E zz = F::sqr(z);
    E u2 = F::mul(x2, zz);
    E s2 = F::mul(y2, F::mul(z, zz));
    if (p.inf != 0u) {
        p.x = u2;
        p.y = s2;
        p.inf = 0u;
        return;
    }
    curve_chord<F>(p, p.x, p.y, u2, s2, p.z);
}
// p = p + q, 12M + 4S.
template <typename F>
GE_CALL void curve_add(thread GePoint<F>& p, thread const GePoint<F>& q) {
    typedef typename F::E E;
    if (q.inf != 0u) return;
    if (p.inf != 0u) {
        p = q;
        return;
    }
    E z1 = F::sqr(p.z), z2 = F::sqr(q.z);
    E u1 = F::mul(p.x, z2), u2 = F::mul(q.x, z1);
    E s1 = F::mul(p.y, F::mul(q.z, z2)), s2 = F::mul(q.y, F::mul(p.z, z1));
    curve_chord<F>(p, u1, s1, u2, s2, F::mul(p.z, q.z));
}

// Odd multiples 1, 3, .., 2 N - 1 of a point as affine points on the isomorphic curve with factor
// zg: entry (x, y) stands for (x / zg^2, y / zg^3). The isomorphic curve has a zg^4 in place of a, so
// the formulas above work on it for a = 0 only.
template <typename F, uint N>
struct GeTable { typename F::E x[N]; typename F::E y[N]; };

// Adds 2 P again and again with both summands on a common z (Meloni), 4M + 2S per entry, then
// brings all entries to the last z. The difference of the x coordinates is the ratio of successive
// z values; it is never zero when the order of the point is a prime above 2 N. Returns zg.
template <typename F, uint N>
GE_FN typename F::E curve_table(typename F::E x, typename F::E y, thread GeTable<F, N>& t) {
    typedef typename F::E E;
    E ratio[N];
    E s = F::sqr(y);
    E l = curve_slope<F>(x, F::one());
    E px = F::mul(x, s);
    E py = F::sqr(s);
    E dx = F::sub(F::sub(F::sqr(l), px), px);
    E dy = F::sub(F::mul(l, F::sub(px, dx)), py);
    t.x[0] = px;
    t.y[0] = py;
    for (uint i = 1; i < N; ++i) {
        E e = F::sub(dx, px);
        E f = F::sub(dy, py);
        E c = F::sqr(e);
        E w1 = F::mul(dx, c);
        E w2 = F::mul(px, c);
        dy = F::mul(dy, F::sub(w1, w2));
        px = F::sub(F::sub(F::sqr(f), w1), w2);
        py = F::sub(F::mul(f, F::sub(w1, px)), dy);
        dx = w1;
        ratio[i] = e;
        t.x[i] = px;
        t.y[i] = py;
    }
    E z = ratio[N - 1u];
    for (uint k = 1; k < N; ++k) {
        uint i = N - 1u - k;
        E zz = F::sqr(z);
        t.x[i] = F::mul(t.x[i], zz);
        t.y[i] = F::mul(t.y[i], F::mul(zz, z));
        if (i > 0u) z = F::mul(z, ratio[i]);
    }
    return F::mul(y, z);
}

// ------------------------------------------------------------ scalars
// An odd number k below 2^(5 n) is the sum of digit(i) 32^i for i < n with odd digits between -31
// and 31. Returns the table entry (|digit| - 1) / 2 and flips `sign` for a negative digit.
GE_FN uint curve_digit(thread const U256& k, uint n, uint i, thread uint& sign) {
    uint at = i * 5u, w = at >> 5, s = at & 31u;
    uint v = w < 8u ? k.l[w & 7u] >> s : 0u;
    if (s > 26u && w < 7u) v |= k.l[(w + 1u) & 7u] << (32u - s);
    v = (v & 63u) | 1u;
    if (i + 1u == n) return (v >> 1) & 15u;
    bool negative = v < 32u;
    sign ^= negative ? 1u : 0u;
    return (negative ? 31u - v : v - 33u) >> 1;
}
// b with 2 b - (2^256 - 1) = k modulo the odd group order n: bit i of b is the sign of 2^i.
GE_FN U256 curve_comb_bits(U256 k, U256 n) {
    U256 r = k;
    uint top = 1u;
    if ((k.l[0] & 1u) == 0u) {
        r = u256_add(k, u256_not(n));
        top = 0u;
    }
    GE_UNROLL for (uint i = 0; i < 7u; ++i) r.l[i] = (r.l[i] >> 1) | (r.l[i + 1u] << 31);
    r.l[7] = (r.l[7] >> 1) | (top << 31);
    return r;
}
// Column i of a signed comb with 8 teeth, 32 bits apart: table entry (7 bits) and sign (1 = negative).
// Entry e holds 2^224 G + the sum over j < 7 of (bit j of e ? 1 : -1) 2^(32 j) G.
GE_FN uint curve_comb_column(thread const U256& b, uint i, thread uint& sign) {
    uint v = 0u;
    GE_UNROLL for (uint j = 0; j < 8u; ++j) v |= ((b.l[j] >> i) & 1u) << j;
    sign = (v >> 7) ^ 1u;
    return (sign != 0u ? ~v : v) & 127u;
}
GE_FN U256 curve_table_word(constant const uint* p) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = p[i];
    return r;
}
#endif
