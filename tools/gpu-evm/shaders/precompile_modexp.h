// MODEXP (0x05) for an odd or even modulus of up to 1024 bytes, a base and an exponent of any length.
//
// The modulus is shifted left until its top bit is set: M has n words and is at least 2^(32 n - 1).
// A product a b is built from the top, r = r 2^30 + a d modulo M for the 30-bit digits d of b, and
// all values stay below 2 M instead of M. X = r 2^30 + a d is below 2^32 M, so its quotient by M
// fits in a word. modexp_step estimates it from the top 65 bits of r, a and M and rounds every part
// down. The errors add up to less than 2^-28, so the estimate is the quotient or one less, and the
// new r is below M (1 + 2^-28). No division, no correction step and no odd modulus is needed.
#ifndef GE_PRECOMPILE_MODEXP_H
#define GE_PRECOMPILE_MODEXP_H
#include "precompile_barrett.h"
#include "precompile_gas.h"

#define GE_MODEXP_WORDS 256u  // words of the longest modulus
#define GE_MODEXP_ROOM 65u    // one more word, in vectors of 4

// Numbers live in private memory. Loading four words at a time is what makes the loops fast.
GE_FN thread uint* modexp_words(thread uint4* x) { return reinterpret_cast<thread uint*>(x); }
GE_FN thread const uint* modexp_words(thread const uint4* x) { return reinterpret_cast<thread const uint*>(x); }

// M in the words [0, n) of w, zeros up to the next multiple of 4 above n.
struct ModexpMod { uint4 w[GE_MODEXP_ROOM]; uint n; uint shift; ulong inverse; };

// Word i, counted from the least significant one, of the big-endian number of `bytes` bytes that
// starts at input byte `start`.
template <typename In>
GE_FN uint modexp_word(thread const In& in, uint len, uint start, uint bytes, uint i) {
    if (i * 4u >= bytes) return 0u;
    uint left = bytes - i * 4u;
    if (left >= 4u) return bswap32(pre_word_at(in, len, start + left - 4u));
    return bswap32(pre_word_at(in, len, start)) >> (32u - 8u * left);
}
// floor(2^127 / (top + 1)) for top >= 2^63.
GE_FN ulong modexp_inverse(ulong top) {
    ulong d = top + 1ul, rest = 1ul << 63, v = 0ul;
    if (d == 0ul) return rest;
    for (uint i = 0; i < 64u; ++i) {
        bool carry = (rest >> 63) != 0ul;
        rest <<= 1;
        v <<= 1;
        if (carry || rest >= d) {
            rest -= d;
            v |= 1ul;
        }
    }
    return v;
}
// Reads the modulus. n is 0 when it is zero.
template <typename In>
GE_FN void modexp_modulus(thread const In& in, uint len, uint start, uint bytes, thread ModexpMod& m) {
    uint words = min((bytes + 3u) >> 2, GE_MODEXP_WORDS);
    thread uint* w = modexp_words(m.w);
    m.n = 0u;
    m.shift = 0u;
    m.inverse = 0ul;
    for (uint i = 0; i < words; ++i) {
        w[i] = modexp_word(in, len, start, bytes, i);
        if (w[i] != 0u) m.n = i + 1u;
    }
    if (m.n == 0u) return;
    m.shift = clz(w[m.n - 1u]);
    for (uint i = m.n; i < ((m.n + 4u) & ~3u); ++i) w[i] = 0u;
    for (uint i = m.n - 1u; m.shift != 0u && i < m.n; --i) {
        w[i] = (w[i] << m.shift) | (i > 0u ? w[i - 1u] >> (32u - m.shift) : 0u);
    }
    m.inverse = modexp_inverse(as_type<ulong>(uint2(m.n > 1u ? w[m.n - 2u] : 0u, w[m.n - 1u])));
}

