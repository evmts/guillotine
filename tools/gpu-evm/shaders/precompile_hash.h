// SHA-256 (0x02), RIPEMD-160 (0x03) and the BLAKE2b compression function (0x09).
#ifndef GE_PRECOMPILE_HASH_H
#define GE_PRECOMPILE_HASH_H
#include "precompile_input.h"

GE_FN uint ge_ror(uint x, uint n) { return rotate(x, 32u - n); }

// ------------------------------------------------------------ SHA-256
constant uint GE_SHA256_K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};
constant uint GE_SHA256_IV[8] = {
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
};

// Compresses the block w (16 big-endian words, overwritten) into h.
// Variable k of round i lives in s[(k - i) mod 8], so no value moves.
GE_FN void sha256_block(thread uint* h, thread uint* w) {
    uint s[8];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) s[i] = h[i];
    for (uint r = 0; r < 64u; r += 16u) {
        GE_UNROLL for (uint i = 0; i < 16u; ++i) {
            if (r != 0u) {
                uint x = w[(i + 1u) & 15u];
                uint y = w[(i + 14u) & 15u];
                w[i] += (ge_ror(x, 7u) ^ ge_ror(x, 18u) ^ (x >> 3)) + w[(i + 9u) & 15u] +
                        (ge_ror(y, 17u) ^ ge_ror(y, 19u) ^ (y >> 10));
            }
            uint a = s[(8u - i) & 7u], b = s[(9u - i) & 7u], c = s[(10u - i) & 7u];
            uint e = s[(12u - i) & 7u], f = s[(13u - i) & 7u], g = s[(14u - i) & 7u];
            uint t = s[(15u - i) & 7u] + (ge_ror(e, 6u) ^ ge_ror(e, 11u) ^ ge_ror(e, 25u)) +
                     (g ^ (e & (f ^ g))) + GE_SHA256_K[r + i] + w[i];
            s[(11u - i) & 7u] += t;
            s[(15u - i) & 7u] = t + (ge_ror(a, 2u) ^ ge_ror(a, 13u) ^ ge_ror(a, 22u)) +
                                ((a & b) | (c & (a | b)));
        }
    }
    GE_UNROLL for (uint i = 0; i < 8u; ++i) h[i] += s[i];
}

// Blocks of a padded message of SHA-256 or RIPEMD-160.
GE_FN uint pre_hash_blocks(uint len) { return (len >> 6) + ((len & 63u) < 56u ? 1u : 2u); }

// Digest as eight big-endian words, the most significant word first.
template <typename In>
GE_FN void sha256_run(thread const In& in, uint len, thread uint* h) {
    GE_UNROLL for (uint i = 0; i < 8u; ++i) h[i] = GE_SHA256_IV[i];
    uint blocks = pre_hash_blocks(len);
    for (uint b = 0; b < blocks; ++b) {
        uint w[16];
        GE_UNROLL for (uint i = 0; i < 16u; ++i) w[i] = bswap32(pre_pad_word(in, len, b * 16u + i));
        if (b + 1u == blocks) {
            w[14] = len >> 29;
            w[15] = len << 3;
        }
        sha256_block(h, w);
    }
}

// ------------------------------------------------------------ RIPEMD-160
// Step j of both lines: message word (4 bits) and rotation (4 bits) of the left line, then of the right line.
#define R(a, b, c, d) ushort(a | (b << 4) | (c << 8) | (d << 12))
constant ushort GE_RMD_STEP[80] = {
    R(0, 11, 5, 8),   R(1, 14, 14, 9),  R(2, 15, 7, 9),   R(3, 12, 0, 11),  R(4, 5, 9, 13),   R(5, 8, 2, 15),
    R(6, 7, 11, 15),  R(7, 9, 4, 5),    R(8, 11, 13, 7),  R(9, 13, 6, 7),   R(10, 14, 15, 8), R(11, 15, 8, 11),
    R(12, 6, 1, 14),  R(13, 7, 10, 14), R(14, 9, 3, 12),  R(15, 8, 12, 6),  R(7, 7, 6, 9),    R(4, 6, 11, 13),
    R(13, 8, 3, 15),  R(1, 13, 7, 7),   R(10, 11, 0, 12), R(6, 9, 13, 8),   R(15, 7, 5, 9),   R(3, 15, 10, 11),
    R(12, 7, 14, 7),  R(0, 12, 15, 7),  R(9, 15, 8, 12),  R(5, 9, 12, 7),   R(2, 11, 4, 6),   R(14, 7, 9, 15),
    R(11, 13, 1, 13), R(8, 12, 2, 11),  R(3, 11, 15, 9),  R(10, 13, 5, 7),  R(14, 6, 1, 15),  R(4, 7, 3, 11),
    R(9, 14, 7, 8),   R(15, 9, 14, 6),  R(8, 13, 6, 6),   R(1, 15, 9, 14),  R(2, 14, 11, 12), R(7, 8, 8, 13),
    R(0, 13, 12, 5),  R(6, 6, 2, 14),   R(13, 5, 10, 13), R(11, 12, 0, 13), R(5, 7, 4, 7),    R(12, 5, 13, 5),
    R(1, 11, 8, 15),  R(9, 12, 6, 5),   R(11, 14, 4, 8),  R(10, 15, 1, 11), R(0, 14, 3, 14),  R(8, 15, 11, 14),
    R(12, 9, 15, 6),  R(4, 8, 0, 14),   R(13, 9, 5, 6),   R(3, 14, 12, 9),  R(7, 5, 2, 12),   R(15, 6, 13, 9),
    R(14, 8, 9, 12),  R(5, 6, 7, 5),    R(6, 5, 10, 15),  R(2, 12, 14, 8),  R(4, 9, 12, 8),   R(0, 15, 15, 5),
    R(5, 5, 10, 12),  R(9, 11, 4, 9),   R(7, 6, 1, 12),   R(12, 8, 5, 5),   R(2, 13, 8, 14),  R(10, 12, 7, 6),
    R(14, 5, 6, 8),   R(1, 12, 2, 13),  R(3, 13, 13, 6),  R(8, 14, 14, 5),  R(11, 11, 0, 15), R(6, 8, 3, 13),
    R(15, 5, 9, 11),  R(13, 6, 11, 11),
};
#undef R
constant uint GE_RMD_KL[5] = {0x00000000, 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xa953fd4e};
constant uint GE_RMD_KR[5] = {0x50a28be6, 0x5c4dd124, 0x6d703ef3, 0x7a6d76e9, 0x00000000};

