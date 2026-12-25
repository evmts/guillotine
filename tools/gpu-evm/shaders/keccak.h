// Keccak-256 (rate 136 bytes, padding 0x01 .. 0x80). Input arrives as 32-bit words in wire
// order: the first message byte is the least significant byte of the first word.
#ifndef GE_KECCAK_H
#define GE_KECCAK_H
#include "u256.h"

#define GE_KECCAK_RATE_WORDS 34u

constant ulong GE_KECCAK_RC[24] = {
    0x0000000000000001ul, 0x0000000000008082ul, 0x800000000000808aul, 0x8000000080008000ul,
    0x000000000000808bul, 0x0000000080000001ul, 0x8000000080008081ul, 0x8000000000008009ul,
    0x000000000000008aul, 0x0000000000000088ul, 0x0000000080008009ul, 0x000000008000000aul,
    0x000000008000808bul, 0x800000000000008bul, 0x8000000000008089ul, 0x8000000000008003ul,
    0x8000000000008002ul, 0x8000000000000080ul, 0x000000000000800aul, 0x800000008000000aul,
    0x8000000080008081ul, 0x8000000000008080ul, 0x0000000080000001ul, 0x8000000080008008ul,
};

struct KeccakState { ulong a[25]; };

// ------------------------------------------------------------ permutation
// Rotation to the left by a constant n < 64. Each word is one truncated 64-bit shift. The shift
// and `rotate` forms on ulong take twice as many slow instructions.
GE_INLINE ulong ge_rol64(ulong x, uint n) {
    uint2 w = as_type<uint2>(x);
    if (n >= 32u) w = w.yx;
    n &= 31u;
    if (n == 0) return as_type<ulong>(w);
    return as_type<ulong>(uint2(ge_funnel(w.x, w.y, 32u - n), ge_funnel(w.y, w.x, 32u - n)));
}
// Rotation by one from additions, which run beside the shifts.
GE_INLINE ulong ge_rol64_1(ulong x) {
    uint2 w = as_type<uint2>(x);
    return as_type<ulong>((w << 1) + uint2(int(w.y) < 0 ? 1u : 0u, int(w.x) < 0 ? 1u : 0u));
}

struct KeccakTheta { ulong d[5]; };
GE_INLINE KeccakTheta keccak_theta(KeccakState s) {
    ulong c[5];
    GE_UNROLL for (uint x = 0; x < 5u; ++x) {
        c[x] = s.a[x] ^ s.a[x + 5u] ^ s.a[x + 10u] ^ s.a[x + 15u] ^ s.a[x + 20u];
    }
    KeccakTheta t;
    t.d[0] = c[4] ^ ge_rol64_1(c[1]);
    t.d[1] = c[0] ^ ge_rol64_1(c[2]);
    t.d[2] = c[1] ^ ge_rol64_1(c[3]);
    t.d[3] = c[2] ^ ge_rol64_1(c[4]);
    t.d[4] = c[3] ^ ge_rol64_1(c[0]);
    return t;
}
// One row after theta: rotate five lanes, then chi.
GE_INLINE void keccak_row(thread ulong* out, ulong b0, ulong b1, ulong b2, ulong b3, ulong b4) {
    out[0] = b0 ^ (~b1 & b2);
    out[1] = b1 ^ (~b2 & b3);
    out[2] = b2 ^ (~b3 & b4);
    out[3] = b3 ^ (~b4 & b0);
    out[4] = b4 ^ (~b0 & b1);
}
#define GE_LANE(i, n) ge_rol64(s.a[i] ^ t.d[(i) % 5u], n)

// Pi moves lane (x, y) to (y, 2x + 3y); the source of every lane is written out.
GE_INLINE KeccakState keccak_round(KeccakState s, ulong rc) {
    KeccakTheta t = keccak_theta(s);
    KeccakState e;
    keccak_row(e.a, GE_LANE(0, 0), GE_LANE(6, 44), GE_LANE(12, 43), GE_LANE(18, 21), GE_LANE(24, 14));
    e.a[0] ^= rc;
    keccak_row(e.a + 5, GE_LANE(3, 28), GE_LANE(9, 20), GE_LANE(10, 3), GE_LANE(16, 45), GE_LANE(22, 61));
    keccak_row(e.a + 10, GE_LANE(1, 1), GE_LANE(7, 6), GE_LANE(13, 25), GE_LANE(19, 8), GE_LANE(20, 18));
    keccak_row(e.a + 15, GE_LANE(4, 27), GE_LANE(5, 36), GE_LANE(11, 10), GE_LANE(17, 15), GE_LANE(23, 56));
    keccak_row(e.a + 20, GE_LANE(2, 62), GE_LANE(8, 55), GE_LANE(14, 39), GE_LANE(15, 41), GE_LANE(21, 2));
    return e;
}
// Rounds 0 to 22. The first one stays outside the loop, where constant input lanes fold.
GE_INLINE KeccakState keccak_rounds23(KeccakState s) {
    s = keccak_round(s, GE_KECCAK_RC[0]);
    for (uint r = 1; r < 23u; r += 2u) {
        s = keccak_round(s, GE_KECCAK_RC[r]);
        s = keccak_round(s, GE_KECCAK_RC[r + 1u]);
    }
    return s;
}
GE_INLINE KeccakState keccak_f1600(KeccakState s) { return keccak_round(keccak_rounds23(s), GE_KECCAK_RC[23]); }