// r = r 2^30 + a d modulo M for r, a < 2 M and d < 2^30. With r = 0, d may be up to 2^31.
GE_FN void modexp_step(thread uint4* r, thread const uint4* a, uint d, thread const ModexpMod& m) {
    uint n = m.n;
    thread const uint* rw = modexp_words(r);
    thread const uint* aw = modexp_words(a);
    uint r0 = n > 1u ? rw[n - 2u] : 0u, a0 = n > 1u ? aw[n - 2u] : 0u;
    // X / 2^(32 (n - 1)), at most 2 too low, and the quotient.
    ulong x = (ulong(rw[n]) << 62) + (as_type<ulong>(uint2(r0, rw[n - 1u])) >> 2);
    x += as_type<ulong>(uint2(0u, aw[n] != 0u ? d : 0u)) + ulong(aw[n - 1u]) * d + mulhi(a0, d);
    uint q = uint(mulhi(x, m.inverse) >> 31);
    uint last = 0u, c = 0u, e = 0u, borrow = 0u;
    for (uint j = 0; j <= n >> 2; ++j) {
        uint4 rj = r[j], aj = a[j], mj = m.w[j];
        GE_UNROLL for (uint i = 0; i < 4u; ++i) {
            uint s = ge_mac(aj[i], d, (rj[i] << 30) | (last >> 2), c);
            last = rj[i];
            uint t = ge_mac(mj[i], q, 0u, e);
            rj[i] = ge_sbb(s, t, borrow);
        }
        r[j] = rj;
    }
}
// r - M when r is at least M, for r < 2 M.
GE_FN void modexp_canon(thread uint4* x, thread const ModexpMod& m) {
    thread uint* r = modexp_words(x);
    thread const uint* w = modexp_words(m.w);
    uint borrow = 0u;
    for (uint i = 0; i <= m.n; ++i) (void)ge_sbb(r[i], w[i], borrow);
    uint keep = borrow - 1u;
    borrow = 0u;
    for (uint i = 0; i <= m.n; ++i) r[i] = ge_sbb(r[i], w[i] & keep, borrow);
}

// The base: in `w` without its zero words when it has at most 1024 bytes, else in the input.
struct ModexpBase { uint w[GE_MODEXP_WORDS]; uint words; uint bytes; uint digits; };

template <typename In>
GE_FN void modexp_base(thread const In& in, uint len, uint bytes, thread ModexpBase& b) {
    b.bytes = bytes;
    b.words = (bytes + 3u) >> 2;
    b.digits = (b.words * 32u + 29u) / 30u;
    if (b.words > GE_MODEXP_WORDS) return;
    uint n = 0u;
    for (uint i = 0; i < b.words; ++i) {
        b.w[i] = modexp_word(in, len, 96u, bytes, i);
        if (b.w[i] != 0u) n = i + 1u;
    }
    b.words = n;
    b.digits = n == 0u ? 0u : (n * 32u - clz(b.w[n - 1u]) + 29u) / 30u;
}
// r = a b modulo M, all below 2 M; b = a when `square` is set, else the base.
template <typename In>
GE_CALL void modexp_mul(thread uint4* r, thread const uint4* a, bool square, thread const ModexpBase& b,
                        thread const ModexpMod& m, thread const In& in, uint len) {
    for (uint i = 0; i <= m.n >> 2; ++i) r[i] = 0u;
    bool far = !square && b.words > GE_MODEXP_WORDS;
    uint words = square ? m.n + 1u : b.words;
    for (uint k = square ? (m.n * 32u + 30u) / 30u : b.digits; k > 0u; --k) {
        uint bit = (k - 1u) * 30u, w = bit >> 5, s = bit & 31u;
        uint low, high = 0u;
        if (far) {
            low = modexp_word(in, len, 96u, b.bytes, w);
            high = modexp_word(in, len, 96u, b.bytes, w + 1u);
        } else {
            thread const uint* from = square ? modexp_words(a) : b.w;
            low = from[w];
            if (w + 1u < words) high = from[w + 1u];
        }
        uint d = s == 0u ? low : (low >> s) | (high << (32u - s));
        modexp_step(r, a, d & 0x3fffffffu, m);
    }
}

