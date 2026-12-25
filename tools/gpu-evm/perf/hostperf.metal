// Kernels of perf/hostperf.m: command overhead, atomics and sequential reads.
#include <metal_stdlib>
using namespace metal;

// Each dispatch depends on the previous one, so a missing barrier shows up in the result.
kernel void chain(device uint* x [[buffer(0)]], uint t [[thread_position_in_grid]]) {
    if (t == 0u) x[0] = x[0] * 3u + 1u;
    else x[t] += 1u;
}

// p[0] additions per thread; p[1] counters (power of two) spaced by 32 words.
kernel void add_plain(device atomic_uint* c [[buffer(0)]], constant uint* p [[buffer(1)]],
                      uint t [[thread_position_in_grid]]) {
    for (uint i = 0; i < p[0]; ++i)
        atomic_fetch_add_explicit(&c[((t + i) & (p[1] - 1u)) * 32u], 1u, memory_order_relaxed);
}

// The same with one atomic per SIMD group. The sum of the start offsets keeps the results alive.
kernel void add_simd(device atomic_uint* c [[buffer(0)]], constant uint* p [[buffer(1)]],
                     device uint* out [[buffer(2)]], uint t [[thread_position_in_grid]]) {
    uint h = 0;
    for (uint i = 0; i < p[0]; ++i) {
        uint before = simd_prefix_exclusive_sum(1u), n = simd_sum(1u), at = 0;
        if (simd_is_first()) at = atomic_fetch_add_explicit(&c[0], n, memory_order_relaxed);
        h += simd_broadcast_first(at) + before;
    }
    if (h == 0x12345u) out[t & 63u] = h;
}

// Plain fetch_add whose result is used, the cost of taking one index per thread.
kernel void add_used(device atomic_uint* c [[buffer(0)]], constant uint* p [[buffer(1)]],
                     device uint* out [[buffer(2)]], uint t [[thread_position_in_grid]]) {
    uint h = 0;
    for (uint i = 0; i < p[0]; ++i) h += atomic_fetch_add_explicit(&c[0], 1u, memory_order_relaxed);
    if (h == 0x12345u) out[t & 63u] = h;
}

// Reserves a different number of words per thread, like an arena allocation.
kernel void add_amount(device atomic_uint* c [[buffer(0)]], constant uint* p [[buffer(1)]],
                       device uint* out [[buffer(2)]], uint t [[thread_position_in_grid]]) {
    uint h = t * 2654435761u;
    for (uint i = 0; i < p[0]; ++i) h ^= atomic_fetch_add_explicit(&c[0], (h >> 28) + 1u, memory_order_relaxed);
    if (h == 0x12345u) out[t & 63u] = h;
}

// The same with one atomic per SIMD group.
kernel void add_amount_simd(device atomic_uint* c [[buffer(0)]], constant uint* p [[buffer(1)]],
                            device uint* out [[buffer(2)]], uint t [[thread_position_in_grid]]) {
    uint h = t * 2654435761u;
    for (uint i = 0; i < p[0]; ++i) {
        uint n = (h >> 28) + 1u, before = simd_prefix_exclusive_sum(n), all = simd_sum(n), at = 0;
        if (simd_is_first()) at = atomic_fetch_add_explicit(&c[0], all, memory_order_relaxed);
        h ^= simd_broadcast_first(at) + before;
    }
    if (h == 0x12345u) out[t & 63u] = h;
}

// Each thread reads p[0] vectors of 16 bytes that follow each other.
kernel void read(device const uint4* m [[buffer(0)]], constant uint* p [[buffer(1)]],
                 device uint* out [[buffer(2)]], uint t [[thread_position_in_grid]]) {
    uint4 h = 0;
    for (uint i = 0; i < p[0]; ++i) h ^= m[t * p[0] + i];
    if ((h.x ^ h.y ^ h.z ^ h.w) == 0x12345u) out[t & 63u] = h.x;
}

kernel void write(device uint4* m [[buffer(0)]], constant uint* p [[buffer(1)]],
                  uint t [[thread_position_in_grid]]) {
    for (uint i = 0; i < p[0]; ++i) m[t * p[0] + i] = uint4(t, i, t ^ i, 7u);
}