GE_FN uint rmd_f(uint round, uint x, uint y, uint z) {
    switch (round) {
        case 0u: return x ^ y ^ z;
        case 1u: return (x & y) | (~x & z);
        case 2u: return (x | ~y) ^ z;
        case 3u: return (x & z) | (y & ~z);
        default: return x ^ (y | ~z);
    }
}
struct RmdLine { uint a, b, c, d, e; };
GE_FN RmdLine rmd_step(RmdLine s, uint f, uint word, uint k, uint turn) {
    uint t = rotate(s.a + f + word + k, turn) + s.e;
    return RmdLine{s.e, t, s.b, rotate(s.c, 10u), s.d};
}
// Compresses the block w (16 little-endian words) into h.
GE_FN void rmd_block(thread uint* h, thread const uint* w) {
    RmdLine x = {h[0], h[1], h[2], h[3], h[4]};
    RmdLine y = x;
    for (uint j = 0; j < 80u; ++j) {
        uint n = j >> 4;
        uint p = GE_RMD_STEP[j];
        x = rmd_step(x, rmd_f(n, x.b, x.c, x.d), w[p & 15u], GE_RMD_KL[n], (p >> 4) & 15u);
        y = rmd_step(y, rmd_f(4u - n, y.b, y.c, y.d), w[(p >> 8) & 15u], GE_RMD_KR[n], p >> 12);
    }
    uint t = h[1] + x.c + y.d;
    h[1] = h[2] + x.d + y.e;
    h[2] = h[3] + x.e + y.a;
    h[3] = h[4] + x.a + y.b;
    h[4] = h[0] + x.b + y.c;
    h[0] = t;
}
// Digest as five little-endian words, which is wire order.
template <typename In>
GE_FN void rmd_run(thread const In& in, uint len, thread uint* h) {
    h[0] = 0x67452301u;
    h[1] = 0xefcdab89u;
    h[2] = 0x98badcfeu;
    h[3] = 0x10325476u;
    h[4] = 0xc3d2e1f0u;
    uint blocks = pre_hash_blocks(len);
    for (uint b = 0; b < blocks; ++b) {
        uint w[16];
        GE_UNROLL for (uint i = 0; i < 16u; ++i) w[i] = pre_pad_word(in, len, b * 16u + i);
        if (b + 1u == blocks) {
            w[14] = len << 3;
            w[15] = len >> 29;
        }
        rmd_block(h, w);
    }
}

// ------------------------------------------------------------ BLAKE2b compression
constant uchar GE_BLAKE2_SIGMA[160] = {
    0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15,
    14, 10, 4,  8,  9,  15, 13, 6,  1,  12, 0,  2,  11, 7,  5,  3,
    11, 8,  12, 0,  5,  2,  15, 13, 10, 14, 3,  6,  7,  1,  9,  4,
    7,  9,  3,  1,  13, 12, 11, 14, 2,  6,  5,  10, 4,  0,  15, 8,
    9,  0,  5,  7,  2,  4,  10, 15, 14, 1,  11, 12, 6,  8,  3,  13,
    2,  12, 6,  10, 0,  11, 8,  3,  4,  13, 7,  5,  15, 14, 1,  9,
    12, 5,  1,  15, 14, 13, 4,  10, 0,  7,  6,  3,  9,  2,  8,  11,
    13, 11, 7,  14, 12, 1,  3,  9,  5,  0,  15, 4,  8,  6,  2,  10,
    6,  15, 14, 9,  11, 3,  0,  8,  12, 2,  13, 7,  1,  4,  10, 5,
    10, 2,  8,  4,  7,  6,  1,  5,  15, 11, 9,  14, 3,  12, 13, 0,
};
constant ulong GE_BLAKE2_IV[8] = {
    0x6a09e667f3bcc908ul, 0xbb67ae8584caa73bul, 0x3c6ef372fe94f82bul, 0xa54ff53a5f1d36f1ul,
    0x510e527fade682d1ul, 0x9b05688c2b3e6c1ful, 0x1f83d9abfb41bd6bul, 0x5be0cd19137e2179ul,
};
// The 4x4 working matrix, one vector per row.
struct Blake2 { ulong4 a, b, c, d; };

