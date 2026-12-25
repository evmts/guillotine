// Lane memory and byte ranges.
//
// The EVM memory of all frames of a lane is one array of 32-byte chunks. A chunk holds its bytes as
// a number, first byte most significant, in the limb order of the stack. MLOAD and MSTORE at
// multiples of 32 move a chunk without conversion.
// Addresses are byte addresses inside the lane: VmFrame.mbase + EVM offset. The return data of the
// last call lies at the top end of the array.
#ifndef GE_INTERP_MEM_H
#define GE_INTERP_MEM_H
#include "u256.h"
// The backend cannot compile a real function that returns a KeccakState (25 x 64 bits) by value.
#pragma push_macro("GE_FN")
#undef GE_FN
#define GE_FN static inline __attribute__((always_inline))
#include "keccak.h"
#pragma pop_macro("GE_FN")
#include "lane.h"

// Rare or large functions: one copy in the kernel, called.
#define GE_SLOW static __attribute__((noinline))

// ------------------------------------------------------------ bytes of a 256-bit number
// The 32 bytes that start `skip` bytes (0..31) into the 64 bytes hi || lo.
GE_FN U256 u256_window(U256 hi, U256 lo, uint skip) {
    uint w[16];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        w[i] = lo.l[i];
        w[i + 8u] = hi.l[i];
    }
    uint low = 7u - (skip >> 2);
    GE_UNROLL for (uint i = 0; i < 12u; ++i) w[i] = (low & 4u) != 0 ? w[i + 4u] : w[i];
    GE_UNROLL for (uint i = 0; i < 10u; ++i) w[i] = (low & 2u) != 0 ? w[i + 2u] : w[i];
    GE_UNROLL for (uint i = 0; i < 9u; ++i) w[i] = (low & 1u) != 0 ? w[i + 1u] : w[i];
    uint s = (skip & 3u) * 8u;
    uint t = 31u - s;
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[i] = (w[i + 1u] << s) | ((w[i] >> 1) >> t);
    return r;
}
// Ones in the first n bytes (0..32), zeros behind them.
GE_FN U256 u256_head(uint n) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint first = 28u - 4u * i;
        uint have = n <= first ? 0u : min(n - first, 4u);
        r.l[i] = have == 0u ? 0u : 0xffffffffu << (32u - 8u * have);
    }
    return r;
}
// Eight wire-order words from a contiguous arena as a number. `at` is a byte offset. Reads up to 36
// bytes from (at & ~3).
GE_FN U256 arena_read(device const uint* words, uint at) {
    device const uint* w = words + (at >> 2);
    device const packed_uint4* p = (device const packed_uint4*)w;
    uint4 a = p[0];
    uint4 b = p[1];
    uint x[9] = {a.x, a.y, a.z, a.w, b.x, b.y, b.z, b.w, 0u};
    uint s = (at & 3u) * 8u;
    if (s != 0u) {
        x[8] = w[8];
        GE_UNROLL for (uint i = 0; i < 8u; ++i) x[i] = (x[i] >> s) | (x[i + 1u] << (32u - s));
    }
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) r.l[7u - i] = bswap32(x[i]);
    return r;
}

// ------------------------------------------------------------ lane arrays
// One array of the lane: base pointer, lane index, words per lane.
struct Space { device uint* base; uint lane; uint cap; };

GE_FN U256 space_load(Space s, uint i) { return lane_load(s.base, s.lane, s.cap, i); }
GE_FN void space_store(Space s, uint i, U256 value) { lane_store(s.base, s.lane, s.cap, i, value); }

// Usable bytes of lane memory. One spare chunk lets an unaligned read touch the chunk behind them.
GE_FN uint mem_limit(constant Params& p) { return p.mem_cap & ~31u; }
GE_FN uint lane_mem_words(constant Params& p) { return mem_limit(p) / 4u + 8u; }
GE_FN Space mem_space(thread const Lane& L) { return Space{L.g->lane_mem, L.lane, lane_mem_words(*L.p)}; }

GE_FN uint mem_round(uint bytes) { return (bytes + 31u) & ~31u; }
GE_FN U256 mem_chunk(Space m, uint chunk) { return space_load(m, chunk * 8u); }
GE_FN void mem_put(Space m, uint chunk, U256 value) { space_store(m, chunk * 8u, value); }

