// Building blocks of the prime fields: carries, 256-bit products and squares, modular inversion.
//
// Numbers on the M4 GPU (lane-cycles, .scratch/notes/crypto.md): a 32x32+64 multiply-add costs about
// 6, an addition or a comparison 1. Carries therefore go through 32-bit comparisons, and one level of
// Karatsuba beats the schoolbook product (550 against 620 for a secp256k1 multiplication).
#ifndef GE_PRECOMPILE_FIELD_H
#define GE_PRECOMPILE_FIELD_H
#include "u256.h"

// A function that stays out of line. Large point and tower formulas call the field operations, so
// inlining them everywhere would multiply the size of the kernel and its compile time.
#define GE_CALL __attribute__((noinline)) static

GE_FN uint ge_lo(ulong x) { return as_type<uint2>(x).x; }
GE_FN uint ge_hi(ulong x) { return as_type<uint2>(x).y; }

// x + y + c, c gets the carry out. The carry in is 0 or 1.
GE_FN uint ge_adc(uint x, uint y, thread uint& c) {
    uint s = x + y;
    uint t = s + c;
    c = (s < x ? 1u : 0u) + (t < c ? 1u : 0u);
    return t;
}
// x - y - c, c gets the borrow out. The borrow in is 0 or 1.
GE_FN uint ge_sbb(uint x, uint y, thread uint& c) {
    uint d = x - y;
    uint t = d - c;
    c = (x < y ? 1u : 0u) + (d < c ? 1u : 0u);
    return t;
}
// Low word of a * b + x + c, c gets the high word. Never overflows.
GE_FN uint ge_mac(uint a, uint b, uint x, thread uint& c) {
    uint s = x + c;
    ulong t = ulong(a) * b + as_type<ulong>(uint2(s, s < c ? 1u : 0u));
    c = ge_hi(t);
    return ge_lo(t);
}

// a + b, returns the carry.
GE_FN uint ge_add8(U256 a, U256 b, thread U256& r) {
    uint c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = ge_adc(a.l[i], b.l[i], c);
    return c;
}
// a - b, returns the borrow.
GE_FN uint ge_sub8(U256 a, U256 b, thread U256& r) {
    uint c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = ge_sbb(a.l[i], b.l[i], c);
    return c;
}

// ------------------------------------------------------------ products
struct GeWide { uint l[16]; };

// Eight-word product of two four-word numbers.
GE_FN void ge_mul4(thread uint* r, thread const uint* a, thread const uint* b) {
    uint c = 0u;
    GE_UNROLL for (uint j = 0; j < 4u; ++j) r[j] = ge_mac(a[0], b[j], 0u, c);
    r[4] = c;
    GE_UNROLL for (uint i = 1; i < 4u; ++i) {
        c = 0u;
        GE_UNROLL for (uint j = 0; j < 4u; ++j) r[i + j] = ge_mac(a[i], b[j], r[i + j], c);
        r[i + 4u] = c;
    }
}
// d = |a - b| for four words. Returns 1 when a is below b.
GE_FN uint ge_diff4(thread uint* d, thread const uint* a, thread const uint* b) {
    uint n = 0u;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) d[i] = ge_sbb(a[i], b[i], n);
    uint c = n, flip = 0u - n;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        uint x = (d[i] ^ flip) + c;
        c = x < c ? 1u : 0u;
        d[i] = x;
    }
    return n;
}
// a * b with a = a0 + a1 2^128: the middle term is a0 b0 + a1 b1 + (a0 - a1)(b1 - b0).
GE_FN GeWide ge_wide_mul(U256 a, U256 b) {
    uint low[8], high[8], mid[8], da[4], db[4];
    ge_mul4(low, a.l, b.l);
    ge_mul4(high, a.l + 4, b.l + 4);
    uint negative = ge_diff4(da, a.l, a.l + 4) ^ ge_diff4(db, b.l + 4, b.l);
    ge_mul4(mid, da, db);
    GeWide r;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        r.l[i] = low[i];
        r.l[12u + i] = high[4u + i];
    }
    uint c = 0u, one = negative, flip = 0u - negative;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint s = (i < 4u ? low[(4u + i) & 7u] : high[(i - 4u) & 7u]) + c;
        uint k = s < c ? 1u : 0u;
        s += low[i];
        k += s < low[i] ? 1u : 0u;
        s += high[i];
        k += s < high[i] ? 1u : 0u;
        uint m = mid[i] ^ flip;
        s += m;
        k += s < m ? 1u : 0u;
        s += one;
        k += s < one ? 1u : 0u;
        one = 0u;
        r.l[4u + i] = s;
        c = k;
    }
    // A negative middle product entered as 2^256 - mid.
    c -= negative;
    GE_UNROLL for (uint i = 12; i < 16u; ++i) {
        uint s = r.l[i] + c;
        c = s < c ? 1u : 0u;
        r.l[i] = s;
    }
    return r;
}
// a * a: the products above the diagonal, doubled, plus the squares.
GE_FN GeWide ge_wide_sqr(U256 a) {
    GeWide r;
    uint c = 0u;
    r.l[0] = 0u;
    GE_UNROLL for (uint j = 1; j < 8u; ++j) r.l[j] = ge_mac(a.l[0], a.l[j], 0u, c);
    r.l[8] = c;
    GE_UNROLL for (uint i = 1; i < 7u; ++i) {
        c = 0u;
        GE_UNROLL for (uint j = 0; j < 8u; ++j) {
            if (j > i) r.l[i + j] = ge_mac(a.l[i], a.l[j], r.l[i + j], c);
        }
        r.l[i + 8u] = c;
    }
    r.l[15] = r.l[14] >> 31;
    GE_UNROLL for (uint n = 0; n < 13u; ++n) r.l[14u - n] = (r.l[14u - n] << 1) | (r.l[13u - n] >> 31);
    r.l[1] <<= 1;
    c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        r.l[2u * i] = ge_mac(a.l[i], a.l[i], r.l[2u * i], c);
        uint s = r.l[2u * i + 1u] + c;
        c = s < c ? 1u : 0u;
        r.l[2u * i + 1u] = s;
    }
    return r;
}

