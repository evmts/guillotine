// The virtual machine of one lane: opcode table, registers, call frames, gas and stack helpers.
//
// Stack: entry i (1 = lowest) of a frame lives in slot VmFrame.sbase + i of the lane stack. The top
// entry is kept in VmRegs.top, its slot is stale. Slot sbase itself is a dummy that receives the
// stale top of an empty stack, so push needs no branch.
#ifndef GE_INTERP_FRAME_H
#define GE_INTERP_FRAME_H
#include "interp_mem.h"
#include "tx.h"

// ------------------------------------------------------------ opcode table
// bits 0..7 static gas | 8..12 operands | 13 pushes one entry more than it pops
// | 16..20 GE_OP_* class of the fast loop, 0 = only the slow path runs it | 31 defined
#define GE_OP_PUSH 1u
#define GE_OP_DUP 2u
#define GE_OP_SWAP 3u
#define GE_OP_ALU 4u
#define GE_OP_TEST 5u
#define GE_OP_POP 6u
#define GE_OP_JUMPDEST 7u
#define GE_OP_JUMP 8u
#define GE_OP_JUMPI 9u
#define GE_OP_MLOAD 10u
#define GE_OP_MSTORE 11u
#define GE_OP_SHIFT 12u
#define GE_OP_MUL 13u
#define GE_OP_ENV 14u
#define GE_OP_DATA 15u
#define GE_OP_BYTE 16u

#define GE_OP(kind, gas, need, grow) (0x80000000u | ((kind) << 16) | ((grow) << 13) | ((need) << 8) | (gas))
#define GE_OPX8(kind, gas, need, step, grow)                                                          \
    GE_OP(kind, gas, need, grow), GE_OP(kind, gas, (need) + (step), grow),                            \
    GE_OP(kind, gas, (need) + 2u * (step), grow), GE_OP(kind, gas, (need) + 3u * (step), grow),       \
    GE_OP(kind, gas, (need) + 4u * (step), grow), GE_OP(kind, gas, (need) + 5u * (step), grow),       \
    GE_OP(kind, gas, (need) + 6u * (step), grow), GE_OP(kind, gas, (need) + 7u * (step), grow)
#define GE_OP0X8 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u