// Position of the first set bit of the exponent, counted from its top. 8 `bytes` when there is none.
template <typename In>
GE_FN uint modexp_first_bit(thread const In& in, uint len, uint start, uint bytes) {
    for (uint i = 0; i < bytes && start + i < len; i += 4u) {
        uint w = bswap32(pre_word_at(in, len, start + i));
        if (bytes - i < 4u) w &= ~(0xffffffffu >> (8u * (bytes - i)));
        if (w != 0u) return 8u * i + clz(w);
    }
    return 8u * bytes;
}
// Writes x / 2^shift as a big-endian number of `bytes` bytes, x < 2^(32 n).
GE_FN void modexp_put(thread uint* out, uint bytes, thread const uint4* from, uint n, uint shift) {
    // Keep the vector index and component explicit. Flattening the short
    // uint4[2] result through a uint pointer repeats the low word on Metal.
    for (uint i = 0; i * 4u < bytes; ++i) {
        uint left = bytes - i * 4u;
        uint w = left > 4u ? (left - 4u) >> 2 : 0u, s = shift + (left > 4u ? (left & 3u) * 8u : 0u);
        w += s >> 5;
        s &= 31u;
        uint v = w < n ? from[w >> 2][w & 3u] >> s : 0u;
        if (s != 0u && w + 1u < n) {
            uint next = w + 1u;
            v |= from[next >> 2][next & 3u] << (32u - s);
        }
        if (left < 4u) v <<= 32u - 8u * left;
        out[i] = bswap32(v);
    }
}

// Work units of one product with `digits` digits and an n-word modulus.
GE_FN uint modexp_units(uint digits, uint n) { return (digits * (n + 5u)) / 3u + 4u; }

// The power for a modulus of up to 32 bytes, with a window of 4 bits. All state lives in `out`: the
// power so far, mu and the table of the powers 0 to 15 of the base. s.at counts the exponent digits
// done. Returns true when `out` holds the result.
#define GE_POW8_UNITS 24u  // one product
template <typename In>
GE_CALL bool modexp_small(thread const In& in, uint len, ModexpLens lens, thread uint* out, thread PreSlice& s) {
    uint start = 96u + lens.base, digits = lens.exponent * 2u, at = s.at;
    thread U256* state = reinterpret_cast<thread U256*>(out);
    thread U256* table = state + 2;
    U256 m, mu, x;
    for (uint i = 0; i < 8u; ++i) m.l[i] = modexp_word(in, len, start + lens.exponent, lens.modulus, i);
    if (u256_is_zero(m)) {
        for (uint i = 0; i < 8u; ++i) out[i] = 0u;
        return true;
    }
    uint shift = u256_lead(m);
    m = u256_shl_bits(m, shift);
    if (at == 0u) {
        mu = barrett_inverse(m);
        // The base modulo M, 256 bits at a time.
        U256 b = u256_zero();
        for (uint k = (lens.base + 31u) >> 5; k > 0u; --k) {
            GeWide w;
            for (uint i = 0; i < 8u; ++i) {
                w.l[i] = modexp_word(in, len, 96u, lens.base, (k - 1u) * 8u + i);
                w.l[8u + i] = b.l[i];
            }
            b = barrett_reduce(w, m, mu);
        }
        state[1] = mu;
        table[0] = u256_one();
        table[1] = b;
        for (uint i = 2; i < 16u; ++i) table[i] = barrett_mul(table[i - 1u], b, m, mu);
        x = u256_one();
        at = modexp_first_bit(in, len, start, lens.exponent) >> 2;
        pre_spend(s, 20u * GE_POW8_UNITS);
    } else {
        x = state[0];
        mu = state[1];
    }
    bool first = s.at == 0u;
    for (uint turn = 0; at < digits; ++turn, ++at) {
        if (turn != 0u && s.budget == 0u) {
            state[0] = x;
            s.at = at;
            return false;
        }
        if (turn != 0u || !first) {
            for (uint i = 0; i < 4u; ++i) x = barrett_sqr(x, m, mu);
        }
        uint word = bswap32(pre_word_at(in, len, start + (at >> 3) * 4u));
        uint digit = (word >> (28u - (at & 7u) * 4u)) & 15u;
        if (digit != 0u) x = barrett_mul(x, table[digit], m, mu);
        pre_spend(s, 5u * GE_POW8_UNITS);
    }
    // x modulo the unshifted modulus is (x 2^shift modulo M) / 2^shift.
    x = u256_shr_bits(barrett_mul(x, u256_shl_bits(u256_one(), shift), m, mu), shift);
    uint4 r[2] = {uint4(x.l[0], x.l[1], x.l[2], x.l[3]), uint4(x.l[4], x.l[5], x.l[6], x.l[7])};
    modexp_put(out, lens.modulus, r, 8u, 0u);
    return true;
}

