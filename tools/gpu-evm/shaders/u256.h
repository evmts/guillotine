// 256-bit EVM arithmetic. A U256 holds little-endian 32-bit limbs and passes by value.
// Limb indices are compile-time constants everywhere, so values stay in registers.
// Binary functions take their operands in EVM stack order, first popped first.
#ifndef GE_U256_H
#define GE_U256_H
#include "abi.h"

#define GE_UNROLL _Pragma("clang loop unroll(full)")
// For functions that must not become real calls: the Metal back end aborts when one returns a large
// structure by value.
#define GE_INLINE static inline __attribute__((always_inline))

// ------------------------------------------------------------ words
GE_FN uint bswap32(uint x) {
    return (rotate(x, 8u) & 0x00ff00ffu) | (rotate(x, 24u) & 0xff00ff00u);
}
GE_FN ulong ge_join(uint hi, uint lo) { return (ulong(hi) << 32) | lo; }
// The low word of (hi, lo) >> n for n < 64: one instruction of 4 cycles on Apple GPUs. The form
// (hi << (32 - n)) | (lo >> n) takes two of them and is not defined for n = 0.
GE_FN uint ge_funnel(uint hi, uint lo, uint n) { return uint(ge_join(hi, lo) >> n); }

// ------------------------------------------------------------ constants and conversions
GE_FN U256 u256_u64(ulong x) {
    U256 r;
    r.l[0] = uint(x);
    r.l[1] = uint(x >> 32);
    GE_UNROLL for (uint i = 2; i < 8u; ++i) r.l[i] = 0;
    return r;
}
GE_FN U256 u256_u32(uint x) { return u256_u64(x); }
GE_FN U256 u256_zero() { return u256_u64(0); }
GE_FN U256 u256_one() { return u256_u64(1); }
GE_FN U256 u256_fill(uint limb) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = limb;
    return r;
}
GE_FN U256 u256_max() { return u256_fill(0xffffffffu); }

// Converts eight wire-order words to a number and back.
GE_FN U256 u256_bswap(U256 a) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = bswap32(a.l[7u - i]);
    return r;
}
GE_FN U256 u256_addr(Addr a) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = i < 5u ? a.w[i] : 0u;
    return r;
}
// Drops the upper 96 bits.
GE_FN Addr addr_u256(U256 a) {
    Addr r;
    GE_UNROLL for (uint i = 0; i < 5u; ++i) r.w[i] = a.l[i];
    return r;
}
GE_FN bool addr_eq(Addr a, Addr b) {
    uint d = 0;
    GE_UNROLL for (uint i = 0; i < 5u; ++i) d |= a.w[i] ^ b.w[i];
    return d == 0;
}

// ------------------------------------------------------------ tests and bit counts
GE_FN bool u256_is_zero(U256 a) {
    uint d = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) d |= a.l[i];
    return d == 0;
}
GE_FN bool u256_eq(U256 a, U256 b) {
    uint d = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) d |= a.l[i] ^ b.l[i];
    return d == 0;
}
// The value, or 0xffffffff when it does not fit in 32 bits.
GE_FN uint u256_sat32(U256 a) {
    uint high = 0;
    GE_UNROLL for (uint i = 1; i < 8u; ++i) high |= a.l[i];
    return high == 0 ? a.l[0] : 0xffffffffu;
}
// Leading zero bits, 256 for zero.
GE_FN uint u256_lead(U256 a) {
    uint w = a.l[0];
    uint above = 224;
    GE_UNROLL for (uint i = 1; i < 8u; ++i) {
        bool set = a.l[i] != 0;
        w = set ? a.l[i] : w;
        above = set ? 32u * (7u - i) : above;
    }
    return above + clz(w);
}
GE_FN uint u256_bits(U256 a) { return 256u - u256_lead(a); }
GE_FN U256 u256_clz(U256 a) { return u256_u32(u256_lead(a)); }

// ------------------------------------------------------------ bitwise
GE_FN U256 u256_and(U256 a, U256 b) {
    GE_UNROLL for (uint i = 0; i < 8u; ++i) a.l[i] &= b.l[i];
    return a;
}
GE_FN U256 u256_or(U256 a, U256 b) {
    GE_UNROLL for (uint i = 0; i < 8u; ++i) a.l[i] |= b.l[i];
    return a;
}
GE_FN U256 u256_xor(U256 a, U256 b) {
    GE_UNROLL for (uint i = 0; i < 8u; ++i) a.l[i] ^= b.l[i];
    return a;
}
GE_FN U256 u256_not(U256 a) {
    GE_UNROLL for (uint i = 0; i < 8u; ++i) a.l[i] = ~a.l[i];
    return a;
}
GE_FN U256 u256_select(U256 no, U256 yes, bool c) {
    GE_UNROLL for (uint i = 0; i < 8u; ++i) no.l[i] = c ? yes.l[i] : no.l[i];
    return no;
}