// The permutation as a real function, one copy per kernel, for callers where code size matters.
static __attribute__((noinline)) void keccak_call(thread KeccakState& s) { s = keccak_f1600(s); }

GE_INLINE KeccakState keccak_zero() {
    KeccakState s;
    GE_UNROLL for (uint i = 0; i < 25u; ++i) s.a[i] = 0;
    return s;
}
// The first 32 bytes of the state as a big-endian number.
GE_INLINE U256 keccak_digest(KeccakState s) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        r.l[7u - 2u * i] = bswap32(uint(s.a[i]));
        r.l[6u - 2u * i] = bswap32(uint(s.a[i] >> 32));
    }
    return r;
}
// keccak_digest(keccak_f1600(s)). The last round computes only the lanes of the digest.
GE_INLINE U256 keccak_squeeze(KeccakState s) {
    s = keccak_rounds23(s);
    KeccakTheta t = keccak_theta(s);
    KeccakState e;
    keccak_row(e.a, GE_LANE(0, 0), GE_LANE(6, 44), GE_LANE(12, 43), GE_LANE(18, 21), GE_LANE(24, 14));
    e.a[0] ^= GE_KECCAK_RC[23];
    return keccak_digest(e);
}
#undef GE_LANE

// ------------------------------------------------------------ sponge
struct Keccak {
    KeccakState state;
    uint at;  // absorbed bytes of the current block, below 136
};
// Word `i` of the state, i < 50.
GE_INLINE void ge_keccak_xor(thread Keccak& k, uint i, uint w) {
    reinterpret_cast<thread uint*>(&k.state)[i] ^= w;
}

GE_FN void keccak_init(thread Keccak& k) {
    k.state = keccak_zero();
    k.at = 0;
}
// Absorbs four bytes. Not allowed after keccak_tail with a byte count other than 0.
GE_FN void keccak_word(thread Keccak& k, uint wire_word) {
    ge_keccak_xor(k, k.at >> 2, wire_word);
    k.at += 4u;
    if (k.at == GE_KECCAK_RATE_WORDS * 4u) {
        keccak_call(k.state);
        k.at = 0;
    }
}
// Absorbs the last 0..3 bytes. The other bytes of the word are ignored.
GE_FN void keccak_tail(thread Keccak& k, uint wire_word, uint bytes) {
    uint n = min(bytes, 3u);
    ge_keccak_xor(k, k.at >> 2, wire_word & ((1u << (8u * n)) - 1u));
    k.at += n;
}
GE_FN U256 keccak_final(thread Keccak& k) {
    ge_keccak_xor(k, k.at >> 2, 1u << (8u * (k.at & 3u)));
    ge_keccak_xor(k, GE_KECCAK_RATE_WORDS - 1u, 0x80000000u);
    keccak_call(k.state);
    return keccak_digest(k.state);
}

// ------------------------------------------------------------ whole messages
GE_INLINE void keccak_put(thread KeccakState& s, uint lane, U256 a) {
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        s.a[lane + i] = ge_join(bswap32(a.l[6u - 2u * i]), bswap32(a.l[7u - 2u * i]));
    }
}
// keccak256(a || b), both as 32 big-endian bytes: the slot of a Solidity mapping entry. This and
// keccak_word32 are large. Call them through one noinline function when a kernel has many uses.
GE_INLINE U256 keccak_words64(U256 a, U256 b) {
    KeccakState s = keccak_zero();
    keccak_put(s, 0, a);
    keccak_put(s, 4, b);
    s.a[8] = 1ul;
    s.a[16] = 1ul << 63;
    return keccak_squeeze(s);
}
// keccak256(a), a as 32 big-endian bytes: the first slot of a dynamic array.
GE_INLINE U256 keccak_word32(U256 a) {
    KeccakState s = keccak_zero();
    keccak_put(s, 0, a);
    s.a[4] = 1ul;
    s.a[16] = 1ul << 63;
    return keccak_squeeze(s);
}
// keccak256 of `len` bytes. In: a functor, uint operator()(uint i) const returns wire-order
// word i; it is only called for words that hold message bytes. Bytes past the end are ignored.
template <typename In>
GE_FN U256 keccak_read(thread const In& in, uint len) {
    KeccakState s = keccak_zero();
    uint at = 0;
    uint blocks = len / 136u + 1u;
    for (uint b = 0; b < blocks; ++b) {
        GE_UNROLL for (uint i = 0; i < 17u; ++i) {
            uint2 w = uint2(0);
            GE_UNROLL for (uint j = 0; j < 2u; ++j) {
                uint p = at + (2u * i + j) * 4u;
                if (p < len) w[j] = in(p >> 2);
                uint left = len - p;
                if (p <= len && left < 4u) {
                    w[j] = (w[j] & ((1u << (8u * left)) - 1u)) | (1u << (8u * left));
                }
            }
            s.a[i] ^= ge_join(w.y, w.x);
        }
        if (b + 1u == blocks) s.a[16] ^= 1ul << 63;
        keccak_call(s);
        at += 136u;
    }
    return keccak_digest(s);
}
#endif