// One slice of a call with a modulus of up to 1024 bytes and an exponent below 2^28 bytes. Returns
// true when `out` holds the result. Between slices `out` holds the power so far, below M, and s.at
// the number of exponent bits done, which is not zero after the first slice.
template <typename In>
GE_CALL bool modexp_large(thread const In& in, uint len, ModexpLens lens, thread uint* out, thread PreSlice& s) {
    ModexpMod m;
    ModexpBase b;
    uint4 x[2][GE_MODEXP_ROOM];
    uint start = 96u + lens.base, end = lens.exponent * 8u, side = 0u, word = 0u;
    modexp_modulus(in, len, start + lens.exponent, lens.modulus, m);
    if (m.n == 0u) {
        for (uint i = 0; i * 4u < lens.modulus; ++i) out[i] = 0u;
        return true;
    }
    modexp_base(in, len, lens.base, b);
    uint square = modexp_units((m.n * 32u + 30u) / 30u, m.n);
    uint bit = s.at;
    bool first = bit == 0u;
    for (uint i = 0; i <= m.n >> 2; ++i) x[0][i] = 0u;
    if (first) bit = modexp_first_bit(in, len, start, lens.exponent);
    if (first) x[0][0].x = 1u;
    for (uint i = 0; i < m.n && !first; ++i) modexp_words(x[0])[i] = out[i];
    for (uint turn = 0; bit < end; ++turn, ++bit) {
        if (turn != 0u && s.budget == 0u) {
            modexp_canon(x[side], m);
            for (uint i = 0; i < m.n; ++i) out[i] = modexp_words(x[side])[i];
            s.at = bit;
            return false;
        }
        if (turn == 0u || (bit & 31u) == 0u) word = bswap32(pre_word_at(in, len, start + (bit >> 5) * 4u));
        if (!first) {
            modexp_mul(x[side ^ 1u], x[side], true, b, m, in, len);
            side ^= 1u;
            pre_spend(s, square);
        }
        first = false;
        if (((word >> (31u - (bit & 31u))) & 1u) == 0u) continue;
        modexp_mul(x[side ^ 1u], x[side], false, b, m, in, len);
        side ^= 1u;
        pre_spend(s, modexp_units(b.digits, m.n));
    }
    // x modulo the unshifted modulus is (x 2^shift modulo M) / 2^shift.
    thread uint4* r = x[side ^ 1u];
    for (uint i = 0; i <= m.n >> 2; ++i) r[i] = 0u;
    modexp_step(r, x[side], 1u << m.shift, m);
    modexp_canon(r, m);
    modexp_put(out, lens.modulus, r, m.n, m.shift);
    return true;
}
template <typename In>
GE_FN bool modexp_run(thread const In& in, uint len, ModexpLens lens, thread uint* out, thread PreSlice& s) {
    if (lens.modulus <= 32u) return modexp_small(in, len, lens, out, s);
    return modexp_large(in, len, lens, out, s);
}
#endif
