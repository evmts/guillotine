// Powers modulo a number of up to 256 bits, odd or even. Everything but the window table stays in
// registers; the general code of precompile_modexp.h is about 20 times slower at this size.
//
// M is the modulus shifted left until its top bit is set and mu = floor((2^512 - 1) / M) - 2^256.
// For x < M 2^256 with the upper half h, q = h + floor(h mu / 2^256) is at most the quotient x / M
// and at least the quotient minus 5 (Barrett).
#ifndef GE_PRECOMPILE_BARRETT_H
#define GE_PRECOMPILE_BARRETT_H
#include "precompile_field.h"

GE_FN U256 barrett_inverse(U256 m) {
    // 2^512 - 1 - 2^256 M = (2^256 - 1 - M) 2^256 + (2^256 - 1), divided bit by bit.
    U256 rest = u256_not(m), q;
    for (uint i = 0; i < 8u; ++i) {
        uint word = 0u;
        for (uint bit = 0; bit < 32u; ++bit) {
            uint carry = rest.l[7] >> 31;
            GE_UNROLL for (uint k = 7; k > 0u; --k) rest.l[k] = (rest.l[k] << 1) | (rest.l[k - 1u] >> 31);
            rest.l[0] = (rest.l[0] << 1) | 1u;
            U256 less;
            uint borrow = ge_sub8(rest, m, less);
            bool take = carry >= borrow;
            rest = u256_select(rest, less, take);
            word = (word << 1) | (take ? 1u : 0u);
        }
        q.l[7u - i] = word;
    }
    return q;
}
// x modulo M for x < M 2^256.
GE_FN U256 barrett_reduce(GeWide x, U256 m, U256 mu) {
    U256 q, r;
    uint p[16], t[9], c, d;
    // The columns 0 to 5 of h mu are left out; they can change the result by one.
    GE_UNROLL for (uint i = 0; i < 8u; ++i) p[i] = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        c = 0u;
        GE_UNROLL for (uint j = 0; j < 8u; ++j) {
            if (i + j >= 6u) p[i + j] = ge_mac(x.l[8u + i], mu.l[j], p[i + j], c);
        }
        p[i + 8u] = c;
    }
    c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) q.l[i] = ge_adc(x.l[8u + i], p[8u + i], c);
    // x - q M is below 2^259, so nine words of the difference are enough.
    c = 0u;
    GE_UNROLL for (uint j = 0; j < 8u; ++j) t[j] = ge_mac(q.l[0], m.l[j], 0u, c);
    t[8] = c;
    GE_UNROLL for (uint i = 1; i < 8u; ++i) {
        c = 0u;
        GE_UNROLL for (uint j = 0; j < 8u; ++j) {
            if (i + j < 8u) t[i + j] = ge_mac(q.l[i], m.l[j], t[i + j], c);
            if (i + j == 8u) t[8] += q.l[i] * m.l[j] + c;
        }
    }
    c = 0u;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = ge_sbb(x.l[i], t[i], c);
    uint top = x.l[8] - t[8] - c;
    for (uint turn = 0; turn < 6u; ++turn) {
        U256 less;
        d = ge_sub8(r, m, less);
        if (top < d) break;
        r = less;
        top -= d;
    }
    return r;
}
GE_CALL U256 barrett_mul(U256 a, U256 b, U256 m, U256 mu) { return barrett_reduce(ge_wide_mul(a, b), m, mu); }
GE_CALL U256 barrett_sqr(U256 a, U256 m, U256 mu) { return barrett_reduce(ge_wide_sqr(a), m, mu); }
#endif
