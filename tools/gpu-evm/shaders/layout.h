// Layout of lane scratch memory. Every lane array goes through these functions, so the
// interleaving can be tuned in one place.
//
// Lanes are grouped in blocks of 32, the SIMD width. Inside a block the chunks of the 32 lanes
// alternate. A chunk is 8 words, one U256, so a 256-bit value is one contiguous 32-byte load for
// its lane and the 32 loads of a SIMD group in lockstep touch neighbouring lines. Measurements:
// perf/stack.metal (a 4-byte interleave is 15% slower in lockstep and 10 times slower when lanes
// use different indexes).
//
// `cap` is the number of words per lane. Allocate lane_cap(cap) words for each lane.
#ifndef GE_LAYOUT_H
#define GE_LAYOUT_H
#include "abi.h"

// Words per chunk, a power of two.
#ifndef GE_LANE_CHUNK
#define GE_LANE_CHUNK 8u
#endif

// Words that an array of `cap` words occupies per lane.
GE_FN uint lane_cap(uint cap) {
    return (cap + GE_LANE_CHUNK - 1u) & ~(GE_LANE_CHUNK - 1u);
}

// Index of word `i` of lane `lane` in an array that holds `cap` words per lane.
GE_FN uint lane_ix(uint lane, uint cap, uint i) {
    uint low = GE_LANE_CHUNK - 1u;
    return (lane & ~31u) * lane_cap(cap) + (i & ~low) * 32u + (lane & 31u) * GE_LANE_CHUNK + (i & low);
}

#ifdef __METAL_VERSION__
// True when words i .. i+7 of a lane are contiguous. Folds at compile time for i = 8 * n.
GE_FN bool lane_whole(uint i) { return GE_LANE_CHUNK >= 8u && (i & 7u) == 0u; }

// The 8 words from word `i`. Any `i` works; a multiple of 8 costs one 32-byte load.
GE_FN U256 lane_load(device const uint* base, uint lane, uint cap, uint i) {
    U256 r;
    if (lane_whole(i)) {
        device const packed_uint4* p = (device const packed_uint4*)(base + lane_ix(lane, cap, i));
        uint4 a = p[0], b = p[1];
        for (uint k = 0; k < 4u; ++k) {
            r.l[k] = a[k];
            r.l[k + 4u] = b[k];
        }
        return r;
    }
    for (uint k = 0; k < 8u; ++k) r.l[k] = base[lane_ix(lane, cap, i + k)];
    return r;
}

GE_FN void lane_store(device uint* base, uint lane, uint cap, uint i, U256 value) {
    if (lane_whole(i)) {
        device packed_uint4* p = (device packed_uint4*)(base + lane_ix(lane, cap, i));
        p[0] = uint4(value.l[0], value.l[1], value.l[2], value.l[3]);
        p[1] = uint4(value.l[4], value.l[5], value.l[6], value.l[7]);
        return;
    }
    for (uint k = 0; k < 8u; ++k) base[lane_ix(lane, cap, i + k)] = value.l[k];
}
#endif
#endif
