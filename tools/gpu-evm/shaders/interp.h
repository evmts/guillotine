// The EVM interpreter.
//
// vm_fast runs cheap opcodes with all registers in local variables. It stops in front of every
// opcode it cannot finish: a slow opcode, a failed check, memory growth, an invalid jump. vm_slow
// then runs exactly one opcode with all checks and raises the halt. Lanes of a SIMD group leave
// vm_fast one by one and wait for each other, so hashes, storage and calls run together.
#ifndef GE_INTERP_H
#define GE_INTERP_H
#include "interp_call.h"

// ------------------------------------------------------------ fast loop
GE_FN bool code_dest(CodeView c, uint to) {
    return to < c.len && ((c.jumpdests[to >> 5] >> (to & 31u)) & 1u) != 0u;
}
GE_FN U256 alu(uint op, U256 a, U256 b) {
    switch (op) {
        case 0x01u: return u256_add(a, b);
        case 0x03u: return u256_sub(a, b);
        case 0x10u: return u256_u32(u256_lt(a, b) ? 1u : 0u);
        case 0x11u: return u256_u32(u256_lt(b, a) ? 1u : 0u);
        case 0x12u: return u256_u32(u256_slt(a, b) ? 1u : 0u);
        case 0x13u: return u256_u32(u256_slt(b, a) ? 1u : 0u);
        case 0x14u: return u256_u32(u256_eq(a, b) ? 1u : 0u);
        case 0x16u: return u256_and(a, b);
        case 0x17u: return u256_or(a, b);
        default: return u256_xor(a, b);
    }
}
GE_FN U256 alu_shift(uint op, U256 a, U256 b) {
    if (op == 0x1bu) return u256_shl(a, b);
    return op == 0x1cu ? u256_shr(a, b) : u256_sar(a, b);
}