// ------------------------------------------------------------ addition
// Adds with carry out: true when a + b does not fit in 256 bits. 64-bit sums cost more here.
GE_FN bool u256_add_carry(U256 a, U256 b, thread U256& r) {
    uint c = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint t = a.l[i] + b.l[i];
        uint k = t < a.l[i] ? 1u : 0u;
        r.l[i] = t + c;
        c = r.l[i] < t ? 1u : k;
    }
    return c != 0;
}
// Subtracts with borrow out: true when a is below b.
GE_FN bool u256_sub_borrow(U256 a, U256 b, thread U256& r) {
    uint c = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint t = a.l[i] - b.l[i];
        uint k = a.l[i] < b.l[i] ? 1u : 0u;
        r.l[i] = t - c;
        c = t < c ? 1u : k;
    }
    return c != 0;
}
GE_FN U256 u256_add(U256 a, U256 b) {
    U256 r;
    u256_add_carry(a, b, r);
    return r;
}
GE_FN U256 u256_sub(U256 a, U256 b) {
    U256 r;
    u256_sub_borrow(a, b, r);
    return r;
}
GE_FN U256 u256_neg(U256 a) { return u256_sub(u256_zero(), a); }
GE_FN bool u256_negative(U256 a) { return int(a.l[7]) < 0; }
// Magnitude of a two's complement value; -2^255 gives 2^255.
GE_FN U256 u256_abs(U256 a) { return u256_negative(a) ? u256_neg(a) : a; }

// The highest limb that differs decides.
GE_FN bool u256_lt(U256 a, U256 b) {
    uint c = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint k = a.l[i] < b.l[i] ? 1u : 0u;
        c = a.l[i] == b.l[i] ? c : k;
    }
    return c != 0;
}
GE_FN bool u256_gt(U256 a, U256 b) { return u256_lt(b, a); }
GE_FN bool u256_slt(U256 a, U256 b) {
    a.l[7] ^= 0x80000000u;
    b.l[7] ^= 0x80000000u;
    return u256_lt(a, b);
}
GE_FN bool u256_sgt(U256 a, U256 b) { return u256_slt(b, a); }

// ------------------------------------------------------------ shifts
// Moves x up by n < 8 limbs.
GE_FN U256 ge_limbs_up(U256 x, uint n) {
    GE_UNROLL for (uint i = 8; i-- > 0;) x.l[i] = (n & 4u) != 0 ? (i >= 4u ? x.l[i - 4u] : 0u) : x.l[i];
    GE_UNROLL for (uint i = 8; i-- > 0;) x.l[i] = (n & 2u) != 0 ? (i >= 2u ? x.l[i - 2u] : 0u) : x.l[i];
    GE_UNROLL for (uint i = 8; i-- > 0;) x.l[i] = (n & 1u) != 0 ? (i >= 1u ? x.l[i - 1u] : 0u) : x.l[i];
    return x;
}
// Moves x down by n < 8 limbs.
GE_FN U256 ge_limbs_down(U256 x, uint n) {
    GE_UNROLL for (uint i = 0; i < 8u; ++i) x.l[i] = (n & 4u) != 0 ? (i < 4u ? x.l[i + 4u] : 0u) : x.l[i];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) x.l[i] = (n & 2u) != 0 ? (i < 6u ? x.l[i + 2u] : 0u) : x.l[i];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) x.l[i] = (n & 1u) != 0 ? (i < 7u ? x.l[i + 1u] : 0u) : x.l[i];
    return x;
}
// x << n for n < 256.
GE_FN U256 u256_shl_bits(U256 x, uint n) {
    x = ge_limbs_up(x, n >> 5);
    uint s = n & 31u;
    GE_UNROLL for (uint i = 8; i-- > 1;) x.l[i] = ge_funnel(x.l[i], x.l[i - 1u], 32u - s);
    x.l[0] <<= s;
    return x;
}
// x >> n for n < 256.
GE_FN U256 u256_shr_bits(U256 x, uint n) {
    x = ge_limbs_down(x, n >> 5);
    uint s = n & 31u;
    GE_UNROLL for (uint i = 0; i < 7u; ++i) x.l[i] = ge_funnel(x.l[i + 1u], x.l[i], s);
    x.l[7] >>= s;
    return x;
}
GE_FN U256 u256_shl(U256 shift, U256 x) {
    uint n = u256_sat32(shift);
    return u256_select(u256_zero(), u256_shl_bits(x, n & 255u), n < 256u);
}
GE_FN U256 u256_shr(U256 shift, U256 x) {
    uint n = u256_sat32(shift);
    return u256_select(u256_zero(), u256_shr_bits(x, n & 255u), n < 256u);
}
GE_FN U256 u256_sar(U256 shift, U256 x) {
    U256 sign = u256_fill(uint(int(x.l[7]) >> 31));
    return u256_xor(u256_shr(shift, u256_xor(x, sign)), sign);
}

