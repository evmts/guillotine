// Division, remainder and modular arithmetic of u256.h, which includes this file.
//
// Schoolbook division with 32-bit quotient digits. The divisor is shifted left until its top bit
// is set. Digits come from the 3-by-2 method of Moeller and Granlund, "Improved division by
// invariant integers", algorithms 5 and 6. The built-in division of ulong takes 1,100 cycles on an
// M4 Pro, a digit about 50 (divisors below 2^64) or 115.
#ifndef GE_U256_DIV_H
#define GE_U256_DIV_H
#include "u256.h"

// ------------------------------------------------------------ digits
// floor((2^64 - 1) / d) - 2^32 for d >= 2^31. The float estimate lies 2,000 to 6,200 below the
// result; one correction step leaves an error of at most 1. tests/arith.zig checks every divisor.
GE_FN uint ge_reciprocal_word(uint d) {
    float f = 1.0f / float(d);
    uint v = uint(max(f * 18446744073709551616.0f - 4294971392.0f, 0.0f));
    ulong e = ge_join(~d, 0xffffffffu) - ulong(v) * d;
    uint c = uint(max(float(uint(e >> 16)) * (f * 65536.0f) - 0.015625f, 0.0f));
    v += c;
    e -= ulong(c) * d;
    return e >= d ? v + 1u : v;
}
// floor((2^96 - 1) / d) - 2^32 for d >= 2^63.
GE_FN uint ge_reciprocal(ulong d) {
    uint d1 = uint(d >> 32);
    uint d0 = uint(d);
    uint v = ge_reciprocal_word(d1);
    uint p = d1 * v + d0;
    if (p < d0) {
        --v;
        if (p >= d1) {
            --v;
            p -= d1;
        }
        p -= d1;
    }
    ulong t = ulong(v) * d0;
    p += uint(t >> 32);
    if (p < uint(t >> 32)) {
        --v;
        if (ge_join(p, uint(t)) >= d) --v;
    }
    return v;
}

struct GeStep { ulong r; uint q; };
// Quotient and remainder of (u, next) by d for u < d.
GE_FN GeStep ge_step(ulong u, uint next, ulong d, uint inv) {
    GeStep s;
    uint d1 = uint(d >> 32);
    ulong e = ulong(inv) * uint(u >> 32) + u;
    s.q = uint(e >> 32);
    s.r = ge_join(uint(u) - s.q * d1, next) - (ulong(uint(d)) * s.q + d);
    bool less = uint(s.r >> 32) < uint(e);
    s.q += less ? 1u : 0u;
    s.r += less ? 0ul : d;
    if (s.r >= d) {
        ++s.q;
        s.r -= d;
    }
    return s;
}

struct GeDiv64 { ulong q; ulong r; };
// a / b and a % b for b != 0, five times faster than the built-in operators.
GE_FN GeDiv64 ge_divmod64(ulong a, ulong b) {
    uint hi = uint(b >> 32);
    uint lead = hi != 0 ? clz(hi) : 32u + clz(uint(b));
    ulong d = b << lead;
    uint inv = ge_reciprocal(d);
    ulong low = a << lead;
    GeStep s = ge_step((a >> 1) >> (63u - lead), uint(low >> 32), d, inv);
    GeStep t = ge_step(s.r, uint(low), d, inv);
    GeDiv64 out;
    out.q = ge_join(s.q, t.q);
    out.r = t.r >> lead;
    return out;
}

