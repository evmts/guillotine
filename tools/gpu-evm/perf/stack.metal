// EVM stack placement and top-of-stack caching, measured with a loop of stack operations.
//
// Every step reads one opcode from a program in device memory and dispatches it with a switch,
// so the compiler cannot forward values between steps. The program is the inner loop of typical
// Solidity code: DUP, SWAP, PUSH, ADD, AND, POP and a store-like pop of two.
//   PLACE 0 private array  1 device, 4-byte interleave  2 device, 16-byte  3 device, 32-byte
//         4 threadgroup, word interleave  5 threadgroup, whole entries  6 device, not interleaved
//         7 private array of uint4 pairs (16-byte aligned)
//         8 device, 32-byte with packed_uint4  9 device, 32-byte as a struct copy
//   DEPTH entries per lane, TOS entries cached in registers (0..4)
//   p0 steps, p1 program length (power of two), p2 spread of the initial depth across lanes
#include <metal_stdlib>
using namespace metal;

#ifndef PLACE
#define PLACE 0
#endif
#ifndef DEPTH
#define DEPTH 32
#endif
#ifndef TOS
#define TOS 0
#endif

struct U256 { uint l[8]; };
struct Table { device uint* out; device const uint* prog; device uint* stack; device uint* extra; };

#if PLACE == 0
#define STACK_ARG thread U256* st
#define STACK_USE st
#elif PLACE == 7
#define STACK_ARG thread uint4* st
#define STACK_USE st
#elif PLACE == 4 || PLACE == 5
#define STACK_ARG threadgroup uint* st, uint lane
#define STACK_USE st, lane
#else
#define STACK_ARG device uint* st, uint lane
#define STACK_USE st, lane
#endif

static inline U256 load(STACK_ARG, uint i) {
    U256 r;
#if PLACE == 0
    r = st[i];
#elif PLACE == 7
    uint4 a = st[i * 2u], b = st[i * 2u + 1u];
    for (uint k = 0; k < 4u; ++k) { r.l[k] = a[k]; r.l[k + 4u] = b[k]; }
#elif PLACE == 1
    device const uint* p = st + (lane & ~31u) * DEPTH * 8u + i * 256u + (lane & 31u);
    for (uint k = 0; k < 8u; ++k) r.l[k] = p[k * 32u];
#elif PLACE == 2
    device const uint4* p = (device const uint4*)st + (lane & ~31u) * DEPTH * 2u + i * 64u + (lane & 31u);
    uint4 a = p[0], b = p[32];
    for (uint k = 0; k < 4u; ++k) { r.l[k] = a[k]; r.l[k + 4u] = b[k]; }
#elif PLACE == 3
    device const uint4* p = (device const uint4*)st + ((lane & ~31u) * DEPTH + i * 32u + (lane & 31u)) * 2u;
    uint4 a = p[0], b = p[1];
    for (uint k = 0; k < 4u; ++k) { r.l[k] = a[k]; r.l[k + 4u] = b[k]; }
#elif PLACE == 8
    device const packed_uint4* p = (device const packed_uint4*)st + ((lane & ~31u) * DEPTH + i * 32u + (lane & 31u)) * 2u;
    uint4 a = p[0], b = p[1];
    for (uint k = 0; k < 4u; ++k) { r.l[k] = a[k]; r.l[k + 4u] = b[k]; }
#elif PLACE == 9
    r = ((device const U256*)st)[(lane & ~31u) * DEPTH + i * 32u + (lane & 31u)];
#elif PLACE == 4
    threadgroup const uint* p = st + i * 256u + lane;
    for (uint k = 0; k < 8u; ++k) r.l[k] = p[k * 32u];
#elif PLACE == 5
    threadgroup const uint4* p = (threadgroup const uint4*)st + (lane * DEPTH + i) * 2u;
    uint4 a = p[0], b = p[1];
    for (uint k = 0; k < 4u; ++k) { r.l[k] = a[k]; r.l[k + 4u] = b[k]; }
#else
    device const uint4* p = (device const uint4*)st + (lane * DEPTH + i) * 2u;
    uint4 a = p[0], b = p[1];
    for (uint k = 0; k < 4u; ++k) { r.l[k] = a[k]; r.l[k + 4u] = b[k]; }
#endif
    return r;
}

static inline void store(STACK_ARG, uint i, U256 v) {
#if PLACE == 0
    st[i] = v;
#elif PLACE == 7
    st[i * 2u] = uint4(v.l[0], v.l[1], v.l[2], v.l[3]);
    st[i * 2u + 1u] = uint4(v.l[4], v.l[5], v.l[6], v.l[7]);
#elif PLACE == 1
    device uint* p = st + (lane & ~31u) * DEPTH * 8u + i * 256u + (lane & 31u);
    for (uint k = 0; k < 8u; ++k) p[k * 32u] = v.l[k];
#elif PLACE == 9
    ((device U256*)st)[(lane & ~31u) * DEPTH + i * 32u + (lane & 31u)] = v;
#elif PLACE == 4
    threadgroup uint* p = st + i * 256u + lane;
    for (uint k = 0; k < 8u; ++k) p[k * 32u] = v.l[k];
#else
    uint4 a = uint4(v.l[0], v.l[1], v.l[2], v.l[3]), b = uint4(v.l[4], v.l[5], v.l[6], v.l[7]);
#if PLACE == 2
    device uint4* p = (device uint4*)st + (lane & ~31u) * DEPTH * 2u + i * 64u + (lane & 31u);
    p[0] = a; p[32] = b;
#elif PLACE == 3
    device uint4* p = (device uint4*)st + ((lane & ~31u) * DEPTH + i * 32u + (lane & 31u)) * 2u;
    p[0] = a; p[1] = b;
#elif PLACE == 8
    device packed_uint4* p = (device packed_uint4*)st + ((lane & ~31u) * DEPTH + i * 32u + (lane & 31u)) * 2u;
    p[0] = a; p[1] = b;
#elif PLACE == 5
    threadgroup uint4* p = (threadgroup uint4*)st + (lane * DEPTH + i) * 2u;
    p[0] = a; p[1] = b;
#else
    device uint4* p = (device uint4*)st + (lane * DEPTH + i) * 2u;
    p[0] = a; p[1] = b;
#endif
#endif
}