constant uint GE_OPS[256] = {
    // 0x00 STOP ADD MUL SUB DIV SDIV MOD SMOD
    GE_OP(0u, 0u, 0u, 0u), GE_OP(GE_OP_ALU, 3u, 2u, 0u), GE_OP(GE_OP_MUL, 5u, 2u, 0u), GE_OP(GE_OP_ALU, 3u, 2u, 0u),
    GE_OP(0u, 5u, 2u, 0u), GE_OP(0u, 5u, 2u, 0u), GE_OP(0u, 5u, 2u, 0u), GE_OP(0u, 5u, 2u, 0u),
    // 0x08 ADDMOD MULMOD EXP SIGNEXTEND
    GE_OP(0u, 8u, 3u, 0u), GE_OP(0u, 8u, 3u, 0u), GE_OP(0u, 10u, 2u, 0u), GE_OP(GE_OP_BYTE, 5u, 2u, 0u),
    0u, 0u, 0u, 0u,
    // 0x10 LT GT SLT SGT EQ ISZERO AND OR
    GE_OP(GE_OP_ALU, 3u, 2u, 0u), GE_OP(GE_OP_ALU, 3u, 2u, 0u), GE_OP(GE_OP_ALU, 3u, 2u, 0u),
    GE_OP(GE_OP_ALU, 3u, 2u, 0u), GE_OP(GE_OP_ALU, 3u, 2u, 0u), GE_OP(GE_OP_TEST, 3u, 1u, 0u),
    GE_OP(GE_OP_ALU, 3u, 2u, 0u), GE_OP(GE_OP_ALU, 3u, 2u, 0u),
    // 0x18 XOR NOT BYTE SHL SHR SAR CLZ
    GE_OP(GE_OP_ALU, 3u, 2u, 0u), GE_OP(GE_OP_TEST, 3u, 1u, 0u), GE_OP(GE_OP_BYTE, 3u, 2u, 0u),
    GE_OP(GE_OP_SHIFT, 3u, 2u, 0u), GE_OP(GE_OP_SHIFT, 3u, 2u, 0u), GE_OP(GE_OP_SHIFT, 3u, 2u, 0u),
    GE_OP(0u, 5u, 1u, 0u), 0u,
    // 0x20 KECCAK256
    GE_OP(0u, 30u, 2u, 0u), 0u, 0u, 0u, 0u, 0u, 0u, 0u, GE_OP0X8,
    // 0x30 ADDRESS BALANCE ORIGIN CALLER CALLVALUE CALLDATALOAD CALLDATASIZE CALLDATACOPY
    GE_OP(GE_OP_ENV, 2u, 0u, 1u), GE_OP(0u, 0u, 1u, 0u), GE_OP(0u, 2u, 0u, 1u), GE_OP(GE_OP_ENV, 2u, 0u, 1u),
    GE_OP(GE_OP_ENV, 2u, 0u, 1u), GE_OP(GE_OP_DATA, 3u, 1u, 0u), GE_OP(GE_OP_ENV, 2u, 0u, 1u),
    GE_OP(0u, 3u, 3u, 0u),
    // 0x38 CODESIZE CODECOPY GASPRICE EXTCODESIZE EXTCODECOPY RETURNDATASIZE RETURNDATACOPY EXTCODEHASH
    GE_OP(GE_OP_ENV, 2u, 0u, 1u), GE_OP(0u, 3u, 3u, 0u), GE_OP(0u, 2u, 0u, 1u), GE_OP(0u, 0u, 1u, 0u),
    GE_OP(0u, 0u, 4u, 0u), GE_OP(GE_OP_ENV, 2u, 0u, 1u), GE_OP(0u, 3u, 3u, 0u), GE_OP(0u, 0u, 1u, 0u),
    // 0x40 BLOCKHASH COINBASE TIMESTAMP NUMBER PREVRANDAO GASLIMIT CHAINID SELFBALANCE
    GE_OP(0u, 20u, 1u, 0u), GE_OP(0u, 2u, 0u, 1u), GE_OP(0u, 2u, 0u, 1u), GE_OP(0u, 2u, 0u, 1u),
    GE_OP(0u, 2u, 0u, 1u), GE_OP(0u, 2u, 0u, 1u), GE_OP(0u, 2u, 0u, 1u), GE_OP(0u, 5u, 0u, 1u),
    // 0x48 BASEFEE BLOBHASH BLOBBASEFEE
    GE_OP(0u, 2u, 0u, 1u), GE_OP(0u, 3u, 1u, 0u), GE_OP(0u, 2u, 0u, 1u), 0u, 0u, 0u, 0u, 0u,
    // 0x50 POP MLOAD MSTORE MSTORE8 SLOAD SSTORE JUMP JUMPI
    GE_OP(GE_OP_POP, 2u, 1u, 0u), GE_OP(GE_OP_MLOAD, 3u, 1u, 0u), GE_OP(GE_OP_MSTORE, 3u, 2u, 0u),
    GE_OP(0u, 3u, 2u, 0u), GE_OP(0u, 0u, 1u, 0u), GE_OP(0u, 0u, 2u, 0u), GE_OP(GE_OP_JUMP, 8u, 1u, 0u),
    GE_OP(GE_OP_JUMPI, 10u, 2u, 0u),
    // 0x58 PC MSIZE GAS JUMPDEST TLOAD TSTORE MCOPY PUSH0
    GE_OP(GE_OP_ENV, 2u, 0u, 1u), GE_OP(GE_OP_ENV, 2u, 0u, 1u), GE_OP(GE_OP_ENV, 2u, 0u, 1u),
    GE_OP(GE_OP_JUMPDEST, 1u, 0u, 0u), GE_OP(0u, 100u, 1u, 0u), GE_OP(0u, 100u, 2u, 0u), GE_OP(0u, 3u, 3u, 0u),
    GE_OP(GE_OP_PUSH, 2u, 0u, 1u),
    // 0x60 PUSH1..PUSH32
    GE_OPX8(GE_OP_PUSH, 3u, 0u, 0u, 1u), GE_OPX8(GE_OP_PUSH, 3u, 0u, 0u, 1u),
    GE_OPX8(GE_OP_PUSH, 3u, 0u, 0u, 1u), GE_OPX8(GE_OP_PUSH, 3u, 0u, 0u, 1u),
    // 0x80 DUP1..DUP16
    GE_OPX8(GE_OP_DUP, 3u, 1u, 1u, 1u), GE_OPX8(GE_OP_DUP, 3u, 9u, 1u, 1u),
    // 0x90 SWAP1..SWAP16
    GE_OPX8(GE_OP_SWAP, 3u, 2u, 1u, 0u), GE_OPX8(GE_OP_SWAP, 3u, 10u, 1u, 0u),
    // 0xa0 LOG0..LOG4
    GE_OP(0u, 0u, 2u, 0u), GE_OP(0u, 0u, 3u, 0u), GE_OP(0u, 0u, 4u, 0u), GE_OP(0u, 0u, 5u, 0u),
    GE_OP(0u, 0u, 6u, 0u), 0u, 0u, 0u, GE_OP0X8,
    GE_OP0X8, GE_OP0X8, GE_OP0X8, GE_OP0X8, GE_OP0X8, GE_OP0X8, GE_OP0X8, GE_OP0X8,
    // 0xf0 CREATE CALL CALLCODE RETURN DELEGATECALL CREATE2
    GE_OP(0u, 0u, 3u, 0u), GE_OP(0u, 0u, 7u, 0u), GE_OP(0u, 0u, 7u, 0u), GE_OP(0u, 0u, 2u, 0u),
    GE_OP(0u, 0u, 6u, 0u), GE_OP(0u, 0u, 4u, 0u), 0u, 0u,
    // 0xf8 STATICCALL REVERT INVALID SELFDESTRUCT
    0u, 0u, GE_OP(0u, 0u, 6u, 0u), 0u, 0u, GE_OP(0u, 0u, 2u, 0u), 0u, GE_OP(0u, 0u, 1u, 0u),
};

