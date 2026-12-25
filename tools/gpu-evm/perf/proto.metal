// Prototype interpreter for real EVM bytecode with 24 opcodes: the interpreter loop designs that
// were compared before interp.h was written. perf/proto.py assembles the programs and computes the
// expected results with its own small EVM.
//
//   DESIGN 0 byte opcode, table with gas and stack limits, one dense switch
//          1 the same, but PUSH, DUP and SWAP are tested before the switch
//          2 predecoded stream: one 64-bit word per instruction, gas and stack checks once per block
//   SYNC   0 lanes run freely  1 every step runs only the lanes with the smallest pc
//          2 lanes wait at the start of a basic block for lanes with a smaller pc
//   p0 repeats, p1 start (pc or stream index), p2 lanes that start later: lane % p2 extra steps, p3 1 reports steps
// Buffers: 0 results, 1 code, 2 jumpdest bitmap, 3 decoded stream, 4 constants of the stream,
//          5 stack scratch, 6 memory scratch, 7 calldata (64 words per lane, 4096 lanes repeat)
#include "abi.h"
#include "layout.h"
#include "u256.h"
#ifndef DESIGN
#define DESIGN 0
#endif
#ifndef SYNC
#define SYNC 0
#endif
// Variants of design 1. FETCH 1: one 8-byte load holds the opcode and up to 4 immediate bytes.
// CHECK 0: no gas and stack checks (only to see their cost)  1: one after the other  2: one combined test
#ifndef FETCH
#define FETCH 0
#endif
#ifndef CHECK
#define CHECK 1
#endif
#define STACK 64u
#define MEMORY 256u

struct Table {
    device U256* out;
    device const uint* code;
    device const uint* jumpdests;
    device const uint2* stream;
    device const uint* pool;
    device uint* stack;
    device uint* memory;
    device const uint* calldata;
};
struct Vm {
    U256 top;     // entry sp - 1
    uint sp;      // entries; entry i - 1 lives in slot i, slot 0 is a dummy
    uint pc;
    uint gas;
    uint words;   // memory size in words
    uint status;  // 0 running, else GE_ST_*
    uint lane;
    uint steps;
};

// Bits 0..7 gas, 8..11 operands, 12..15 results, 16 defined.
#define OP(gas, in, out) (0x10000u | (out) << 12 | (in) << 8 | (gas))
constant uint OPS[96] = {
    /* 00 */ OP(0, 0, 0), OP(3, 2, 1), OP(5, 2, 1), OP(3, 2, 1), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    /* 10 */ OP(3, 2, 1), OP(3, 2, 1), 0, 0, OP(3, 2, 1), OP(3, 1, 1), OP(3, 2, 1), OP(3, 2, 1), OP(3, 2, 1),
             OP(3, 1, 1), 0, OP(3, 2, 1), OP(3, 2, 1), 0, 0, 0,
    /* 20 */ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    /* 30 */ 0, 0, 0, 0, 0, OP(3, 1, 1), OP(2, 0, 1), 0, 0, 0, 0, 0, 0, 0, 0, 0,
    /* 40 */ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    /* 50 */ OP(2, 1, 0), OP(3, 1, 1), OP(3, 2, 0), 0, 0, 0, OP(8, 1, 0), OP(10, 2, 0), 0, 0, 0, OP(1, 0, 0),
             0, 0, 0, OP(2, 0, 1),
};

static U256 entry(constant Table& g, uint lane, uint slot) {
    return lane_load(g.stack, lane, STACK * 8u, (slot & (STACK - 1u)) * 8u);
}
static void keep(constant Table& g, uint lane, uint slot, U256 v) {
    lane_store(g.stack, lane, STACK * 8u, (slot & (STACK - 1u)) * 8u, v);
}
static void push(constant Table& g, thread Vm& m, U256 v) {
    keep(g, m.lane, m.sp, m.top);
    m.top = v;
    ++m.sp;
}
static uint code_byte(constant Table& g, uint pc) { return (g.code[pc >> 2] >> ((pc & 3u) * 8u)) & 255u; }

// The n bytes behind pc as a number. Limb i holds the four bytes that end 4 * i bytes before the end.
static U256 immediate(constant Table& g, uint pc, uint n) {
    U256 r = u256_zero();
    if (n == 0u) return r;
    uint at = pc + 1u + n, s = (at & 3u) * 8u;
    for (uint i = 0; i < 8u; ++i) {
        if (i * 4u >= n) break;
        uint end = at - i * 4u, hi = g.code[end >> 2], lo = g.code[(end >> 2) - 1u];
        uint w = s == 0u ? lo : (lo >> s) | (hi << (32u - s));
        uint have = n - i * 4u;
        r.l[i] = bswap32(w) & (have >= 4u ? 0xffffffffu : (1u << (have * 8u)) - 1u);
    }
    return r;
}