GE_FN ulong4 ge_ror64(ulong4 x, uint n) { return (x >> n) | (x << (64u - n)); }
// Four G functions side by side.
GE_FN Blake2 blake2_g(Blake2 s, ulong4 x, ulong4 y) {
    s.a += s.b + x;
    s.d = ge_ror64(s.d ^ s.a, 32u);
    s.c += s.d;
    s.b = ge_ror64(s.b ^ s.c, 24u);
    s.a += s.b + y;
    s.d = ge_ror64(s.d ^ s.a, 16u);
    s.c += s.d;
    s.b = ge_ror64(s.b ^ s.c, 63u);
    return s;
}
GE_FN ulong4 blake2_pick(thread const ulong* m, constant const uchar* p) {
    return ulong4(m[p[0] & 15u], m[p[2] & 15u], m[p[4] & 15u], m[p[6] & 15u]);
}
GE_FN Blake2 blake2_round(Blake2 s, thread const ulong* m, uint round) {
    constant const uchar* p = GE_BLAKE2_SIGMA + (round % 10u) * 16u;
    s = blake2_g(s, blake2_pick(m, p), blake2_pick(m, p + 1));
    s.b = s.b.yzwx;
    s.c = s.c.zwxy;
    s.d = s.d.wxyz;
    s = blake2_g(s, blake2_pick(m, p + 8), blake2_pick(m, p + 9));
    s.b = s.b.wxyz;
    s.c = s.c.zwxy;
    s.d = s.d.yzwx;
    return s;
}
GE_FN ulong4 blake2_load(thread const uint* p) {
    return ulong4(ge_join(p[1], p[0]), ge_join(p[3], p[2]), ge_join(p[5], p[4]), ge_join(p[7], p[6]));
}
GE_FN void blake2_store(thread uint* p, ulong4 v) {
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        p[2u * i] = uint(v[i]);
        p[2u * i + 1u] = uint(v[i] >> 32);
    }
}
GE_FN Blake2 blake2_start(ulong4 h0, ulong4 h1, ulong4 t) {
    constant const ulong* iv = GE_BLAKE2_IV;
    return Blake2{h0, h1, ulong4(iv[0], iv[1], iv[2], iv[3]), ulong4(iv[4], iv[5], iv[6], iv[7]) ^ t};
}
// The 213-byte input of EIP-152: rounds, h, m, t, final flag (0 or 1, checked by the caller).
// Runs up to `count` rounds from round s.at. The working matrix waits in `out` between slices.
// True when the call is complete and `out` holds the 64 output bytes.
template <typename In>
GE_FN bool blake2f_run(thread const In& in, thread uint* out, thread PreSlice& s, uint count) {
    uint rounds = bswap32(in(0u));
    uint h[16];
    GE_UNROLL for (uint i = 0; i < 16u; ++i) h[i] = in(1u + i);
    ulong m[16];
    for (uint i = 0; i < 16u; ++i) m[i] = ge_join(in(18u + 2u * i), in(17u + 2u * i));
    ulong4 h0 = blake2_load(h), h1 = blake2_load(h + 8);
    ulong last = (in(53u) & 0xffu) != 0u ? ~0ul : 0ul;
    ulong4 t = ulong4(ge_join(in(50u), in(49u)), ge_join(in(52u), in(51u)), last, 0ul);
    Blake2 v = blake2_start(h0, h1, t);
    if (s.at != 0u) {
        v = Blake2{blake2_load(out), blake2_load(out + 8), blake2_load(out + 16), blake2_load(out + 24)};
    }
    uint end = s.at + min(count, rounds - s.at);
    for (uint r = s.at; r < end; ++r) v = blake2_round(v, m, r);
    s.at = end;
    if (end != rounds) {
        blake2_store(out, v.a);
        blake2_store(out + 8, v.b);
        blake2_store(out + 16, v.c);
        blake2_store(out + 24, v.d);
        return false;
    }
    blake2_store(out, h0 ^ v.a ^ v.c);
    blake2_store(out + 8, h1 ^ v.b ^ v.d);
    return true;
}
#endif