// ------------------------------------------------------------ inversion
// Bernstein and Yang, "Fast constant-time gcd computation and modular inversion", in the form of
// libsecp256k1 (modinv32): 30 division steps on the low words, then the 2x2 matrix is applied to
// the full numbers. N signed limbs of 30 bits hold a number between -2 m and 2 m.
#define GE_M30 0x3fffffff

template <uint N> struct GeSigned { int v[N]; };
struct GeSteps { int u; int v; int q; int r; };

// 30 division steps from the low bits of f and g. zeta is -(delta + 1/2).
GE_FN GeSteps ge_divsteps(thread int& zeta, uint f, uint g) {
    uint u = 1u, v = 0u, q = 0u, r = 1u;
    int z = zeta;
    for (uint i = 0; i < 30u; ++i) {
        bool odd = (g & 1u) != 0u;
        bool low = z < 0;
        if (odd) {
            g += low ? 0u - f : f;
            q += low ? 0u - u : u;
            r += low ? 0u - v : v;
        }
        bool swap = odd && low;
        z = (swap ? ~z : z) - 1;
        if (swap) {
            f += g;
            u += q;
            v += r;
        }
        g >>= 1;
        u <<= 1;
        v <<= 1;
    }
    zeta = z;
    return GeSteps{int(u), int(v), int(q), int(r)};
}
// (f, g) = t (f, g) / 2^30, exact.
template <uint N>
GE_FN void ge_steps_fg(thread GeSigned<N>& f, thread GeSigned<N>& g, GeSteps t) {
    long cf = long(t.u) * f.v[0] + long(t.v) * g.v[0];
    long cg = long(t.q) * f.v[0] + long(t.r) * g.v[0];
    cf >>= 30;
    cg >>= 30;
    GE_UNROLL for (uint i = 1; i < N; ++i) {
        int fi = f.v[i], gi = g.v[i];
        cf += long(t.u) * fi + long(t.v) * gi;
        cg += long(t.q) * fi + long(t.r) * gi;
        f.v[i - 1u] = int(cf) & GE_M30;
        g.v[i - 1u] = int(cg) & GE_M30;
        cf >>= 30;
        cg >>= 30;
    }
    f.v[N - 1u] = int(cf);
    g.v[N - 1u] = int(cg);
}
// (d, e) = t (d, e) / 2^30 modulo m. The inputs and the results lie between -2 m and m.
template <uint N>
GE_FN void ge_steps_de(thread GeSigned<N>& d, thread GeSigned<N>& e, GeSteps t, thread const GeSigned<N>& m,
                       uint m_inv) {
    int sd = d.v[N - 1u] >> 31, se = e.v[N - 1u] >> 31;
    int md = (t.u & sd) + (t.v & se);
    int me = (t.q & sd) + (t.r & se);
    long cd = long(t.u) * d.v[0] + long(t.v) * e.v[0];
    long ce = long(t.q) * d.v[0] + long(t.r) * e.v[0];
    md -= int((m_inv * uint(cd) + uint(md)) & uint(GE_M30));
    me -= int((m_inv * uint(ce) + uint(me)) & uint(GE_M30));
    cd = (cd + long(m.v[0]) * md) >> 30;
    ce = (ce + long(m.v[0]) * me) >> 30;
    GE_UNROLL for (uint i = 1; i < N; ++i) {
        int di = d.v[i], ei = e.v[i];
        cd += long(t.u) * di + long(t.v) * ei + long(m.v[i]) * md;
        ce += long(t.q) * di + long(t.r) * ei + long(m.v[i]) * me;
        d.v[i - 1u] = int(cd) & GE_M30;
        e.v[i - 1u] = int(ce) & GE_M30;
        cd >>= 30;
        ce >>= 30;
    }
    d.v[N - 1u] = int(cd);
    e.v[N - 1u] = int(ce);
}
template <uint N>
GE_FN void ge_carry30(thread GeSigned<N>& x) {
    GE_UNROLL for (uint i = 0; i + 1u < N; ++i) {
        x.v[i + 1u] += x.v[i] >> 30;
        x.v[i] &= GE_M30;
    }
}
// x^-1 modulo an odd m, 0 for x = 0. x must be below m. m_inv is m^-1 modulo 2^30.
// ROUNDS * 30 must reach (45907 bits + 26313) / 19929 steps: 20 rounds for 256 bits, 30 for 384.
template <uint N>
GE_FN GeSigned<N> ge_modinv(thread const GeSigned<N>& x, thread const GeSigned<N>& m, uint m_inv, uint rounds) {
    GeSigned<N> d, e, f = m, g = x;
    GE_UNROLL for (uint i = 0; i < N; ++i) {
        d.v[i] = 0;
        e.v[i] = i == 0u ? 1 : 0;
    }
    int zeta = -1;
    for (uint k = 0; k < rounds; ++k) {
        GeSteps t = ge_divsteps(zeta, uint(f.v[0]), uint(g.v[0]));
        ge_steps_de(d, e, t, m, m_inv);
        ge_steps_fg(f, g, t);
    }
    // f is 1 or -1 now and d is the inverse with the sign of f.
    int add = d.v[N - 1u] >> 31, flip = f.v[N - 1u] >> 31;
    GE_UNROLL for (uint i = 0; i < N; ++i) d.v[i] = ((d.v[i] + (m.v[i] & add)) ^ flip) - flip;
    ge_carry30(d);
    add = d.v[N - 1u] >> 31;
    GE_UNROLL for (uint i = 0; i < N; ++i) d.v[i] += m.v[i] & add;
    ge_carry30(d);
    return d;
}