#define VM_AT(i) ((base + (i)) * 8u)
GE_FN void vm_fast(thread Vm& v) {
    U256 top = v.r.top;
    uint pc = v.r.pc;
    uint sp = v.r.sp;
    uint gas = v.r.gas;
    int left = v.r.left;
    const uint msize = v.r.msize;
    const uint base = v.f.sbase;
    const uint limit = v.f.slimit;
    const uint chunk = v.f.mbase >> 5;
    const CodeView code = v.f.code;
    const Space st = stack_space(v.L);
    const Space mem = mem_space(v.L);
    const Bytes data = vm_calldata(v);
    bool stop = false;
    while (!stop && pc < code.len) {
        uint2 w = uint2(*(device const packed_uint2*)(code.words + (pc >> 2)));
        uint s = (pc & 3u) * 8u;
        uint op = (w.x >> s) & 0xffu;
        uint info = GE_OPS[op];
        uint kind = (info >> 16) & 31u;
        uint cost = info & 0xffu;
        bool bad = (kind == 0u) | (gas < cost) | (sp < ((info >> 8) & 31u)) | (sp + ((info >> 13) & 1u) > limit);
        if (bad | (left <= 0)) break;
        gas -= cost;
        left -= 1;
        pc += 1u;
        switch (kind) {
            case GE_OP_PUSH: {
                uint n = op - 0x5fu;
                space_store(st, VM_AT(sp), top);
                sp += 1u;
                if (n <= 4u) {
                    uint x = bswap32(uint(ge_join(w.y, w.x) >> (s + 8u)));
                    top = u256_u32(n == 0u ? 0u : x >> (32u - 8u * n));
                } else {
                    top = u256_shr_bits(arena_read(code.words, pc), 256u - 8u * n);
                }
                pc += n;
                break;
            }
            case GE_OP_DUP: {
                uint n = op - 0x80u;
                U256 x = top;
                if (n != 0u) x = space_load(st, VM_AT(sp - n));
                space_store(st, VM_AT(sp), top);
                sp += 1u;
                top = x;
                break;
            }
            case GE_OP_SWAP: {
                uint at = VM_AT(sp - (op - 0x8fu));
                U256 x = space_load(st, at);
                space_store(st, at, top);
                top = x;
                break;
            }
            case GE_OP_ALU: {
                sp -= 1u;
                top = alu(op, top, space_load(st, VM_AT(sp)));
                break;
            }
            case GE_OP_TEST: {
                if (op == 0x15u) top = u256_u32(u256_is_zero(top) ? 1u : 0u);
                else top = u256_not(top);
                break;
            }
            case GE_OP_POP: {
                sp -= 1u;
                top = space_load(st, VM_AT(sp));
                break;
            }
            case GE_OP_JUMPDEST: break;
            case GE_OP_JUMP: {
                uint to = u256_sat32(top);
                if (code_dest(code, to)) {
                    sp -= 1u;
                    top = space_load(st, VM_AT(sp));
                    pc = to;
                } else {
                    stop = true;
                }
                break;
            }
            case GE_OP_JUMPI: {
                uint to = u256_sat32(top);
                bool taken = !u256_is_zero(space_load(st, VM_AT(sp - 1u)));
                if (!taken || code_dest(code, to)) {
                    sp -= 2u;
                    top = space_load(st, VM_AT(sp));
                    pc = taken ? to : pc;
                } else {
                    stop = true;
                }
                break;
            }
            case GE_OP_MLOAD: {
                uint at = u256_sat32(top);
                if ((at & 31u) == 0u && at < msize) top = mem_chunk(mem, chunk + (at >> 5));
                else stop = true;
                break;
            }
            case GE_OP_MSTORE: {
                uint at = u256_sat32(top);
                if ((at & 31u) == 0u && at < msize) {
                    mem_put(mem, chunk + (at >> 5), space_load(st, VM_AT(sp - 1u)));
                    sp -= 2u;
                    top = space_load(st, VM_AT(sp));
                } else {
                    stop = true;
                }
                break;
            }
            case GE_OP_SHIFT: {
                sp -= 1u;
                top = alu_shift(op, top, space_load(st, VM_AT(sp)));
                break;
            }
            case GE_OP_MUL: {
                sp -= 1u;
                top = u256_mul(top, space_load(st, VM_AT(sp)));
                break;
            }
            case GE_OP_ENV: {
                U256 x;
                if (op == 0x33u || op == 0x30u) x = u256_addr(op == 0x33u ? v.f.caller : v.f.address);
                else if (op == 0x34u) x = v.f.value;
                else {
                    uint n = gas;
                    n = op == 0x59u ? msize : n;
                    n = op == 0x58u ? pc - 1u : n;
                    n = op == 0x3du ? v.f.ret_len : n;
                    n = op == 0x38u ? code.len : n;
                    n = op == 0x36u ? data.len : n;
                    x = u256_u32(n);
                }
                space_store(st, VM_AT(sp), top);
                sp += 1u;
                top = x;
                break;
            }
            case GE_OP_DATA: {
                top = bytes_read(data, u256_sat32(top));
                break;
            }
            default: {
                sp -= 1u;
                U256 x = space_load(st, VM_AT(sp));
                top = op == 0x0bu ? u256_signextend(top, x) : u256_byte(top, x);
                break;
            }
        }
        if (stop) {
            // The opcode did not run. The slow path repeats it.
            pc -= 1u;
            gas += cost;
            left += 1;
        }
    }
    v.r.top = top;
    v.r.pc = pc;
    v.r.sp = sp;
    v.r.gas = gas;
    v.r.left = left;
}
#undef VM_AT