// ------------------------------------------------------------ machine state
#define GE_FR_STATIC 1u  // no state changes allowed
#define GE_FR_CREATE 2u  // init code: the output becomes the code of the account
#define GE_FR_PRE 4u     // a precompile runs instead of code; code_id is its number, pc its position
#define GE_FR_DONE 8u    // the outermost frame has ended

#define GE_STACK_MAX 1024u
#define GE_DEPTH_MAX 1024u

// Registers of the running frame. The fast loop keeps them in local variables.
struct VmRegs {
    U256 top;      // top of the stack, meaningless when sp is 0
    uint pc;
    uint sp;       // stack entries of this frame
    uint gas;
    uint msize;    // bytes, a multiple of 32
    int left;      // work units left in this dispatch: one per opcode, more for long operations
    int from;      // `left` at the last call of vm_count
    uint extra;    // work units taken from `left` since then that were not opcodes
    uint halt;     // GE_ST_* when the frame has ended, else 0
    uint op;       // last opcode of the slow path
    uint out_at;   // output of the ended frame: lane address and length
    uint out_len;
};

struct VmFrame {
    CodeView code;
    U256 value;     // CALLVALUE
    Addr address;   // ADDRESS
    Addr caller;    // CALLER
    uint self;      // overlay index of the executing account
    uint code_id;
    uint sbase;     // stack slot below the first entry
    uint slimit;    // largest sp
    uint mbase;     // lane address of memory byte 0
    uint data_at;   // calldata: byte offset in Gpu.data at depth 0, lane address in deeper frames
    uint data_len;
    uint ret_len;   // return data of the last call, at the top end of lane memory
    uint out_at;    // of the call in progress: where the output goes
    uint out_len;
    uint depth;
    uint flags;     // GE_FR_*
    uint mark;      // state mark to revert to
    uint code_mark;
};

// Everything a lane needs between two opcodes. Plain words, so a suspended lane can store it.
struct Vm {
    Lane L;
    TxRun t;
    VmFrame f;
    VmRegs r;
};

GE_FN Space stack_space(thread const Lane& L) { return Space{L.g->lane_stack, L.lane, L.p->stack_cap * 8u}; }
GE_FN uint lane_stack_words(constant Params& p) { return p.stack_cap * 8u; }

GE_FN void vm_halt(thread VmRegs& r, uint status) { r.halt = status; }

// ------------------------------------------------------------ gas and work
GE_FN bool vm_charge(thread VmRegs& r, ulong cost) {
    if (cost > ulong(r.gas)) {
        r.halt = GE_ST_OUT_OF_GAS;
        return false;
    }
    r.gas -= uint(cost);
    return true;
}
// Accounts for work that takes much longer than one simple opcode (about 64 lane cycles).
GE_FN void vm_spend(thread VmRegs& r, uint units) {
    r.left -= int(min(units, 0x1000000u));
    r.extra += units;
}
// Adds the opcodes since the last call to the statistics of the lane.
GE_FN void vm_count(thread Vm& v) {
    v.L.steps += uint(v.r.from - v.r.left) - v.r.extra;
    v.r.from = v.r.left;
    v.r.extra = 0u;
}

