// Dispatch cost: how a kernel gets from an opcode byte to its handler.
//
//   DISP  0 dense switch  1 two switches (high bits, then low 4 bits)  2 visible function table, state by
//         reference  3 visible function table, registers by value  4 if-chain over 8 classes, then switch
//   CASES number of handlers; NOINLINE 1 makes every handler a real function
//   HEAVY 0 no large handlers  1 four large handlers inline  2 the same as real functions (never executed)
//   p0 steps, p1 program length (power of two), p2 distinct opcodes per SIMD group
// Every handler is a binary operation on a 256-bit stack in device memory (32-byte interleave) with the
// top of the stack in registers. All handlers differ, so the compiler cannot merge them.
#include <metal_stdlib>
using namespace metal;
#ifndef DISP
#define DISP 0
#endif
#ifndef CASES
#define CASES 128
#endif
#ifndef HEAVY
#define HEAVY 0
#endif
#ifndef NOINLINE
#define NOINLINE 0
#endif
#if NOINLINE
#define HANDLER __attribute__((noinline))
#else
#define HANDLER inline
#endif

struct U256 { uint l[8]; };
struct Table { device uint* out; device const uchar* prog; device uint* stack; device uint* extra; };
struct State { U256 top; uint gas; uint pc; device uint4* st; };

static inline U256 below(device uint4* st) {
    U256 r;
    uint4 a = st[0], b = st[1];
    for (uint k = 0; k < 4u; ++k) { r.l[k] = a[k]; r.l[k + 4u] = b[k]; }
    return r;
}
static inline void keep(device uint4* st, U256 v) {
    st[64] = uint4(v.l[0], v.l[1], v.l[2], v.l[3]);
    st[65] = uint4(v.l[4], v.l[5], v.l[6], v.l[7]);
}

// One 256-bit addition with a constant that differs per opcode.
static inline U256 body(U256 a, U256 b, uint n) {
    ulong c = n;
    U256 r;
    for (uint k = 0; k < 8u; ++k) { c += (ulong)a.l[k] + (b.l[k] ^ (n * 0x9e3779b9u)); r.l[k] = (uint)c; c >>= 32; }
    return r;
}
template <uint N> HANDLER void op(thread State& s) {
    U256 b = below(s.st);
    keep(s.st, s.top);
    s.top = body(s.top, b, N * 7u + 1u);
}

#if HEAVY == 1
#define BIG inline
#else
#define BIG __attribute__((noinline))
#endif
// 512-bit product reduced bit by bit: big arrays and a long loop, like a simple MULMOD.
static BIG U256 big(U256 a, U256 b, U256 m, uint salt) {
    uint w[17] = {0};
    for (uint i = 0; i < 8u; ++i) {
        ulong c = salt;
        for (uint j = 0; j < 8u; ++j) { c += (ulong)a.l[i] * b.l[j] + w[i + j]; w[i + j] = (uint)c; c >>= 32; }
        w[i + 8u] = (uint)c;
    }
    U256 r = {{0}};
    for (uint i = 0; i < 512u; ++i) {
        uint top = r.l[7] >> 31;
        for (uint k = 7; k > 0u; --k) r.l[k] = (r.l[k] << 1) | (r.l[k - 1u] >> 31);
        r.l[0] = (r.l[0] << 1) | ((w[15] >> 31) & 1u);
        for (uint k = 15; k > 0u; --k) w[k] = (w[k] << 1) | (w[k - 1u] >> 31);
        w[0] <<= 1;
        U256 d;
        ulong c = 1;
        for (uint k = 0; k < 8u; ++k) { c += (ulong)r.l[k] + ~m.l[k]; d.l[k] = (uint)c; c >>= 32; }
        if (top || c) r = d;
    }
    return r;
}

#define ONE(n) case n: if (n < CASES) op<n>(s); break;
#define FOUR(n) ONE(n) ONE(n + 1) ONE(n + 2) ONE(n + 3)
#define SIXTEEN(n) FOUR(n) FOUR(n + 4) FOUR(n + 8) FOUR(n + 12)
#define ROW(h) case h: switch (c & 15u) { ROWS(h * 16) } break;
#define ROWS(b) L(b, 0) L(b, 1) L(b, 2) L(b, 3) L(b, 4) L(b, 5) L(b, 6) L(b, 7) \
                L(b, 8) L(b, 9) L(b, 10) L(b, 11) L(b, 12) L(b, 13) L(b, 14) L(b, 15)