// Byte `index` counted from the most significant end, 0 beyond 31.
GE_FN U256 u256_byte(U256 index, U256 x) {
    uint k = u256_sat32(index);
    uint low = 31u - (k & 31u);
    uint w = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) w = i == (low >> 2) ? x.l[i] : w;
    return u256_u32(k < 32u ? (w >> ((low & 3u) * 8u)) & 0xffu : 0u);
}
// Extends the sign of byte `index`, counted from the least significant end.
GE_FN U256 u256_signextend(U256 index, U256 x) {
    uint k = u256_sat32(index);
    if (k >= 31u) return x;
    uint at = k >> 2;
    uint pad = 24u - (k & 3u) * 8u;
    uint w = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) w = i == at ? x.l[i] : w;
    w = uint(int(w << pad) >> pad);
    uint fill = uint(int(w) >> 31);
    GE_UNROLL for (uint i = 0; i < 8u; ++i) x.l[i] = i < at ? x.l[i] : (i == at ? w : fill);
    return x;
}

// ------------------------------------------------------------ multiplication
struct U512 { U256 lo; U256 hi; };

// Adds a * w * 2^(32 * i) to r, limbs up to `last` < 16. The loops below have constant bounds on
// purpose: a bound that depends on an outer index is not unrolled, the limbs then move to memory
// and the product takes five times as long.
#define GE_MUL_ROW(r, a, w, i, n, last)                                        \
    {                                                                          \
        uint h = 0;                                                            \
        GE_UNROLL for (uint j = 0; j < (n); ++j) {                             \
            if ((i) + j < (last)) {                                            \
                uint s = r[(i) + j] + h;                                       \
                ulong c = ulong(a.l[j]) * (w) + ge_join(s < h ? 1u : 0u, s);   \
                r[(i) + j] = uint(c);                                          \
                h = uint(c >> 32);                                             \
            }                                                                  \
        }                                                                      \
        if ((i) + (n) <= (last)) r[(i) + (n)] = h;                             \
        else r[last] += a.l[(last) - (i)] * (w) + h;                           \
    }

GE_FN U256 u256_mul(U256 a, U256 b) {
    uint r[8];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r[i] = 0;
    uint big = a.l[4] | a.l[5] | a.l[6] | a.l[7] | b.l[4] | b.l[5] | b.l[6] | b.l[7];
    if (big == 0) {
        // Both operands below 2^128, the usual case for token amounts.
        GE_MUL_ROW(r, a, b.l[0], 0u, 4u, 7u)
        GE_MUL_ROW(r, a, b.l[1], 1u, 4u, 7u)
        if ((b.l[2] | b.l[3]) != 0) {
            GE_MUL_ROW(r, a, b.l[2], 2u, 4u, 7u)
            GE_MUL_ROW(r, a, b.l[3], 3u, 4u, 7u)
        }
    } else {
        GE_UNROLL for (uint i = 0; i < 4u; ++i) GE_MUL_ROW(r, a, b.l[i], i, 8u, 7u)
        if ((b.l[4] | b.l[5] | b.l[6] | b.l[7]) != 0) {
            GE_UNROLL for (uint i = 4; i < 8u; ++i) GE_MUL_ROW(r, a, b.l[i], i, 8u, 7u)
        }
    }
    U256 out;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) out.l[i] = r[i];
    return out;
}
GE_FN U512 u256_mul_wide(U256 a, U256 b) {
    uint r[16];
    GE_UNROLL for (uint i = 0; i < 16u; ++i) r[i] = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) GE_MUL_ROW(r, a, b.l[i], i, 8u, 15u)
    U512 p;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        p.lo.l[i] = r[i];
        p.hi.l[i] = r[i + 8u];
    }
    return p;
}

