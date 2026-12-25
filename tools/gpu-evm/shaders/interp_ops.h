// Opcodes of the slow path that stay inside their frame: arithmetic with long run time, hashing,
// memory, code and calldata copies, environment, account queries, storage and logs.
//
// Every function runs one opcode whose operand count and static gas are already checked and paid.
// It either changes the machine, sets r.halt, or leaves a lane fault behind.
#ifndef GE_INTERP_OPS_H
#define GE_INTERP_OPS_H
#include "interp_frame.h"

GE_FN bool vm_static(thread Vm& v) {
    if ((v.f.flags & GE_FR_STATIC) == 0u) return false;
    vm_halt(v.r, GE_ST_STATIC_WRITE);
    return true;
}

// ------------------------------------------------------------ arithmetic
GE_SLOW U256 math_divide(uint op, U256 a, U256 b) {
    bool sign = op == 0x05u || op == 0x07u;
    bool rest = op >= 0x06u;
    if (u256_is_zero(b)) return b;
    bool flip = sign && (rest ? u256_negative(a) : u256_negative(a) != u256_negative(b));
    if (sign) {
        a = u256_abs(a);
        b = u256_abs(b);
    }
    U256Div d = u256_divmod(a, b);
    U256 r = rest ? d.r : d.q;
    return flip ? u256_neg(r) : r;
}
GE_SLOW U256 math_modular(uint op, U256 a, U256 b, U256 n) {
    return op == 0x08u ? u256_addmod(a, b, n) : u256_mulmod(a, b, n);
}
GE_SLOW void op_exp(thread Vm& v) {
    U256 exponent = vm_arg(v, 1);
    uint bits = u256_bits(exponent);
    if (!vm_charge(v.r, 50u * ((bits + 7u) >> 3))) return;
    vm_spend(v.r, bits * 8u);
    vm_result(v, 2, u256_exp(v.r.top, exponent));
}
GE_FN void op_math(thread Vm& v, uint op) {
    if (op < 0x08u) vm_result(v, 2, math_divide(op, v.r.top, vm_arg(v, 1)));
    else if (op < 0x0au) vm_result(v, 3, math_modular(op, v.r.top, vm_arg(v, 1), vm_arg(v, 2)));
    else if (op == 0x0au) op_exp(v);
    else v.r.top = u256_clz(v.r.top);
}

// ------------------------------------------------------------ memory and copies
GE_FN Bytes vm_calldata(thread const Vm& v) {
    if (v.f.depth == 0u) return bytes_arena(v.L.g->data, v.f.data_at, v.f.data_len);
    return bytes_lane(mem_space(v.L), v.f.data_at, v.f.data_len);
}
GE_FN Bytes vm_returned(thread const Vm& v) {
    uint at = mem_limit(*v.L.p) - mem_round(v.f.ret_len);
    return bytes_lane(mem_space(v.L), at, v.f.ret_len);
}
GE_FN Bytes vm_codebytes(CodeView c) { return bytes_arena(c.words, 0u, c.len); }