// ------------------------------------------------------------ operands
// Operand i, 0 is the top.
GE_FN U256 vm_arg(thread const Vm& v, uint i) {
    return i == 0u ? v.r.top : space_load(stack_space(v.L), (v.f.sbase + v.r.sp - i) * 8u);
}
// Replaces n >= 1 operands by one result.
GE_FN void vm_result(thread Vm& v, uint n, U256 value) {
    v.r.sp -= n - 1u;
    v.r.top = value;
}
// Removes n >= 1 operands.
GE_FN void vm_drop(thread Vm& v, uint n) {
    v.r.sp -= n;
    v.r.top = space_load(stack_space(v.L), (v.f.sbase + v.r.sp) * 8u);
}
GE_FN void vm_push(thread Vm& v, U256 value) {
    space_store(stack_space(v.L), (v.f.sbase + v.r.sp) * 8u, v.r.top);
    v.r.sp += 1u;
    v.r.top = value;
}

// ------------------------------------------------------------ memory size
// 2^21 words cost more than 2^32 gas, so no frame can pay for a range that ends above 64 MiB.
#define GE_MEM_MAX 0x3ffffffu

// End of a memory range rounded up to a chunk: 0 for an empty range, GE_NONE when it is unaffordable.
GE_FN uint vm_range(U256 off, U256 len) {
    uint n = u256_sat32(len);
    uint o = u256_sat32(off);
    if (n == 0u) return 0u;
    if (n > GE_MEM_MAX || o > GE_MEM_MAX) return GE_NONE;
    return mem_round(o + n);
}
GE_FN ulong mem_cost(uint words) { return ulong(words) * 3ul + ((ulong(words) * words) >> 9); }

// Pays for memory up to `end` and clears it. False: the frame halted or the lane faulted.
GE_SLOW bool vm_grow(thread Vm& v, uint end) {
    if (end <= v.r.msize) return true;
    if (end > GE_MEM_MAX) {
        vm_halt(v.r, GE_ST_OUT_OF_GAS);
        return false;
    }
    if (!vm_charge(v.r, mem_cost(end >> 5) - mem_cost(v.r.msize >> 5))) return false;
    if (v.f.mbase + end + mem_round(v.f.ret_len) > mem_limit(*v.L.p)) {
        lane_fault(v.L, GE_ST_RETRY_MEMORY, v.f.mbase + end);
        return false;
    }
    mem_zero(mem_space(v.L), v.f.mbase + v.r.msize, v.f.mbase + end);
    vm_spend(v.r, (end - v.r.msize) >> 8);
    v.r.msize = end;
    return true;
}

// ------------------------------------------------------------ frames
// The record of a frame that waits for a call: its VmFrame and the registers it resumes with.
struct VmSaved { VmFrame f; uint pc; uint sp; uint gas; uint msize; };

constant uint GE_FRAME_WORDS = (sizeof(VmSaved) / 4u + 7u) & ~7u;
GE_FN uint lane_frame_words(constant Params& p) { return p.frame_cap * GE_FRAME_WORDS; }

template <typename T>
GE_FN void words_store(Space s, uint at, thread const T& value) {
    thread const uint* w = (thread const uint*)&value;
    for (uint i = 0; i < sizeof(T) / 4u; ++i) s.base[lane_ix(s.lane, s.cap, at + i)] = w[i];
}
template <typename T>
GE_FN void words_load(Space s, uint at, thread T& value) {
    thread uint* w = (thread uint*)&value;
    for (uint i = 0; i < sizeof(T) / 4u; ++i) w[i] = s.base[lane_ix(s.lane, s.cap, at + i)];
}
GE_FN Space frame_space(thread const Lane& L) { return Space{L.g->lane_frames, L.lane, lane_frame_words(*L.p)}; }

// Stores the running frame. False: no room, the lane faulted.
GE_SLOW bool frame_store(thread Vm& v) {
    if (v.f.depth >= v.L.p->frame_cap) {
        lane_fault(v.L, GE_ST_RETRY_FRAMES, v.f.depth);
        return false;
    }
    VmSaved s;
    s.f = v.f;
    s.pc = v.r.pc;
    s.sp = v.r.sp;
    s.gas = v.r.gas;
    s.msize = v.r.msize;
    words_store(frame_space(v.L), v.f.depth * GE_FRAME_WORDS, s);
    return true;
}
GE_SLOW void frame_restore(thread Vm& v, uint depth) {
    VmSaved s;
    words_load(frame_space(v.L), depth * GE_FRAME_WORDS, s);
    v.f = s.f;
    v.r.pc = s.pc;
    v.r.sp = s.sp;
    v.r.gas = s.gas;
    v.r.msize = s.msize;
}
#endif