struct GeDivisor {
    U256 d;     // divisor << lead, bit 255 set
    ulong top;  // its upper 64 bits
    uint inv;   // reciprocal of top
    uint lead;  // leading zero bits of the divisor
};
// One digit. u = (rem, next) as nine limbs with rem below n.d. Returns floor(u / n.d) and leaves
// the new remainder in rem. The step on the top limbs gives a digit that is at most one too large.
GE_FN uint ge_digit(thread U256& rem, uint next, thread const GeDivisor& n) {
    ulong u = ge_join(rem.l[7], rem.l[6]);
    GeStep s = ge_step(u, rem.l[5], n.top, n.inv);
    bool over = false;
    if (u == n.top) {
        // The digit is 2^32 - 1 or one less. The partial remainder can pass 2^64.
        s.q = 0xffffffffu;
        s.r = u + rem.l[5];
        over = s.r < u;
    }
    GE_UNROLL for (uint i = 5; i > 0; --i) rem.l[i] = rem.l[i - 1u];
    rem.l[0] = next;
    // Lower six limbs: rem - q * d, computed as rem + q * ~d + q - q * 2^192.
    uint c = s.q;
    if (n.lead < 128u) {
        GE_UNROLL for (uint i = 0; i < 4u; ++i) {
            ulong t = ulong(s.q) * (~n.d.l[i]) + rem.l[i] + c;
            rem.l[i] = uint(t);
            c = uint(t >> 32);
        }
    }
    GE_UNROLL for (uint i = 4; i < 6u; ++i) {
        ulong t = ulong(s.q) * (~n.d.l[i]) + rem.l[i] + c;
        rem.l[i] = uint(t);
        c = uint(t >> 32);
    }
    uint borrow = s.q - c;
    bool under = s.r < borrow && !over;
    s.r -= borrow;
    rem.l[6] = uint(s.r);
    rem.l[7] = uint(s.r >> 32);
    if (under) {
        --s.q;
        u256_add_carry(rem, n.d, rem);
    }
    return s.q;
}

struct U256Div { U256 q; U256 r; };
// a / b and a % b for b != 0. At most eight digits.
GE_FN U256Div u256_divmod(U256 a, U256 b) {
    U256Div out;
    out.q = u256_zero();
    out.r = a;
    uint la = u256_lead(a);
    GeDivisor n;
    n.lead = u256_lead(b);
    if (la > n.lead) return out;
    bool small = n.lead >= 192u;
    uint rest = 0;
    if (small) {
        n.top = ge_join(b.l[1], b.l[0]) << (n.lead & 63u);
    } else {
        n.d = u256_shl_bits(b, n.lead);
        n.top = ge_join(n.d.l[7], n.d.l[6]);
        GE_UNROLL for (uint i = 0; i < 6u; ++i) rest |= n.d.l[i];
    }
    if (n.top == 1ul << 63 && rest == 0) {
        out.q = u256_shr_bits(a, 255u - (n.lead & 255u));
        out.r = u256_and(a, u256_sub(b, u256_one()));
        return out;
    }
    n.inv = ge_reciprocal(n.top);
    // The quotient has at most e + 1 bits. The first digit takes the lowest (e % 32) + 1 bits that
    // do not fill a whole digit, so the remainder starts below the divisor.
    // (rem, next) = a << (la + e % 32) as nine limbs.
    uint e = n.lead - la;
    uint digits = (e >> 5) + 1u;
    uint s = (la & 31u) + (e & 31u);
    bool far = s >= 32u;
    s = 32u - (s & 31u);
    U256 x = ge_limbs_up(a, la >> 5);
    U256 rem;
    uint high = far ? x.l[7] : 0u;
    GE_UNROLL for (uint i = 8; i-- > 0;) {
        uint low = far ? (i > 0 ? x.l[i - 1u] : 0u) : x.l[i];
        rem.l[i] = ge_funnel(high, low, s);
        high = low;
    }
    uint next = ge_funnel(high, 0u, s);
    if (small) {
        ulong r = ge_join(rem.l[7], rem.l[6]);
        // The dividend limbs that follow. A step takes one at the top and adds a digit at the end.
        GE_UNROLL for (uint i = 7; i > 1u; --i) out.q.l[i] = rem.l[i - 2u];
        out.q.l[1] = next;
        for (uint k = 0; k < digits && k < 8u; ++k) {
            GeStep t = ge_step(r, out.q.l[7], n.top, n.inv);
            r = t.r;
            GE_UNROLL for (uint i = 7; i > 0; --i) out.q.l[i] = out.q.l[i - 1u];
            out.q.l[0] = t.q;
        }
        out.r = u256_u64(r >> (n.lead & 63u));
        return out;
    }
    // Digits enter at the end of (rem, next), where the dividend leaves limbs free.
    for (uint k = 0; k < digits && k < 6u; ++k) next = ge_digit(rem, next, n);
    out.q.l[0] = next;
    GE_UNROLL for (uint i = 1; i < 6u; ++i) out.q.l[i] = i < digits ? rem.l[i - 1u] : 0u;
    out.r = u256_shr_bits(rem, n.lead);
    return out;
}
// (hi, lo) % b for hi < b. At most eight digits.
GE_FN U256 ge_mod_wide(U256 hi, U256 lo, U256 b) {
    GeDivisor n;
    n.lead = u256_lead(b);
    n.d = u256_shl_bits(b, n.lead);
    n.top = ge_join(n.d.l[7], n.d.l[6]);
    n.inv = ge_reciprocal(n.top);
    // Leading digits that are 0 because hi * 2^(32 * skip) is still below b.
    uint skip = (max(u256_lead(hi) - n.lead, 1u) - 1u) >> 5;
    uint limbs = (n.lead >> 5) + skip;
    if (limbs != 0) {
        hi = u256_or(ge_limbs_up(hi, limbs), ge_limbs_down(lo, 8u - limbs));
        lo = ge_limbs_up(lo, limbs);
    }
    hi = ge_shl_part(hi, lo.l[7], n.lead & 31u);
    lo = ge_shl_part(lo, 0u, n.lead & 31u);
    for (uint k = skip; k < 8u; ++k) {
        ge_digit(hi, lo.l[7], n);
        GE_UNROLL for (uint i = 7; i > 0; --i) lo.l[i] = lo.l[i - 1u];
    }
    return u256_shr_bits(hi, n.lead);
}