// Conversion between W words of 32 bits and N limbs of 30 bits.
template <uint N, uint W>
GE_FN GeSigned<N> ge_to30(thread const uint* x) {
    GeSigned<N> r;
    GE_UNROLL for (uint i = 0; i < N; ++i) {
        uint bit = 30u * i, w = bit >> 5, s = bit & 31u;
        uint v = w < W ? x[min(w, W - 1u)] >> s : 0u;
        if (s > 2u && w + 1u < W) v |= x[min(w + 1u, W - 1u)] << (32u - s);
        r.v[i] = int(v & uint(GE_M30));
    }
    return r;
}
template <uint N, uint W>
GE_FN void ge_from30(thread uint* r, thread const GeSigned<N>& x) {
    GE_UNROLL for (uint i = 0; i < W; ++i) {
        uint bit = 32u * i, w = bit / 30u, s = bit % 30u;
        uint v = uint(x.v[w]) >> s;
        if (w + 1u < N) v |= uint(x.v[min(w + 1u, N - 1u)]) << (30u - s);
        r[i] = v;
    }
}
// x^-1 modulo m for 256-bit numbers.
GE_CALL U256 ge_inv256(U256 x, U256 m, uint m_inv) {
    GeSigned<9> a = ge_to30<9, 8>(x.l), n = ge_to30<9, 8>(m.l);
    GeSigned<9> y = ge_modinv<9>(a, n, m_inv, 20u);
    U256 r;
    ge_from30<9, 8>(r.l, y);
    return r;
}
#endif