// ------------------------------------------------------------ slow path
GE_SLOW void op_jump(thread Vm& v, bool conditional) {
    if (conditional && u256_is_zero(vm_arg(v, 1))) {
        vm_drop(v, 2);
        return;
    }
    uint to = u256_sat32(v.r.top);
    if (!code_dest(v.f.code, to)) {
        vm_halt(v.r, GE_ST_INVALID_JUMP);
        return;
    }
    vm_drop(v, conditional ? 2u : 1u);
    v.r.pc = to;
}
// Checks and pays for the next opcode. Returns its number, or raises the halt.
GE_FN uint vm_fetch(thread Vm& v) {
    uint pc = v.r.pc;
    uint op = pc < v.f.code.len ? (v.f.code.words[pc >> 2] >> ((pc & 3u) * 8u)) & 0xffu : 0u;
    uint info = GE_OPS[op];
    uint sp = v.r.sp;
    v.r.op = op;
    bool unknown = info == 0u || (op == 0x1eu && GE_FORK < GE_FORK_OSAKA);
    if (unknown) vm_halt(v.r, GE_ST_INVALID_OPCODE);
    else if (sp < ((info >> 8) & 31u)) vm_halt(v.r, GE_ST_STACK_UNDERFLOW);
    else if (sp + ((info >> 13) & 1u) > v.f.slimit) {
        if (v.f.slimit < GE_STACK_MAX) lane_fault(v.L, GE_ST_RETRY_STACK, v.f.sbase + sp);
        else vm_halt(v.r, GE_ST_STACK_OVERFLOW);
    } else if (v.r.gas < (info & 0xffu)) vm_halt(v.r, GE_ST_OUT_OF_GAS);
    else v.r.gas -= info & 0xffu;
    v.r.pc = pc + 1u;
    v.r.left -= 1;
    return op;
}
// Runs one opcode of any kind that vm_fast left behind.
GE_SLOW void vm_slow(thread Vm& v) {
    uint op = vm_fetch(v);
    if (v.r.halt != 0u || v.L.fault != 0u) return;
    switch (op) {
        case 0x00u: vm_halt(v.r, GE_ST_SUCCESS); break;
        case 0x04u: case 0x05u: case 0x06u: case 0x07u:
        case 0x08u: case 0x09u: case 0x0au: case 0x1eu: op_math(v, op); break;
        case 0x20u: op_keccak(v); break;
        case 0x31u: case 0x3bu: case 0x3cu: case 0x3fu: op_account(v, op); break;
        case 0x35u: v.r.top = bytes_read(vm_calldata(v), u256_sat32(v.r.top)); break;
        case 0x37u: vm_copy(v, vm_calldata(v), 3u); break;
        case 0x39u: vm_copy(v, vm_codebytes(v.f.code), 3u); break;
        case 0x3eu: op_returndatacopy(v); break;
        case 0x40u: v.r.top = vm_blockhash(v, v.r.top); break;
        case 0x49u: v.r.top = u256_zero(); break;  // BLOBHASH: blob transactions are refused
        case 0x51u: op_mload(v); break;
        case 0x52u: op_mstore(v); break;
        case 0x53u: op_mstore8(v); break;
        case 0x54u: op_sload(v); break;
        case 0x55u: op_sstore(v); break;
        case 0x56u: op_jump(v, false); break;
        case 0x57u: op_jump(v, true); break;
        case 0x5cu: op_transient(v, false); break;
        case 0x5du: op_transient(v, true); break;
        case 0x5eu: op_mcopy(v); break;
        case 0xa0u: case 0xa1u: case 0xa2u: case 0xa3u: case 0xa4u: op_log(v, op - 0xa0u); break;
        case 0xf0u: op_create(v, false); break;
        case 0xf5u: op_create(v, true); break;
        case 0xf1u: case 0xf2u: case 0xf4u: case 0xfau: op_call(v, op); break;
        case 0xf3u: op_return(v, GE_ST_SUCCESS); break;
        case 0xfdu: op_return(v, GE_ST_REVERT); break;
        case 0xffu: op_selfdestruct(v); break;
        default: op_env(v, op); break;
    }
}

// ------------------------------------------------------------ machine
// Runs until the outermost frame ends, the lane faults or the budget is used up.
GE_FN void vm_run(thread Vm& v) {
    while (v.L.fault == 0u && (v.f.flags & GE_FR_DONE) == 0u) {
        if (v.r.halt == 0u) {
            if (v.r.left <= 0) return;
            if ((v.f.flags & GE_FR_PRE) != 0u) {
                vm_precompile_step(v);
            } else {
                vm_fast(v);
                if (v.r.left > 0) vm_slow(v);
            }
        }
        if (v.r.halt != 0u && v.L.fault == 0u) frame_exit(v);
    }
}
#endif