// Memory words hold numbers: byte 0 is the most significant byte of word 0.
static bool memory_grow(constant Table& g, thread Vm& m, U256 at) {
    uint offset = u256_sat32(at);
    if (offset > MEMORY * 4u - 32u) { m.status = GE_ST_RETRY_MEMORY; return false; }
    uint need = (offset + 32u + 31u) / 32u * 8u;
    if (need > m.words) {
        uint now = m.words / 8u, then = need / 8u;
        uint cost = (then * 3u + then * then / 512u) - (now * 3u + now * now / 512u);
        if (m.gas < cost) { m.status = GE_ST_OUT_OF_GAS; return false; }
        m.gas -= cost;
        for (uint i = m.words; i < need; i += 8u) lane_store(g.memory, m.lane, MEMORY, i, u256_zero());
        m.words = need;
    }
    return true;
}
static U256 mload(constant Table& g, thread Vm& m, uint offset) {
    U256 r;
    if ((offset & 31u) == 0u) {
        U256 v = lane_load(g.memory, m.lane, MEMORY, offset / 4u);
        for (uint k = 0; k < 8u; ++k) r.l[k] = v.l[7u - k];
        return r;
    }
    uint s = (offset & 3u) * 8u, prev = g.memory[lane_ix(m.lane, MEMORY, offset / 4u)];
    for (uint k = 0; k < 8u; ++k) {
        uint next = s == 0u && k == 7u ? 0u : g.memory[lane_ix(m.lane, MEMORY, offset / 4u + k + 1u)];
        r.l[7u - k] = s == 0u ? prev : (prev << s) | (next >> (32u - s));
        prev = next;
    }
    return r;
}
static void mstore(constant Table& g, thread Vm& m, uint offset, U256 v) {
    if ((offset & 31u) == 0u) {
        U256 r;
        for (uint k = 0; k < 8u; ++k) r.l[k] = v.l[7u - k];
        lane_store(g.memory, m.lane, MEMORY, offset / 4u, r);
        return;
    }
    uint s = (offset & 3u) * 8u, first = offset / 4u;
    for (uint k = 0; k < 9u; ++k) {
        uint hi = k > 0u ? v.l[8u - k] : 0u, lo = k < 8u ? v.l[7u - k] : 0u;
        uint w = s == 0u ? lo : (hi << (32u - s)) | (lo >> s);
        uint keep_mask = k == 0u ? ~(0xffffffffu >> s) : k == 8u ? (s == 0u ? 0xffffffffu : 0xffffffffu >> s) : 0u;
        if (keep_mask == 0xffffffffu) continue;
        uint at = lane_ix(m.lane, MEMORY, first + k);
        g.memory[at] = keep_mask == 0u ? w : (g.memory[at] & keep_mask) | (w & ~keep_mask);
    }
}
static U256 calldata(constant Table& g, thread Vm& m, U256 at) {
    U256 r = u256_zero();
    uint offset = u256_sat32(at);
    if (offset >= 256u) return r;
    device const uint* p = g.calldata + (m.lane & 4095u) * 64u;
    uint s = (offset & 3u) * 8u, first = offset / 4u;
    for (uint k = 0; k < 8u; ++k) {
        uint a = first + k < 64u ? p[first + k] : 0u, b = first + k + 1u < 64u ? p[first + k + 1u] : 0u;
        r.l[7u - k] = bswap32(s == 0u ? a : (a >> s) | (b << (32u - s)));
    }
    return r;
}
static bool jumpdest(constant Table& g, uint at) { return at < 1024u && ((g.jumpdests[at >> 5] >> (at & 31u)) & 1u); }

// Two operands: a is the top, b the entry below.
static U256 binary(uint op, U256 a, U256 b) {
    switch (op) {
        case 0x01: return u256_add(a, b);
        case 0x02: return u256_mul(a, b);
        case 0x03: return u256_sub(a, b);
        case 0x10: return u256_u32(u256_lt(a, b));
        case 0x11: return u256_u32(u256_gt(a, b));
        case 0x14: return u256_u32(u256_eq(a, b));
        case 0x16: return u256_and(a, b);
        case 0x17: return u256_or(a, b);
        case 0x18: return u256_xor(a, b);
        case 0x1b: return u256_shl(a, b);
        default: return u256_shr(a, b);
    }
}
static void dup(constant Table& g, thread Vm& m, uint n) {
    U256 v = n == 1u ? m.top : entry(g, m.lane, m.sp - n + 1u);
    push(g, m, v);
}
static void swap(constant Table& g, thread Vm& m, uint n) {
    U256 v = entry(g, m.lane, m.sp - n);
    keep(g, m.lane, m.sp - n, m.top);
    m.top = v;
}
static void pop(constant Table& g, thread Vm& m) {
    --m.sp;
    m.top = entry(g, m.lane, m.sp);
}

