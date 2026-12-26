// Rate of keccak256 over 64 bytes (a mapping slot) for several ways to write the permutation.
//
//   HASH 0 shaders/keccak.h  1 pairs of 32-bit words, rotations written as funnel shifts
//        2 bit-interleaved 32-bit words  3 shaders/keccak.h with the round loop unrolled
//   PEEL 1 keeps the first and the last round out of the loop: many inputs of the first one are
//        constants and most results of the last one are not used
//   p0 hashes per thread, each one depends on the one before
#include "keccak.h"
#ifndef HASH
#define HASH 0
#endif
#ifndef PEEL
#define PEEL 0
#endif

// ------------------------------------------------------------ 32-bit pairs
struct Pairs { uint2 a[25]; };
static uint2 rol(uint2 x, uint n) {
    if (n == 0u) return x;
    if (n == 32u) return x.yx;
    if (n > 32u) { x = x.yx; n -= 32u; }
    return uint2((x.x << n) | (x.y >> (32u - n)), (x.y << n) | (x.x >> (32u - n)));
}
constant uchar ROT[25] = {0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14};

template <typename R>
static Pairs round_pairs(Pairs s, uint2 rc, thread const R& r) {
    uint2 c[5], b[25];
    GE_UNROLL for (uint x = 0; x < 5u; ++x) c[x] = s.a[x] ^ s.a[x + 5u] ^ s.a[x + 10u] ^ s.a[x + 15u] ^ s.a[x + 20u];
    GE_UNROLL for (uint x = 0; x < 5u; ++x) {
        uint2 d = c[(x + 4u) % 5u] ^ r(c[(x + 1u) % 5u], 1u);
        GE_UNROLL for (uint y = 0; y < 5u; ++y) {
            uint from = x + 5u * y, to = y + 5u * ((2u * x + 3u * y) % 5u);
            b[to] = r(s.a[from] ^ d, ROT[from]);
        }
    }
    GE_UNROLL for (uint y = 0; y < 25u; y += 5u)
        GE_UNROLL for (uint x = 0; x < 5u; ++x) s.a[y + x] = b[y + x] ^ (~b[y + (x + 1u) % 5u] & b[y + (x + 2u) % 5u]);
    s.a[0] ^= rc;
    return s;
}
struct Funnel { uint2 operator()(uint2 x, uint n) const { return rol(x, n); } };
// Even bits in x, odd bits in y: a rotation is two 32-bit rotations.
struct Split {
    uint2 operator()(uint2 v, uint n) const {
        if (n == 0u) return v;
        if ((n & 1u) == 0u) return rotate(v, uint2(n / 2u));
        return uint2(rotate(v.y, (n / 2u + 1u) & 31u), n == 1u ? v.x : rotate(v.x, n / 2u));
    }
};
static uint even_bits(uint x) {
    x &= 0x55555555u;
    x = (x | (x >> 1)) & 0x33333333u;
    x = (x | (x >> 2)) & 0x0f0f0f0fu;
    x = (x | (x >> 4)) & 0x00ff00ffu;
    return (x | (x >> 8)) & 0x0000ffffu;
}
static uint2 split(uint2 v) {
    return uint2(even_bits(v.x) | (even_bits(v.y) << 16), even_bits(v.x >> 1) | (even_bits(v.y >> 1) << 16));
}
static uint wide_bits(uint x) {
    x = (x | (x << 8)) & 0x00ff00ffu;
    x = (x | (x << 4)) & 0x0f0f0f0fu;
    x = (x | (x << 2)) & 0x33333333u;
    return (x | (x << 1)) & 0x55555555u;
}
static uint2 join(uint2 v) {
    return uint2(wide_bits(v.x & 0xffffu) | (wide_bits(v.y & 0xffffu) << 1), wide_bits(v.x >> 16) | (wide_bits(v.y >> 16) << 1));
}

static uint2 constant_of(uint n) {
    uint2 rc = as_type<uint2>(GE_KECCAK_RC[n]);
#if HASH == 2
    rc = split(rc);
#endif
    return rc;
}

static U256 hash_pairs(U256 a, U256 b) {
    Pairs s;
    GE_UNROLL for (uint i = 0; i < 25u; ++i) s.a[i] = 0u;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        s.a[i] = uint2(bswap32(a.l[7u - 2u * i]), bswap32(a.l[6u - 2u * i]));
        s.a[4u + i] = uint2(bswap32(b.l[7u - 2u * i]), bswap32(b.l[6u - 2u * i]));
    }
    s.a[8] = uint2(1u, 0u);
    s.a[16] = uint2(0u, 0x80000000u);
#if HASH == 2
    Split r;
    GE_UNROLL for (uint i = 0; i < 25u; ++i) s.a[i] = split(s.a[i]);
#else
    Funnel r;
#endif
#if PEEL
    s = round_pairs(s, constant_of(0), r);
    for (uint n = 1; n < 23u; ++n) s = round_pairs(s, constant_of(n), r);
    s = round_pairs(s, constant_of(23), r);
#else
    for (uint n = 0; n < 24u; ++n) s = round_pairs(s, constant_of(n), r);
#endif
    U256 out;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
#if HASH == 2
        s.a[i] = join(s.a[i]);
#endif
        out.l[7u - 2u * i] = bswap32(s.a[i].x);
        out.l[6u - 2u * i] = bswap32(s.a[i].y);
    }
    return out;
}

static U256 hash_unrolled(U256 a, U256 b) {
    KeccakState s = keccak_zero();
    keccak_put(s, 0, a);
    keccak_put(s, 4, b);
    s.a[8] = 1ul;
    s.a[16] = 1ul << 63;
#if PEEL
    s = keccak_round(s, GE_KECCAK_RC[0]);
    for (uint r = 1; r < 23u; ++r) s = keccak_round(s, GE_KECCAK_RC[r]);
    s = keccak_round(s, GE_KECCAK_RC[23]);
#else
    GE_UNROLL for (uint r = 0; r < 24u; ++r) s = keccak_round(s, GE_KECCAK_RC[r]);
#endif
    return keccak_digest(s);
}

struct Table { device uint* out; };
kernel void hash(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]], uint t [[thread_position_in_grid]]) {
    U256 a = u256_u32(t), b = u256_u32(t & 7u);
    for (uint i = 0; i < p[0]; ++i) {
#if HASH == 0
        a = keccak_words64(a, b);
#elif HASH == 3
        a = hash_unrolled(a, b);
#else
        a = hash_pairs(a, b);
#endif
    }
    g.out[t] = a.l[0] ^ a.l[7];
}