GE_FN U256 u256_div(U256 a, U256 b) { return u256_is_zero(b) ? b : u256_divmod(a, b).q; }
GE_FN U256 u256_mod(U256 a, U256 b) { return u256_is_zero(b) ? b : u256_divmod(a, b).r; }
// Rounds toward zero. -2^255 / -1 wraps to -2^255.
GE_FN U256 u256_sdiv(U256 a, U256 b) {
    U256 q = u256_div(u256_abs(a), u256_abs(b));
    return u256_negative(a) != u256_negative(b) ? u256_neg(q) : q;
}
// The result has the sign of the dividend.
GE_FN U256 u256_smod(U256 a, U256 b) {
    U256 r = u256_mod(u256_abs(a), u256_abs(b));
    return u256_negative(a) ? u256_neg(r) : r;
}
GE_FN U256 u256_addmod(U256 a, U256 b, U256 n) {
    if (u256_is_zero(n)) return n;
    U256 s;
    U256 t;
    bool carry = u256_add_carry(a, b, s);
    if (u256_lt(a, n) && u256_lt(b, n)) {
        bool below = u256_sub_borrow(s, n, t);
        return u256_select(t, s, below && !carry);
    }
    if (!carry) return u256_mod(s, n);
    U256 one = u256_one();
    return u256_eq(n, one) ? u256_zero() : ge_mod_wide(one, s, n);
}
GE_FN U256 u256_mulmod(U256 a, U256 b, U256 n) {
    if (u256_is_zero(n)) return n;
    U512 p = u256_mul_wide(a, b);
    if (u256_eq(n, u256_max())) {
        // 2^256 is 1 modulo 2^256 - 1. Solidity's full-width multiplication uses this modulus.
        U256 s;
        bool carry = u256_add_carry(p.hi, p.lo, s);
        s = u256_add(s, u256_u32(carry ? 1u : 0u));
        return u256_eq(s, n) ? u256_zero() : s;
    }
    if (u256_is_zero(p.hi)) return u256_mod(p.lo, n);
    if (!u256_lt(p.hi, n)) p.hi = u256_mod(p.hi, n);
    return ge_mod_wide(p.hi, p.lo, n);
}
#endif