// Everything except PUSH, DUP, SWAP and jumps. `op` is the EVM opcode.
static void plain(constant Table& g, thread Vm& m, uint op) {
    switch (op) {
        case 0x15: m.top = u256_u32(u256_is_zero(m.top)); break;
        case 0x19: m.top = u256_not(m.top); break;
        case 0x35: m.top = calldata(g, m, m.top); break;
        case 0x36: push(g, m, u256_u32(256u)); break;
        case 0x50: pop(g, m); break;
        case 0x51:
            if (memory_grow(g, m, m.top)) m.top = mload(g, m, m.top.l[0]);
            break;
        case 0x52:
            if (memory_grow(g, m, m.top)) {
                mstore(g, m, m.top.l[0], entry(g, m.lane, m.sp - 1u));
                m.sp -= 2u;
                m.top = entry(g, m.lane, m.sp);
            }
            break;
        case 0x5b: break;
        case 0x00: m.status = GE_ST_SUCCESS; break;
        case 0x01: case 0x02: case 0x03: case 0x10: case 0x11: case 0x14: case 0x16: case 0x17: case 0x18:
        case 0x1b: case 0x1c: {
            U256 b = entry(g, m.lane, m.sp - 1u);
            --m.sp;
            m.top = binary(op, m.top, b);
            break;
        }
        default: m.status = GE_ST_INVALID_OPCODE; break;
    }
}