// ------------------------------------------------------------ division
// Schoolbook division with 32-bit quotient digits. The divisor is shifted left until its top bit
// is set. Digits come from the 3-by-2 method of Moeller and Granlund, "Improved division by
// invariant integers", algorithms 5 and 6.

// floor((2^64 - 1) / d) - 2^32 for d >= 2^31. The built-in 64-bit division takes 1,100 cycles,
// this about 50. The float estimate lies 2,000 to 6,200 below the result and one correction
// step leaves an error of at most 1. tests/arith.zig checks every divisor.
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

struct GeDivisor {
    U256 d;     // divisor << lead, bit 255 set
    uint inv;   // reciprocal of the top 64 bits of d
    uint lead;  // leading zero bits of the divisor
};
GE_FN GeDivisor ge_divisor(U256 n, uint lead) {
    GeDivisor r;
    r.d = u256_shl_bits(n, lead & 255u);
    r.inv = ge_reciprocal(ge_join(r.d.l[7], r.d.l[6]));
    r.lead = lead;
    return r;
}
// One digit. u = (rem, next) as nine limbs with rem below n.d. Returns floor(u / n.d) and leaves
// the new remainder in rem. The step on the top limbs gives a digit that is at most one too large.
GE_FN uint ge_digit(thread U256& rem, uint next, thread const GeDivisor& n) {
    ulong d = ge_join(n.d.l[7], n.d.l[6]);
    ulong u = ge_join(rem.l[7], rem.l[6]);
    GeStep s = ge_step(u, rem.l[5], d, n.inv);
    bool over = false;
    if (u == d) {
        // The digit is 2^32 - 1 or one less. The partial remainder d + rem.l[5] can pass 2^64.
        s.q = 0xffffffffu;
        s.r = d + rem.l[5];
        over = s.r < d;
    }
    GE_UNROLL for (uint i = 5; i > 0; --i) rem.l[i] = rem.l[i - 1u];
    rem.l[0] = next;
    // Lower six limbs: rem - q * d, computed as rem + q * ~d + q - q * 2^192.
    ulong c = ge_join(s.q, 0);
    if (n.lead < 128u) {
        GE_UNROLL for (uint i = 0; i < 4u; ++i) {
            c = ulong(s.q) * (~n.d.l[i]) + rem.l[i] + (c >> 32);
            rem.l[i] = uint(c);
        }
    }
    GE_UNROLL for (uint i = 4; i < 6u; ++i) {
        c = ulong(s.q) * (~n.d.l[i]) + rem.l[i] + (c >> 32);
        rem.l[i] = uint(c);
    }
    uint borrow = s.q - uint(c >> 32);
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

// Division by d >> shift with d >= 2^63, for a dividend (rem, next) as in u256_divmod.
GE_FN U256Div ge_div_small(U256 rem, uint next, uint digits, ulong d, uint shift) {
    uint inv = ge_reciprocal(d);
    ulong r = ge_join(rem.l[7], rem.l[6]);
    // Dividend limbs that follow. Each step takes one at the top and adds a digit at the end.
    U256 q;
    GE_UNROLL for (uint i = 0; i < 6u; ++i) q.l[i + 2u] = rem.l[i];
    q.l[1] = next;
    q.l[0] = 0;
    for (uint k = 0; k < digits && k < 8u; ++k) {
        GeStep s = ge_step(r, q.l[7], d, inv);
        r = s.r;
        GE_UNROLL for (uint i = 7; i > 0; --i) q.l[i] = q.l[i - 1u];
        q.l[0] = s.q;
    }
    U256Div out;
    out.q = q;
    out.r = u256_u64(r >> shift);
    return out;
}
// a / b and a % b for b != 0. At most eight digits.
GE_FN U256Div u256_divmod(U256 a, U256 b) {
    U256Div out;
    out.q = u256_zero();
    out.r = a;
    uint la = u256_lead(a);
    uint lb = u256_lead(b);
    if (la > lb) return out;
    GeDivisor n;
    n.lead = lb;
    bool small = lb >= 192u;
    ulong top = 0;
    uint rest = 0;
    if (small) {
        top = ge_join(b.l[1], b.l[0]) << (lb & 63u);
    } else {
        n.d = u256_shl_bits(b, lb);
        top = ge_join(n.d.l[7], n.d.l[6]);
        GE_UNROLL for (uint i = 0; i < 6u; ++i) rest |= n.d.l[i];
    }
    if (top == 1ul << 63 && rest == 0) {
        out.q = u256_shr_bits(a, 255u - (lb & 255u));
        out.r = u256_and(a, u256_sub(b, u256_one()));
        return out;
    }
    // The quotient has at most e + 1 bits. The first digit takes the lowest (e % 32) + 1 bits
    // that do not fill a whole digit, so the remainder starts below the divisor.
    // (rem, next) = a << (la + e % 32) as nine limbs.
    uint e = lb - la;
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
    if (small) return ge_div_small(rem, next, digits, top, lb & 63u);
    n.inv = ge_reciprocal(top);
    // Digits enter at the end of (rem, next), where the dividend leaves limbs free.
    for (uint k = 0; k < digits && k < 6u; ++k) next = ge_digit(rem, next, n);
    out.q.l[0] = next;
    GE_UNROLL for (uint i = 1; i < 6u; ++i) out.q.l[i] = i < digits ? rem.l[i - 1u] : 0u;
    out.r = u256_shr_bits(rem, lb);
    return out;
}
// (hi, lo) % n for hi < n: always eight digits.
GE_FN U256 ge_mod_wide(U256 hi, U256 lo, U256 b) {
    uint s = u256_lead(b);
    GeDivisor n = ge_divisor(b, s);
    if (s >= 32u) {
        uint limbs = s >> 5;
        hi = u256_or(ge_limbs_up(hi, limbs), ge_limbs_down(lo, 8u - limbs));
        lo = ge_limbs_up(lo, limbs);
    }
    uint t = 32u - (s & 31u);
    GE_UNROLL for (uint i = 7; i > 0; --i) hi.l[i] = ge_funnel(hi.l[i], hi.l[i - 1u], t);
    hi.l[0] = ge_funnel(hi.l[0], lo.l[7], t);
    GE_UNROLL for (uint i = 7; i > 0; --i) lo.l[i] = ge_funnel(lo.l[i], lo.l[i - 1u], t);
    lo.l[0] = ge_funnel(lo.l[0], 0u, t);
    for (uint k = 0; k < 8u; ++k) {
        ge_digit(hi, lo.l[7], n);
        GE_UNROLL for (uint i = 7; i > 0; --i) lo.l[i] = lo.l[i - 1u];
    }
    return u256_shr_bits(hi, s & 255u);
}

GE_FN U256 u256_div(U256 a, U256 b) {
    if (u256_is_zero(b)) return b;
    return u256_divmod(a, b).q;
}
GE_FN U256 u256_mod(U256 a, U256 b) {
    if (u256_is_zero(b)) return b;
    return u256_divmod(a, b).r;
}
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
    if (u256_eq(n, one)) return u256_zero();
    return ge_mod_wide(one, s, n);
}
GE_FN U256 u256_mulmod(U256 a, U256 b, U256 n) {
    if (u256_is_zero(n)) return n;
    U512 p = u256_mul_wide(a, b);
    if (u256_eq(n, u256_max())) {
        // 2^256 is 1 modulo 2^256 - 1. Solidity's full-width multiplication uses this modulus.
        U256 s;
        U256 one = u256_zero();
        one.l[0] = u256_add_carry(p.hi, p.lo, s) ? 1u : 0u;
        s = u256_add(s, one);
        return u256_eq(s, n) ? u256_zero() : s;
    }
    if (u256_is_zero(p.hi)) return u256_mod(p.lo, n);
    if (!u256_lt(p.hi, n)) p.hi = u256_mod(p.hi, n);
    return ge_mod_wide(p.hi, p.lo, n);
}

// ------------------------------------------------------------ exponentiation
// Left-to-right binary exponentiation, at most 256 steps.
GE_FN U256 u256_exp(U256 base, U256 exponent) {
    uint n = u256_bits(exponent);
    U256 r = u256_one();
    // An even base raised to 256 or more is a multiple of 2^256.
    if (n > 8u && (base.l[0] & 1u) == 0) return u256_zero();
    U256 w = u256_shl_bits(exponent, (256u - n) & 255u);
    for (uint i = 0; i < n && i < 256u; ++i) {
        r = u256_mul(r, r);
        if (int(w.l[7]) < 0) r = u256_mul(r, base);
        w.l[7] <<= 1;
        if ((i & 31u) == 31u) {
            GE_UNROLL for (uint j = 7; j > 0; --j) w.l[j] = w.l[j - 1u];
        }
    }
    return r;
}
#endif