#define L(b, i) case i: if (b + i < CASES) op<b + i>(s); break;

static inline void step(thread State& s, uint c) {
#if DISP == 0
    switch (c) {
        SIXTEEN(0) SIXTEEN(16) SIXTEEN(32) SIXTEEN(48) SIXTEEN(64) SIXTEEN(80) SIXTEEN(96) SIXTEEN(112)
        SIXTEEN(128) SIXTEEN(144)
#if HEAVY
        case 200: s.top = big(s.top, below(s.st), below(s.st + 64), 1u); break;
        case 201: s.top = big(below(s.st), s.top, below(s.st + 64), 2u); break;
        case 202: s.top = big(below(s.st + 64), s.top, below(s.st), 3u); break;
        case 203: s.top = big(below(s.st + 64), below(s.st), s.top, 4u); break;
#endif
        default: s.gas = 0; break;
    }
#elif DISP == 1
    switch (c >> 4) { ROW(0) ROW(1) ROW(2) ROW(3) ROW(4) ROW(5) ROW(6) ROW(7) ROW(8) ROW(9) default: s.gas = 0; }
#elif DISP == 4
    uint h = c >> 4;
    if (h < 2u) { switch (c) { SIXTEEN(0) SIXTEEN(16) } }
    else if (h < 4u) { switch (c) { SIXTEEN(32) SIXTEEN(48) } }
    else if (h < 6u) { switch (c) { SIXTEEN(64) SIXTEEN(80) } }
    else if (h < 8u) { switch (c) { SIXTEEN(96) SIXTEEN(112) } }
    else { switch (c) { SIXTEEN(128) SIXTEEN(144) default: s.gas = 0; } }
#endif
}

#if DISP == 2
typedef void Fn(thread State&);
#define V(n) [[visible]] void f##n(thread State& s) { op<n>(s); }
#elif DISP == 3
struct Regs { uint4 a, b; };
typedef Regs Fn(Regs, device uint4*);
#define V(n) [[visible]] Regs f##n(Regs r, device uint4* st) { State s; s.st = st; s.gas = 0; s.pc = 0; \
    for (uint k = 0; k < 4u; ++k) { s.top.l[k] = r.a[k]; s.top.l[k + 4u] = r.b[k]; } op<n>(s); \
    for (uint k = 0; k < 4u; ++k) { r.a[k] = s.top.l[k]; r.b[k] = s.top.l[k + 4u]; } return r; }
#endif
#if DISP == 2 || DISP == 3
#define T(d) V(d##0) V(d##1) V(d##2) V(d##3) V(d##4) V(d##5) V(d##6) V(d##7) V(d##8) V(d##9)
V(0) V(1) V(2) V(3) V(4) V(5) V(6) V(7) V(8) V(9)
T(1) T(2) T(3) T(4) T(5) T(6) T(7) T(8) T(9) T(10) T(11) T(12) T(13) T(14)
#endif

kernel void dispatch(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]],
#if DISP == 2 || DISP == 3
                     visible_function_table<Fn> table [[buffer(2)]],
#endif
                     uint tid [[thread_position_in_grid]]) {
    State s;
    for (uint k = 0; k < 8u; ++k) s.top.l[k] = tid * 2654435761u + k;
    s.gas = p[0];
    s.pc = tid % p[2];
    s.st = (device uint4*)g.stack + ((tid & ~31u) * 16u + (tid & 31u)) * 2u;
    keep(s.st - 64, s.top);
    uint mask = p[1] - 1u;
    while (s.gas > 0u) {
        uint c = g.prog[s.pc & mask];
        s.pc += 1u;
        s.gas -= 1u;
#if DISP == 2
        if (c < CASES) table[c](s);
#elif DISP == 3
        if (c < CASES) {
            Regs r = { uint4(s.top.l[0], s.top.l[1], s.top.l[2], s.top.l[3]),
                       uint4(s.top.l[4], s.top.l[5], s.top.l[6], s.top.l[7]) };
            r = table[c](r, s.st);
            for (uint k = 0; k < 4u; ++k) { s.top.l[k] = r.a[k]; s.top.l[k + 4u] = r.b[k]; }
        }
#else
        step(s, c);
#endif
    }
    uint h = 0;
    for (uint k = 0; k < 8u; ++k) h = (h ^ s.top.l[k]) * 0x01000193u;
    g.out[tid] = h;
}