#if DESIGN < 2
static void jump(constant Table& g, thread Vm& m, bool conditional) {
    uint target = u256_sat32(m.top);
    bool taken = !conditional || !u256_is_zero(entry(g, m.lane, m.sp - 1u));
    m.sp -= conditional ? 2u : 1u;
    m.top = entry(g, m.lane, m.sp);
    if (!taken) return;
    if (!jumpdest(g, target)) { m.status = GE_ST_INVALID_JUMP; return; }
    m.pc = target;
}
#if FETCH
static ulong window(constant Table& g, uint pc) {
    uint2 w = *(device const packed_uint2*)(g.code + (pc >> 2));
    return as_type<ulong>(w) >> ((pc & 3u) * 8u);
}
#endif
static void step(constant Table& g, thread Vm& m) {
#if FETCH
    ulong view = window(g, m.pc);
    uint op = uint(view) & 255u;
#else
    uint op = code_byte(g, m.pc);
#endif
    // PUSH1..32, DUP and SWAP cost 3; n is 1..32, 1..16 or 1..16.
    uint n = op < 0x80u ? op - 0x5fu : (op & 15u) + 1u;
    uint info = op < 0x60u ? OPS[op] : op < 0x80u ? OP(3, 0, 1) : op < 0x90u ? OP(3, n & 31u, 0) : OP(3, 0, 0);
    uint cost = info & 255u, need = op < 0x80u ? (info >> 8) & 15u : op < 0x90u ? n : n + 1u;
    bool grows = op >= 0x5fu ? op < 0x90u : op == 0x36u;
    bool undefined = op >= 0xa0u || (op < 0x60u && !(info & 0x10000u));
#if CHECK == 1
    if (undefined) { m.status = GE_ST_INVALID_OPCODE; return; }
    if (m.sp < need) { m.status = GE_ST_STACK_UNDERFLOW; return; }
    if (grows && m.sp >= STACK - 1u) { m.status = GE_ST_RETRY_STACK; return; }
    if (m.gas < cost) { m.status = GE_ST_OUT_OF_GAS; return; }
#elif CHECK == 2
    // sp - need wraps to a large number on underflow, so one comparison covers both ends of the stack.
    if (undefined | (m.sp - need > STACK - 2u - need + uint(!grows)) | (m.gas < cost)) {
        m.status = undefined ? GE_ST_INVALID_OPCODE : m.sp < need ? GE_ST_STACK_UNDERFLOW
            : m.gas < cost ? GE_ST_OUT_OF_GAS : GE_ST_RETRY_STACK;
        return;
    }
#endif
    m.gas -= cost;
    uint pc = m.pc;
    ++m.pc;
#if DESIGN == 1
    if (op >= 0x5fu) {
#if FETCH
        if (op < 0x80u) {
            m.pc += n;
            U256 v = u256_u32(n == 0u ? 0u : bswap32(uint(view >> 8)) >> ((32u - n * 8u) & 31u));
            if (n > 4u) v = immediate(g, pc, n);
            push(g, m, v);
        }
#else
        if (op < 0x80u) { m.pc += n; push(g, m, immediate(g, pc, n)); }
#endif
        else if (op < 0x90u) dup(g, m, n);
        else swap(g, m, n);
        return;
    }
    if ((op & 0xfeu) == 0x56u) { jump(g, m, op == 0x57u); return; }
    plain(g, m, op);
#else
    uint kind = op < 0x5fu ? op : op < 0x80u ? 0x5fu : op < 0x90u ? 0x80u : 0x90u;
    switch (kind) {
        case 0x5f: m.pc += n; push(g, m, immediate(g, pc, n)); break;
        case 0x80: dup(g, m, n); break;
        case 0x90: swap(g, m, n); break;
        case 0x56: jump(g, m, false); break;
        case 0x57: jump(g, m, true); break;
        default: plain(g, m, op); break;
    }
#endif
}
#else
// Stream word: x = kind (8 bits) | n (8 bits) | 16 bits free, y = argument.
//   0xf0 block: x bits 8..31 gas of the block, y = entries needed | growth << 16
//   0xf1 push y (fits 32 bits)   0xf2 push pool entry y   0xf3 jump to y   0xf4 jump to y when the top is not zero
//   0x56, 0x57 dynamic jumps: the target goes through the map behind the pool, word 1024 * 8 + pc
static void step(constant Table& g, thread Vm& m) {
    uint2 w = g.stream[m.pc];
    uint kind = w.x & 255u, n = (w.x >> 8) & 255u;
    ++m.pc;
    if (kind == 0xf1u) { push(g, m, u256_u32(w.y)); return; }
    if (kind == 0x80u) { dup(g, m, n); return; }
    if (kind == 0x90u) { swap(g, m, n); return; }
    if (kind == 0xf0u) {
        uint gas = w.x >> 8;
        if (m.gas < gas) { m.status = GE_ST_OUT_OF_GAS; return; }
        if (m.sp < (w.y & 0xffffu)) { m.status = GE_ST_STACK_UNDERFLOW; return; }
        if (m.sp + (w.y >> 16) > STACK - 1u) { m.status = GE_ST_RETRY_STACK; return; }
        m.gas -= gas;
        return;
    }
    if (kind == 0xf4u) {
        bool taken = !u256_is_zero(m.top);
        pop(g, m);
        if (taken) m.pc = w.y;
        return;
    }
    switch (kind) {
        case 0xf2: push(g, m, *(device const U256*)(g.pool + w.y * 8u)); break;
        case 0xf3: m.pc = w.y; break;
        case 0x56: case 0x57: {
            uint target = u256_sat32(m.top);
            bool taken = kind == 0x56u || !u256_is_zero(entry(g, m.lane, m.sp - 1u));
            m.sp -= kind == 0x56u ? 1u : 2u;
            m.top = entry(g, m.lane, m.sp);
            if (!taken) break;
            uint to = target < 1024u ? g.pool[8192u + target] : 0u;
            if (to == 0u) m.status = GE_ST_INVALID_JUMP; else m.pc = to;
            break;
        }
        default: plain(g, m, kind); break;
    }
}
#endif

static bool leader(constant Table& g, thread const Vm& m) {
#if SYNC == 0
    return true;
#elif SYNC == 1
    return m.pc == simd_min(m.status == 0u ? m.pc : GE_NONE);
#else
#if DESIGN == 2
    bool head = (g.stream[m.pc].x & 255u) == 0xf0u;
#else
    bool head = code_byte(g, m.pc) == 0x5bu;
#endif
    uint low = simd_min(m.status == 0u ? m.pc : GE_NONE);
    return !head || m.pc == low;
#endif
}

kernel void proto(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]],
                  uint lane [[thread_position_in_grid]]) {
    U256 sum = u256_zero();
    uint total = 0;
    for (uint r = 0; r < p[0]; ++r) {
        Vm m;
        m.top = u256_zero();
        m.sp = 0;
        m.pc = p[1];
        m.gas = 1000000u;
        m.words = 0;
        m.status = 0;
        m.lane = lane;
        m.steps = 0;
        uint late = p[2] > 1u ? lane % p[2] : 0u;
        for (uint i = 0; i < 100000u; ++i) {
            if (simd_all(m.status != 0u)) break;
            if (m.status != 0u || i < late || !leader(g, m)) continue;
            step(g, m);
            ++m.steps;
        }
        m.top.l[1] ^= m.gas;
        m.top.l[2] ^= m.status;
        sum = u256_add(sum, m.top);
        total += m.steps;
    }
    // Limb 7 is left out of the check: it carries the steps, which depend on the design.
    sum.l[7] = p[3] ? total : 0u;
    g.out[lane] = sum;
}