// 32 bytes at any address.
GE_FN U256 mem_read(Space m, uint at) {
    U256 hi = mem_chunk(m, at >> 5);
    uint skip = at & 31u;
    if (skip == 0u) return hi;
    return u256_window(hi, mem_chunk(m, (at >> 5) + 1u), skip);
}
GE_FN void mem_write(Space m, uint at, U256 value) {
    uint skip = at & 31u;
    uint chunk = at >> 5;
    if (skip == 0u) {
        mem_put(m, chunk, value);
        return;
    }
    U256 head = u256_head(skip);
    U256 a = mem_chunk(m, chunk);
    U256 b = mem_chunk(m, chunk + 1u);
    U256 hi = u256_shr_bits(value, skip * 8u);
    U256 lo = u256_shl_bits(value, 256u - skip * 8u);
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        a.l[i] = (a.l[i] & head.l[i]) | hi.l[i];
        b.l[i] = (b.l[i] & ~head.l[i]) | lo.l[i];
    }
    mem_put(m, chunk, a);
    mem_put(m, chunk + 1u, b);
}
// Writes the first n bytes (1..32) of `value` at `at`. The range must lie in one chunk.
GE_FN void mem_piece(Space m, uint at, uint n, U256 value) {
    uint chunk = at >> 5;
    if (n != 32u) {
        uint skip = at & 31u;
        U256 set = u256_xor(u256_head(skip + n), u256_head(skip));
        U256 old = mem_chunk(m, chunk);
        value = u256_shr_bits(value, skip * 8u);
        GE_UNROLL for (uint i = 0; i < 8u; ++i) value.l[i] = (old.l[i] & ~set.l[i]) | (value.l[i] & set.l[i]);
    }
    mem_put(m, chunk, value);
}
GE_FN void mem_byte(Space m, uint at, uint value) {
    uint i = lane_ix(m.lane, m.cap, (at >> 2) ^ 7u);
    uint s = 24u - (at & 3u) * 8u;
    m.base[i] = (m.base[i] & ~(0xffu << s)) | ((value & 0xffu) << s);
}
// Four bytes at any address, in wire order.
GE_FN uint mem_wire(Space m, uint at) {
    uint i = at >> 2;
    uint s = (at & 3u) * 8u;
    uint a = m.base[lane_ix(m.lane, m.cap, i ^ 7u)];
    if (s != 0u) a = (a << s) | (m.base[lane_ix(m.lane, m.cap, (i + 1u) ^ 7u)] >> (32u - s));
    return bswap32(a);
}
// The same with zeros for the bytes from address `end` on.
GE_FN uint mem_wire_to(Space m, uint at, uint end) {
    if (at >= end) return 0u;
    uint w = mem_wire(m, at);
    uint have = end - at;
    return have >= 4u ? w : w & ((1u << (8u * have)) - 1u);
}
GE_SLOW void mem_zero(Space m, uint from, uint to) {
    U256 zero = u256_zero();
    for (uint c = from >> 5; c < (to >> 5); ++c) mem_put(m, c, zero);
}

// ------------------------------------------------------------ byte ranges to read from
// Calldata, code, return data or memory. Bytes past the end read as zero. A contiguous arena
// (cap = 0) has at least 36 zero bytes behind the range.
struct Bytes { device uint* base; uint lane; uint cap; uint at; uint len; };

GE_FN Bytes bytes_arena(device const uint* words, uint at, uint len) {
    return Bytes{(device uint*)words, 0u, 0u, at, len};
}
GE_FN Bytes bytes_lane(Space m, uint at, uint len) { return Bytes{m.base, m.lane, m.cap, at, len}; }

// 32 bytes at offset `off`.
GE_FN U256 bytes_read(Bytes b, uint off) {
    if (off >= b.len) return u256_zero();
    if (b.cap == 0u) return arena_read(b.base, b.at + off);
    U256 v = mem_read(Space{b.base, b.lane, b.cap}, b.at + off);
    uint have = b.len - off;
    return have >= 32u ? v : u256_and(v, u256_head(have));
}
// Wire-order word i.
GE_FN uint bytes_wire(Bytes b, uint i) {
    uint off = i * 4u;
    if (b.cap != 0u) return mem_wire_to(Space{b.base, b.lane, b.cap}, b.at + off, b.at + b.len);
    if (off >= b.len) return 0u;
    uint at = b.at + off;
    uint s = (at & 3u) * 8u;
    uint w = b.base[at >> 2] >> s;
    return s == 0u ? w : w | (b.base[(at >> 2) + 1u] << (32u - s));
}
// Copies `len` bytes from offset `off` of `src` to `dst`. The ranges may overlap when the source
// lies in lane memory above the destination.
GE_SLOW void mem_copy(Space m, uint dst, Bytes src, uint off, uint len) {
    off = min(off, src.len);
    for (uint done = 0; done < len;) {
        uint at = dst + done;
        uint n = min(32u - (at & 31u), len - done);
        mem_piece(m, at, n, bytes_read(src, off + done));
        done += n;
    }
}
// MCOPY: any overlap.
GE_SLOW void mem_move(Space m, uint dst, uint src, uint len) {
    if (dst <= src || dst >= src + len) {
        mem_copy(m, dst, bytes_lane(m, src, len), 0u, len);
        return;
    }
    for (uint left = len; left > 0u;) {
        uint n = min(((dst + left - 1u) & 31u) + 1u, left);
        left -= n;
        mem_piece(m, dst + left, n, mem_read(m, src + left));
    }
}

// ------------------------------------------------------------ keccak
GE_SLOW void keccak_shared(thread KeccakState& s) { s = keccak_f1600(s); }

GE_FN void keccak_xor(thread KeccakState& s, uint lane, U256 v) {
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        s.a[lane + i] ^= ge_join(bswap32(v.l[6u - 2u * i]), bswap32(v.l[7u - 2u * i]));
    }
}
// keccak256 of the bytes [at, at + len) of lane memory.
GE_SLOW U256 mem_keccak(Space m, uint at, uint len) {
    KeccakState s = keccak_zero();
    uint blocks = len / 136u + 1u;
    for (uint b = 0; b < blocks; ++b) {
        for (uint i = 0; i < 5u; ++i) {
            uint off = b * 136u + i * 32u;
            if (off > len) break;
            uint have = len - off;
            U256 v = have == 0u ? u256_zero() : mem_read(m, at + off);
            if (have < 32u) {
                v = u256_and(v, u256_head(have));
                // The padding byte 0x01 follows the message.
                uint limb = 7u - (have >> 2);
                uint bit = 1u << (24u - 8u * (have & 3u));
                GE_UNROLL for (uint k = 0; k < 8u; ++k) v.l[k] |= k == limb ? bit : 0u;
            }
            if (i < 4u) keccak_xor(s, i * 4u, v);
            else s.a[16] ^= ge_join(bswap32(v.l[6]), bswap32(v.l[7]));
        }
        if (b + 1u == blocks) s.a[16] ^= 1ul << 63;
        keccak_shared(s);
    }
    return keccak_digest(s);
}
#endif