// Pays for a memory range and for `rate` gas per word of it.
GE_FN bool vm_memory(thread Vm& v, U256 off, U256 len, uint rate) {
    uint end = vm_range(off, len);
    if (end == GE_NONE) {
        vm_halt(v.r, GE_ST_OUT_OF_GAS);
        return false;
    }
    uint words = (u256_sat32(len) + 31u) >> 5;
    vm_spend(v.r, words >> 2);
    return vm_charge(v.r, end == 0u ? 0u : words * rate) && vm_grow(v, end);
}
GE_SLOW void op_mload(thread Vm& v) {
    if (!vm_memory(v, v.r.top, u256_u32(32u), 0u)) return;
    v.r.top = mem_read(mem_space(v.L), v.f.mbase + v.r.top.l[0]);
}
GE_SLOW void op_mstore(thread Vm& v) {
    if (!vm_memory(v, v.r.top, u256_u32(32u), 0u)) return;
    mem_write(mem_space(v.L), v.f.mbase + v.r.top.l[0], vm_arg(v, 1));
    vm_drop(v, 2);
}
GE_SLOW void op_mstore8(thread Vm& v) {
    if (!vm_memory(v, v.r.top, u256_one(), 0u)) return;
    mem_byte(mem_space(v.L), v.f.mbase + v.r.top.l[0], vm_arg(v, 1).l[0]);
    vm_drop(v, 2);
}
// CALLDATACOPY, CODECOPY, EXTCODECOPY and RETURNDATACOPY. The operands are the last three of `need`.
GE_SLOW void vm_copy(thread Vm& v, Bytes src, uint need) {
    U256 dst = vm_arg(v, need - 3u);
    U256 off = vm_arg(v, need - 2u);
    U256 len = vm_arg(v, need - 1u);
    if (!vm_memory(v, dst, len, 3u)) return;
    mem_copy(mem_space(v.L), v.f.mbase + dst.l[0], src, u256_sat32(off), len.l[0]);
    vm_drop(v, need);
}
GE_SLOW void op_returndatacopy(thread Vm& v) {
    uint off = u256_sat32(vm_arg(v, 1));
    uint len = u256_sat32(vm_arg(v, 2));
    if (off > v.f.ret_len || len > v.f.ret_len - off) {
        vm_halt(v.r, GE_ST_RETURNDATA_OOB);
        return;
    }
    // Growing the memory can move into the return data; vm_grow faults the lane in that case.
    vm_copy(v, vm_returned(v), 3u);
}
GE_SLOW void op_mcopy(thread Vm& v) {
    U256 dst = v.r.top;
    U256 src = vm_arg(v, 1);
    U256 len = vm_arg(v, 2);
    U256 high = u256_lt(dst, src) ? src : dst;
    if (!vm_memory(v, high, len, 3u)) return;
    if (len.l[0] != 0u) mem_move(mem_space(v.L), v.f.mbase + dst.l[0], v.f.mbase + src.l[0], len.l[0]);
    vm_drop(v, 3);
}
GE_SLOW void op_keccak(thread Vm& v) {
    U256 off = v.r.top;
    U256 len = vm_arg(v, 1);
    if (!vm_memory(v, off, len, 6u)) return;
    vm_spend(v.r, 100u + len.l[0]);
    vm_result(v, 2, mem_keccak(mem_space(v.L), v.f.mbase + off.l[0], len.l[0]));
}

// ------------------------------------------------------------ environment
GE_FN U256 u256_pair(constant uint* w) { return u256_u64(ge_join(w[1], w[0])); }
GE_FN U256 u256_quad(constant uint* w) {
    U256 r = u256_zero();
    GE_UNROLL for (uint i = 0; i < 4u; ++i) r.l[i] = w[i];
    return r;
}
GE_FN U256 vm_blockhash(thread Vm& v, U256 number) {
    constant Params& p = *v.L.p;
    ulong now = ge_join(p.number[1], p.number[0]);
    ulong n = ge_join(number.l[1], number.l[0]);
    uint high = 0;
    GE_UNROLL for (uint i = 2; i < 8u; ++i) high |= number.l[i];
    if (high != 0u || n >= now || now - n > 256ul) return u256_zero();
    return v.L.g->blockhashes[uint(n) & 255u];
}
GE_SLOW void op_env(thread Vm& v, uint op) {
    constant Params& p = *v.L.p;
    U256 x = u256_zero();
    switch (op) {
        case 0x30u: x = u256_addr(v.f.address); break;
        case 0x32u: x = u256_addr(v.L.g->txs[v.t.tx].from); break;
        case 0x33u: x = u256_addr(v.f.caller); break;
        case 0x34u: x = v.f.value; break;
        case 0x36u: x = u256_u32(v.f.data_len); break;
        case 0x38u: x = u256_u32(v.f.code.len); break;
        case 0x3au: x = v.t.price; break;
        case 0x3du: x = u256_u32(v.f.ret_len); break;
        case 0x41u: x = u256_addr(p.coinbase); break;
        case 0x42u: x = u256_pair(p.timestamp); break;
        case 0x43u: x = u256_pair(p.number); break;
        case 0x44u: x = p.prevrandao; break;
        case 0x45u: x = u256_pair(p.block_gas); break;
        case 0x46u: x = u256_pair(p.chain_id); break;
        case 0x47u: x = acct_balance(v.L, v.f.self); break;
        case 0x48u: x = u256_quad(p.base_fee); break;
        case 0x4au: x = u256_quad(p.blob_fee); break;
        case 0x58u: x = u256_u32(v.r.pc - 1u); break;
        case 0x59u: x = u256_u32(v.r.msize); break;
        default: x = u256_u32(v.r.gas); break;  // 0x5a
    }
    vm_push(v, x);
}

