// How many threads run at the same time, and how many scratch lanes are worth having.
//
// inflight: every SIMD group announces itself, works, and leaves. Word 0 of the checksum buffer
//   gets the highest number of threads that were present together.
//   PRIV words of thread-private memory per thread, all touched; p0 steps
// lanes: p.lanes threads work off p1 groups. A SIMD group fetches 32 groups at a time, as `exec`
//   does. Each group runs p0 steps; a step loads and stores one 256-bit value of the lane's own
//   scratch, which has p2 values (a power of two), and does p3 rounds of ALU work.
#include "abi.h"
#include "layout.h"
#ifndef PRIV
#define PRIV 0
#endif
struct Table { device atomic_uint* out; device atomic_uint* counters; device uint* scratch; };

kernel void inflight(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]],
                     uint t [[thread_position_in_grid]]) {
    uint n = simd_sum(1u), live = 0;
    if (simd_is_first()) {
        live = atomic_fetch_add_explicit(&g.counters[0], n, memory_order_relaxed) + n;
        atomic_fetch_max_explicit(&g.counters[1], live, memory_order_relaxed);
    }
    uint x = simd_broadcast_first(live) + t;
#if PRIV > 0
    uint a[PRIV];
    for (uint i = 0; i < PRIV; ++i) a[i] = x + i;
#endif
    for (uint i = 0; i < p[0]; ++i) {
#if PRIV > 0
        uint k = (x >> 8) % PRIV;
        x = x * 33u + a[k];
        a[k] = x;
#else
        x = x * 33u + (x >> 11);
#endif
    }
    if (simd_is_first()) atomic_fetch_sub_explicit(&g.counters[0], x == 0x12345u ? n + 1u : n, memory_order_relaxed);
    atomic_store_explicit(&g.out[0], atomic_load_explicit(&g.counters[1], memory_order_relaxed), memory_order_relaxed);
}

static U256 u256_seed(uint id) {
    U256 v;
    for (uint k = 0; k < 8u; ++k) v.l[k] = ge_fmix(id * 8u + k);
    return v;
}

static uint work(constant Table& g, constant uint* p, uint lane, uint id) {
    U256 top = u256_seed(id);
    uint cap = p[2] * 8u;
    for (uint i = 0; i < p[0]; ++i) {
        uint at = ((top.l[0] >> 7) % 4u + i) & (p[2] - 1u);
        U256 v = lane_load(g.scratch, lane, cap, at * 8u);
        lane_store(g.scratch, lane, cap, ((i * 7u) & (p[2] - 1u)) * 8u, top);
        for (uint r = 0; r < p[3]; ++r) {
            ulong c = id;
            for (uint k = 0; k < 8u; ++k) { c += (ulong)top.l[k] + (v.l[k] ^ r); top.l[k] = (uint)c; c >>= 32; }
        }
    }
    return top.l[0] ^ top.l[7];
}

kernel void lanes(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]],
                  uint lane [[thread_position_in_grid]], uint local [[thread_index_in_simdgroup]]) {
    uint h = 0;
    for (uint n = 0; n < p[1]; ++n) {
        uint at = 0;
        if (simd_is_first()) at = atomic_fetch_add_explicit(&g.counters[0], 32u, memory_order_relaxed);
        at = simd_broadcast_first(at) + local;
        if (at >= p[1]) break;
        h ^= work(g, p, lane, at);
    }
    atomic_fetch_xor_explicit(&g.out[lane & 1023u], h, memory_order_relaxed);
}