static inline U256 add(U256 a, U256 b) {
    U256 r;
    ulong c = 0;
    for (uint k = 0; k < 8u; ++k) { c += (ulong)a.l[k] + b.l[k]; r.l[k] = (uint)c; c >>= 32; }
    return r;
}

// The top TOS entries live in t[]; memory holds the entries below them.
struct Top { U256 t[TOS + 1]; };

static inline void push(STACK_ARG, thread Top& top, thread uint& sp, U256 v) {
#if TOS == 0
    store(STACK_USE, sp, v);
#else
    if (sp >= TOS) store(STACK_USE, sp - TOS, top.t[TOS - 1]);
    for (uint k = TOS - 1; k > 0; --k) top.t[k] = top.t[k - 1];
    top.t[0] = v;
#endif
    ++sp;
}

static inline U256 pop(STACK_ARG, thread Top& top, thread uint& sp) {
    --sp;
#if TOS == 0
    return load(STACK_USE, sp);
#else
    U256 v = top.t[0];
    for (uint k = 1; k < TOS; ++k) top.t[k - 1] = top.t[k];
    if (sp >= TOS) top.t[TOS - 1] = load(STACK_USE, sp - TOS);
    return v;
#endif
}

// Two operands replaced by one result.
static inline void binary(STACK_ARG, thread Top& top, thread uint& sp, uint op) {
#if TOS == 0
    U256 a = load(STACK_USE, sp - 1u), b = load(STACK_USE, sp - 2u);
#elif TOS == 1
    U256 a = top.t[0], b = load(STACK_USE, sp - 2u);
#else
    U256 a = top.t[0], b = top.t[1];
#endif
    U256 r;
    if (op == 0u) r = add(a, b);
    else for (uint k = 0; k < 8u; ++k) r.l[k] = a.l[k] & (b.l[k] | 0xffffu);
    --sp;
#if TOS == 0
    store(STACK_USE, sp - 1u, r);
#elif TOS == 1
    top.t[0] = r;
#else
    for (uint k = 2; k < TOS; ++k) top.t[k - 1] = top.t[k];
    if (sp >= TOS) top.t[TOS - 1] = load(STACK_USE, sp - TOS);
    top.t[0] = r;
#endif
}

static inline U256 peek(STACK_ARG, thread Top& top, uint sp, uint n) {
#if TOS > 0
    if (n < TOS) return top.t[n];
#endif
    return load(STACK_USE, sp - 1u - n);
}

static inline void poke(STACK_ARG, thread Top& top, uint sp, uint n, U256 v) {
#if TOS > 0
    if (n < TOS) { top.t[n] = v; return; }
#endif
    store(STACK_USE, sp - 1u - n, v);
}

kernel void stack_ops(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]],
#if PLACE == 4 || PLACE == 5
                      threadgroup uint* local [[threadgroup(0)]],
#endif
                      uint tid [[thread_position_in_grid]], uint lid [[thread_position_in_threadgroup]]) {
    uint steps = p[0], mask = p[1] - 1u;
#if PLACE == 0
    U256 st[DEPTH];
#elif PLACE == 7
    uint4 st[DEPTH * 2];
#elif PLACE == 4 || PLACE == 5
    threadgroup uint* st = local;
    uint lane = lid;
#else
    device uint* st = g.stack;
    uint lane = tid;
#endif
    Top top;
    uint sp = 0;
    uint first = 8u + (p[2] ? (tid * 7u) % p[2] : 0u);
    U256 v;
    for (uint k = 0; k < 8u; ++k) v.l[k] = tid * 2654435761u + k;
    for (uint i = 0; i < first; ++i) { v.l[i & 7u] += i; push(STACK_USE, top, sp, v); }
    for (uint i = 0; i < steps; ++i) {
        uint op = g.prog[i & mask];
        uint n = op >> 4;
        switch (op & 15u) {
            case 0: binary(STACK_USE, top, sp, 0u); break;
            case 1: binary(STACK_USE, top, sp, 1u); break;
            case 2: { U256 x = peek(STACK_USE, top, sp, n); push(STACK_USE, top, sp, x); break; }
            case 3: {
                U256 a = peek(STACK_USE, top, sp, 0u), b = peek(STACK_USE, top, sp, n);
                poke(STACK_USE, top, sp, 0u, b);
                poke(STACK_USE, top, sp, n, a);
                break;
            }
            case 4: (void)pop(STACK_USE, top, sp); break;
            default: { U256 x; for (uint k = 0; k < 8u; ++k) x.l[k] = 0; x.l[0] = n; push(STACK_USE, top, sp, x); }
        }
    }
    uint h = 0;
    while (sp > 0u) {
        U256 a = pop(STACK_USE, top, sp);
        for (uint k = 0; k < 8u; ++k) h = (h ^ a.l[k]) * 0x01000193u;
    }
    g.out[tid] = h;
}