// ------------------------------------------------------------ other accounts
// EIP-2929 access of an account. Returns the overlay index, GE_NONE after a halt or a fault.
GE_SLOW uint vm_touch(thread Vm& v, U256 word) {
    bool cold = false;
    uint a = acct_warm(v.L, addr_u256(word), cold);
    if (v.L.fault != 0u || !vm_charge(v.r, cold ? 2600u : 100u)) return GE_NONE;
    return a;
}
GE_SLOW void op_account(thread Vm& v, uint op) {
    uint a = vm_touch(v, v.r.top);
    if (a == GE_NONE) return;
    if (op == 0x31u) {
        v.r.top = acct_balance(v.L, a);
        return;
    }
    uint code = acct_code(v.L, a);
    if (op == 0x3bu) v.r.top = u256_u32(code_view(v.L, code).len);
    else if (op == 0x3cu) vm_copy(v, vm_codebytes(code_view(v.L, code)), 4u);
    else v.r.top = code == 0u && acct_empty(v.L, a) ? u256_zero() : code_hash(v.L, code);
}

// ------------------------------------------------------------ storage
GE_SLOW void op_sload(thread Vm& v) {
    bool cold = false;
    uint s = slot_warm(v.L, v.f.self, v.r.top, cold);
    if (v.L.fault != 0u || !vm_charge(v.r, cold ? 2100u : 100u)) return;
    v.r.top = slot_value(v.L, s);
}
// EIP-2200 with the prices of EIP-2929 and the refunds of EIP-3529.
GE_SLOW void op_sstore(thread Vm& v) {
    if (v.r.gas <= 2300u) {
        vm_halt(v.r, GE_ST_OUT_OF_GAS);
        return;
    }
    if (vm_static(v)) return;
    bool cold = false;
    uint s = slot_warm(v.L, v.f.self, v.r.top, cold);
    if (v.L.fault != 0u) return;
    U256 next = vm_arg(v, 1);
    U256 now = slot_value(v.L, s);
    U256 old = slot_original(v.L, s);
    bool same = u256_eq(now, next);
    bool unset = u256_is_zero(old);
    uint cost = same || !u256_eq(old, now) ? 100u : (unset ? 20000u : 2900u);
    if (!vm_charge(v.r, cost + (cold ? 2100u : 0u))) return;
    if (!same) {
        int back = 0;
        if (!unset && u256_is_zero(next)) back += 4800;
        if (!unset && u256_is_zero(now)) back -= 4800;
        if (u256_eq(old, next)) back += unset ? 19900 : 2800;
        v.L.refund += back;
        slot_write(v.L, s, next);
        if (v.L.fault != 0u) return;
    }
    vm_drop(v, 2);
}
GE_SLOW void op_transient(thread Vm& v, bool write) {
    if (!write) {
        v.r.top = tload(v.L, v.f.self, v.r.top);
        return;
    }
    if (vm_static(v)) return;
    tstore(v.L, v.f.self, v.r.top, vm_arg(v, 1));
    vm_drop(v, 2);
}

// ------------------------------------------------------------ logs
GE_SLOW void op_log(thread Vm& v, uint topics) {
    U256 off = v.r.top;
    U256 len = vm_arg(v, 1);
    if (vm_static(v)) return;
    if (!vm_charge(v.r, 375u * (topics + 1u) + 8ul * min(u256_sat32(len), GE_MEM_MAX + 1u))) return;
    if (!vm_memory(v, off, len, 0u)) return;
    uint size = len.l[0];
    uint log = log_begin(v.L, v.f.address, topics, size);
    if (v.L.fault != 0u) return;
    for (uint i = 0; i < topics; ++i) log_topic(v.L, log, i, vm_arg(v, 2u + i));
    Space m = mem_space(v.L);
    uint at = v.f.mbase + off.l[0];
    for (uint i = 0; i * 4u < size; ++i) log_word(v.L, log, i, mem_wire_to(m, at + i * 4u, at + size));
    vm_drop(v, 2u + topics);
}
#endif
