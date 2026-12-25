// Checks shaders/layout.h on the device. The host side is perf/layout_test.zig.
//   p[0] words per lane, p[1] distance between the blocks that are tested
#include "layout.h"

struct LayoutTable {
    device uint* memory;    // lane array under test
    device uint* index;     // lane_ix(lane, cap, i) for every lane and word
    device uint* failures;  // per lane: number of wrong words
};

static uint pattern(uint lane, uint i) { return ge_fmix(lane * 65599u + i + 1u); }

// Writes every word through lane_ix and reports the indexes.
kernel void layout_write(constant LayoutTable& g [[buffer(0)]], constant uint* p [[buffer(1)]],
                         uint lane [[thread_position_in_grid]]) {
    for (uint i = 0; i < p[0]; ++i) {
        uint at = lane_ix(lane, p[0], i);
        g.index[lane * p[0] + i] = at;
        g.memory[at] = pattern(lane, i);
    }
}

// Reads 256-bit values at every offset, aligned or not, then moves them one word up through
// lane_store and checks the result word by word.
kernel void layout_check(constant LayoutTable& g [[buffer(0)]], constant uint* p [[buffer(1)]],
                         uint lane [[thread_position_in_grid]]) {
    uint bad = 0, cap = p[0];
    for (uint i = 0; i + 8u <= cap; ++i) {
        U256 v = lane_load(g.memory, lane, cap, i);
        for (uint k = 0; k < 8u; ++k) bad += v.l[k] != pattern(lane, i + k);
    }
    for (uint n = 0; n + 16u <= cap; n += 16u) {
        U256 low = lane_load(g.memory, lane, cap, n);
        lane_store(g.memory, lane, cap, n + 8u, low);          // aligned
        lane_store(g.memory, lane, cap, n + 3u, low);          // unaligned
        for (uint k = 0; k < 16u; ++k) {
            uint want = k < 3u ? k : (k < 11u ? k - 3u : k - 8u);
            bad += g.memory[lane_ix(lane, cap, n + k)] != pattern(lane, n + want);
        }
    }
    g.failures[lane] = bad;
}
