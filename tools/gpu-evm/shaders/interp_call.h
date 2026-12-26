// Frames that start and end: calls, creations, precompiles, self-destruction, and the outermost
// frame of a transaction.
#ifndef GE_INTERP_CALL_H
#define GE_INTERP_CALL_H
#include "interp_ops.h"
#include "precompile.h"

#define GE_CODE_MAX 24576u  // EIP-170
#define GE_CALL_STIPEND 2300u

// ------------------------------------------------------------ start of a frame
// Number of the active precompile at this address, 0 for any other address.
GE_FN uint vm_precompile(Addr a) {
    uint high = a.w[1] | a.w[2] | a.w[3] | a.w[4];
    return high == 0u && precompile_active(a.w[0]) ? a.w[0] : 0u;
}
// Resets the registers for `code` or a precompile. The caller has set the context of the frame.
GE_FN void frame_open(thread Vm& v, uint code, uint precompile) {
    v.r.pc = 0u;
    v.r.sp = 0u;
    v.r.msize = 0u;
    v.r.halt = 0u;
    v.r.out_at = 0u;
    v.r.out_len = 0u;
    v.f.ret_len = 0u;
    uint cap = v.L.p->stack_cap;
    v.f.slimit = cap > v.f.sbase + 1u ? min(cap - 1u - v.f.sbase, GE_STACK_MAX) : 0u;
    if (precompile != 0u) {
        v.f.flags |= GE_FR_PRE;
        v.f.code_id = precompile;
        return;
    }
    v.f.code_id = code;
    v.f.code = code_view(v.L, code);
    if (v.f.code.len == 0u) v.r.halt = GE_ST_SUCCESS;
}
// Turns v.f into a child of the stored frame. Its stack and memory follow those of the parent.
GE_FN void frame_nest(thread Vm& v, uint gas, uint flags) {
    v.f.depth += 1u;
    v.f.sbase += v.r.sp + 1u;
    v.f.mbase += v.r.msize;
    v.f.flags = flags;
    v.r.gas = gas;
}
// The caller has checked the balance of `from`. False: the sum exceeds 256 bits, nothing changed.
GE_FN bool vm_transfer(thread Lane& L, uint from, uint to, U256 value) {
    if (from == to || u256_is_zero(value)) return true;
    return acct_credit(L, to, value) && acct_debit(L, from, value);
}

// ------------------------------------------------------------ CALL CALLCODE DELEGATECALL STATICCALL
struct VmCall { U256 value; Addr to; uint account; uint code; uint gas; uint in_at; uint in_len; bool pays; };

// Pops the operands and pays. False: the frame halted or the lane faulted.
GE_SLOW bool call_prepare(thread Vm& v, uint op, thread VmCall& c) {
    bool valued = op < 0xf4u;
    uint at = valued ? 3u : 2u;
    U256 want = v.r.top;
    U256 to = vm_arg(v, 1);
    c.value = valued ? vm_arg(v, 2) : u256_zero();
    c.pays = !u256_is_zero(c.value);
    if (c.pays && op == 0xf1u && vm_static(v)) return false;
    U256 in_off = vm_arg(v, at);
    U256 in_len = vm_arg(v, at + 1u);
    U256 out_off = vm_arg(v, at + 2u);
    U256 out_len = vm_arg(v, at + 3u);
    if (!vm_grow(v, max(vm_range(in_off, in_len), vm_range(out_off, out_len)))) return false;
    c.account = vm_touch(v, to);
    if (c.account == GE_NONE) return false;
    c.code = acct_code(v.L, c.account);
    if (code_delegates(v.L, c.code)) {
        lane_fault(v.L, GE_ST_UNSUPPORTED_DELEGATION, op);
        return false;
    }
    uint extra = c.pays ? 9000u : 0u;
    if (c.pays && op == 0xf1u && c.code == 0u && acct_empty(v.L, c.account)) extra += 25000u;
    if (!vm_charge(v.r, extra)) return false;
    c.gas = min(u256_sat32(want), v.r.gas - v.r.gas / 64u);
    v.r.gas -= c.gas;
    c.gas += c.pays ? GE_CALL_STIPEND : 0u;
    c.to = addr_u256(to);
    c.in_at = v.f.mbase + in_off.l[0];
    c.in_len = in_len.l[0];
    v.f.out_at = v.f.mbase + out_off.l[0];
    v.f.out_len = out_len.l[0];
    v.f.ret_len = 0u;
    return v.L.fault == 0u;
}
GE_SLOW void op_call(thread Vm& v, uint op) {
    VmCall c;
    if (!call_prepare(v, op, c)) return;
    uint need = op < 0xf4u ? 7u : 6u;
    uint precompile = vm_precompile(c.to);
    bool poor = c.pays && !acct_covers(v.L, v.f.self, c.value);
    bool refused = v.f.depth >= GE_DEPTH_MAX || poor;
    if (refused || (c.code == 0u && precompile == 0u)) {
        // Nothing runs: a refused call, or a transfer to an account without code.
        bool moved = refused || op != 0xf1u || vm_transfer(v.L, v.f.self, c.account, c.value);
        v.r.gas += moved ? c.gas : 0u;
        vm_result(v, need, u256_u32(refused || !moved ? 0u : 1u));
        return;
    }
    v.r.sp -= need;
    if (!frame_store(v)) return;
    uint flags = (v.f.flags & GE_FR_STATIC) | (op == 0xfau ? GE_FR_STATIC : 0u);
    v.f.data_at = c.in_at;
    v.f.data_len = c.in_len;
    frame_nest(v, c.gas, flags);
    v.f.mark = state_mark(v.L);
    v.f.code_mark = code_mark(v.L);
    bool moved = op != 0xf1u || vm_transfer(v.L, v.f.self, c.account, c.value);
    if (op != 0xf4u) {
        v.f.caller = v.f.address;
        v.f.value = c.value;
    }
    if (op == 0xf1u || op == 0xfau) {
        v.f.self = c.account;
        v.f.address = c.to;
    }
    frame_open(v, c.code, precompile);
    if (!moved) vm_halt(v.r, GE_ST_CALL_BALANCE);
}

// ------------------------------------------------------------ CREATE CREATE2
GE_SLOW Addr create_address(Addr creator, ulong nonce) { return addr_create(creator, nonce); }
GE_SLOW Addr create2_address(Addr creator, U256 salt, U256 hash) { return addr_create2(creator, salt, hash); }
// EIP-684 and EIP-7610.
GE_FN bool address_taken(thread Lane& L, uint a) {
    return acct_nonce(L, a) != 0ul || acct_code(L, a) != 0u || acct_has_storage(L, a);
}
// Copies lane memory into new lane code.
GE_SLOW uint code_from_memory(thread Vm& v, uint at, uint len, bool hash) {
    if (len == 0u) return 0u;
    uint code = code_begin(v.L, len);
    if (v.L.fault != 0u) return 0u;
    Space m = mem_space(v.L);
    for (uint i = 0; i * 4u < len; ++i) code_word(v.L, code, i, mem_wire_to(m, at + i * 4u, at + len));
    code_finish(v.L, code, hash);
    vm_spend(v.r, len);
    return code;
}
// The new account starts with nonce 1 and receives the value.
GE_FN bool create_account(thread Vm& v, uint from, uint a, U256 value) {
    acct_mark_created(v.L, a);
    acct_set_nonce(v.L, a, 1ul);
    return vm_transfer(v.L, from, a, value);
}
GE_SLOW void op_create(thread Vm& v, bool salted) {
    U256 value = v.r.top;
    U256 off = vm_arg(v, 1);
    U256 len = vm_arg(v, 2);
    uint need = salted ? 4u : 3u;
    if (vm_static(v) || !vm_charge(v.r, 32000u)) return;
    if (!vm_memory(v, off, len, salted ? 8u : 2u)) return;
    if (len.l[0] > GE_INITCODE_MAX) {
        vm_halt(v.r, GE_ST_INITCODE_TOO_LARGE);
        return;
    }
    uint at = v.f.mbase + off.l[0];
    v.f.ret_len = 0u;
    v.f.out_len = 0u;  // a creation never writes to the memory of the caller
    ulong nonce = acct_nonce(v.L, v.f.self);
    bool poor = !acct_covers(v.L, v.f.self, value);
    if (v.f.depth >= GE_DEPTH_MAX || poor || nonce == ~0ul) {
        vm_result(v, need, u256_zero());
        return;
    }
    Addr to = salted ? create2_address(v.f.address, vm_arg(v, 3), mem_keccak(mem_space(v.L), at, len.l[0]))
                     : create_address(v.f.address, nonce);
    uint gas = v.r.gas - v.r.gas / 64u;
    v.r.gas -= gas;
    acct_set_nonce(v.L, v.f.self, nonce + 1ul);
    bool cold = false;
    uint a = acct_warm(v.L, to, cold);
    if (v.L.fault != 0u) return;
    if (address_taken(v.L, a)) {
        vm_result(v, need, u256_zero());  // the forwarded gas is lost
        return;
    }
    uint mark = code_mark(v.L);
    uint code = code_from_memory(v, at, len.l[0], false);
    if (v.L.fault != 0u) return;
    v.r.sp -= need;
    if (!frame_store(v)) return;
    frame_nest(v, gas, GE_FR_CREATE);
    v.f.mark = state_mark(v.L);
    v.f.code_mark = mark;
    bool moved = create_account(v, v.f.self, a, value);
    v.f.caller = v.f.address;
    v.f.value = value;
    v.f.self = a;
    v.f.address = to;
    v.f.data_len = 0u;
    frame_open(v, code, 0u);
    if (!moved) vm_halt(v.r, GE_ST_CALL_BALANCE);
}
// Installs the output of init code as code. Returns the final status of the frame.
GE_SLOW uint create_deposit(thread Vm& v) {
    uint n = v.r.out_len;
    if (n == 0u) return GE_ST_SUCCESS;
    if (n > GE_CODE_MAX) return GE_ST_CODE_TOO_LARGE;
    if ((mem_wire(mem_space(v.L), v.r.out_at) & 0xffu) == 0xefu) return GE_ST_CODE_PREFIX;
    if (!vm_charge(v.r, 200u * n)) return GE_ST_OUT_OF_GAS;
    code_release(v.L, v.f.code_mark);  // the init code has ended, its room is free
    uint code = code_from_memory(v, v.r.out_at, n, true);
    if (v.L.fault == 0u) acct_set_code(v.L, v.f.self, code);
    return GE_ST_SUCCESS;
}

// ------------------------------------------------------------ SELFDESTRUCT RETURN REVERT
GE_SLOW void op_selfdestruct(thread Vm& v) {
    if (vm_static(v)) return;
    bool cold = false;
    uint to = acct_warm(v.L, addr_u256(v.r.top), cold);
    if (v.L.fault != 0u) return;
    U256 balance = acct_balance(v.L, v.f.self);
    uint cost = 5000u + (cold ? 2600u : 0u);
    if (!u256_is_zero(balance) && acct_empty(v.L, to)) cost += 25000u;
    if (!vm_charge(v.r, cost)) return;
    // EIP-6780: only an account created in this transaction disappears, together with what it holds.
    bool gone = acct_created(v.L, v.f.self);
    if (!vm_transfer(v.L, v.f.self, to, balance)) {
        vm_halt(v.r, GE_ST_CALL_BALANCE);
        return;
    }
    if (gone && to == v.f.self) acct_debit(v.L, v.f.self, balance);
    if (gone) acct_destroy(v.L, v.f.self);
    vm_halt(v.r, GE_ST_SUCCESS);
}
GE_SLOW void op_return(thread Vm& v, uint status) {
    U256 off = v.r.top;
    U256 len = vm_arg(v, 1);
    if (!vm_memory(v, off, len, 0u)) return;
    v.r.out_at = v.f.mbase + off.l[0];
    v.r.out_len = len.l[0];
    vm_halt(v.r, status);
}

// ------------------------------------------------------------ precompiles
struct CallWords {
    Bytes b;
    uint operator()(uint i) const { return bytes_wire(b, i); }
};
GE_FN U256 words_chunk(thread const uint* w) {
    U256 x;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) x.l[7u - i] = bswap32(w[i]);
    return x;
}
// One slice of the precompile v.f.code_id. The frame's memory holds unfinished work and the output.
GE_SLOW void vm_precompile_step(thread Vm& v) {
    uint id = v.f.code_id;
    uint len = v.f.data_len;
    Bytes in = vm_calldata(v);
    Space m = mem_space(v.L);
    uint room = id == 0x04u ? mem_round(len) : 1024u;
    if (v.f.mbase + room > mem_limit(*v.L.p)) {
        lane_fault(v.L, GE_ST_RETRY_MEMORY, v.f.mbase + room);
        return;
    }
    v.r.op = id;
    v.r.out_at = v.f.mbase;
    if (id == 0x04u) {
        if (!vm_charge(v.r, precompile_identity_gas(len))) return;
        vm_spend(v.r, len >> 7);
        if (v.f.depth == 0u) mem_copy(m, v.f.mbase, in, 0u, len);
        else v.r.out_at = v.f.data_at;
        v.r.msize = room;
        v.r.out_len = len;
        vm_halt(v.r, GE_ST_SUCCESS);
        return;
    }
    uint out[256];
    if (v.r.pc != 0u) {
        for (uint i = 0; i < 32u; ++i) {
            U256 x = u256_bswap(mem_chunk(m, (v.f.mbase >> 5) + i));
            GE_UNROLL for (uint k = 0; k < 8u; ++k) out[i * 8u + k] = x.l[k];
        }
    }
    uint budget = uint(max(v.r.left, 1));
    PreSlice s = {v.r.pc, budget};
    CallWords words = {in};
    PreResult p = precompile_slice(id, words, len, v.r.gas, out, s);
    vm_spend(v.r, budget - min(budget, s.budget));
    if (p.status >= GE_ST_INVALID_FIRST) {
        lane_fault(v.L, p.status, id);
        return;
    }
    v.r.gas -= p.status == GE_ST_NONE ? 0u : min(p.gas, v.r.gas);
    v.r.pc = s.at;
    uint keep = p.status == GE_ST_NONE ? 1024u : min(p.out_len, 1024u);
    for (uint i = 0; i * 32u < keep; ++i) mem_put(m, (v.f.mbase >> 5) + i, words_chunk(out + i * 8u));
    v.r.out_len = p.out_len;
    v.r.msize = mem_round(keep);
    v.r.halt = p.status;  // GE_ST_NONE: the next slice continues
}

// ------------------------------------------------------------ end of a frame
// Ends the running frame with r.halt: settles the state, hands output and gas to the caller and
// continues there. The outermost frame is marked GE_FR_DONE and keeps its result in the registers.
GE_SLOW void frame_exit(thread Vm& v) {
    bool create = (v.f.flags & GE_FR_CREATE) != 0u;
    if (create && v.r.halt == GE_ST_SUCCESS) v.r.halt = create_deposit(v);
    if (v.L.fault != 0u) return;
    uint status = v.r.halt;
    if (status != GE_ST_SUCCESS) state_revert(v.L, v.f.mark);
    else state_commit(v.L, v.f.mark);
    if (create) code_release(v.L, v.f.code_mark);
    if (status > GE_ST_REVERT) {
        v.r.gas = 0u;
        v.r.out_len = 0u;
    }
    if (v.f.depth == 0u) {
        v.f.flags |= GE_FR_DONE;
        return;
    }
    // The output moves to the return data area at the top end of lane memory.
    Space m = mem_space(v.L);
    uint keep = create && status == GE_ST_SUCCESS ? 0u : v.r.out_len;
    uint area = mem_limit(*v.L.p) - min(mem_round(keep), mem_limit(*v.L.p));
    if (keep != 0u) {
        if (v.f.mbase + v.r.msize > area) {
            lane_fault(v.L, GE_ST_RETRY_MEMORY, v.f.mbase + v.r.msize + keep);
            return;
        }
        mem_copy(m, area, bytes_lane(m, v.r.out_at, keep), 0u, keep);
    }
    U256 result = u256_u32(status == GE_ST_SUCCESS ? 1u : 0u);
    if (create && status == GE_ST_SUCCESS) result = u256_addr(v.f.address);
    uint gas = v.r.gas;
    frame_restore(v, v.f.depth - 1u);
    v.r.gas += gas;
    v.r.halt = 0u;
    v.r.out_len = 0u;
    v.f.ret_len = keep;
    mem_copy(m, v.f.out_at, bytes_lane(m, area, keep), 0u, min(keep, v.f.out_len));
    v.r.sp += 1u;
    v.r.top = result;
}

// ------------------------------------------------------------ transactions
// Starts the outermost frame after tx_begin.
GE_SLOW void tx_enter(thread Vm& v) {
    bool create = (v.t.flags & GE_TX_CREATE) != 0u;
    v.f.depth = 0u;
    v.f.sbase = 0u;
    v.f.mbase = 0u;
    v.f.flags = create ? GE_FR_CREATE : 0u;
    v.f.self = v.t.target;
    v.f.address = acct_addr(v.L, v.t.target);
    v.f.caller = v.L.g->txs[v.t.tx].from;
    v.f.value = v.t.value;
    v.f.data_at = v.t.data_off;
    v.f.data_len = create ? 0u : v.t.data_len;
    v.f.out_at = 0u;
    v.f.out_len = 0u;
    v.f.mark = state_mark(v.L);
    v.f.code_mark = create ? v.t.code & GE_CODE_MASK : code_mark(v.L);
    v.r.top = u256_zero();
    v.r.gas = v.t.gas;
    v.r.op = 0u;
    if (create && address_taken(v.L, v.t.target)) {
        frame_open(v, 0u, 0u);
        vm_halt(v.r, GE_ST_CREATE_COLLISION);
        return;
    }
    bool moved = create ? create_account(v, v.t.sender, v.t.target, v.t.value)
                        : vm_transfer(v.L, v.t.sender, v.t.target, v.t.value);
    frame_open(v, v.t.code, create ? 0u : vm_precompile(v.f.address));
    if (!moved) vm_halt(v.r, GE_ST_CALL_BALANCE);
}
// Copies the output into the arena and settles the transaction.
GE_SLOW void tx_leave(thread Vm& v) {
    RunResult r;
    r.status = v.r.halt;
    r.gas_left = v.r.gas;
    r.out_len = v.r.out_len;
    r.out_off = 0u;
    r.detail = v.r.op;
    r.created = v.f.address;
    vm_count(v);
    if (r.out_len != 0u) {
        r.out_off = out_begin(v.L, r.out_len);
        if (v.L.fault != 0u) return;
        Space m = mem_space(v.L);
        uint end = v.r.out_at + r.out_len;
        for (uint i = 0; i * 4u < r.out_len; ++i) out_word(v.L, r.out_off, i, mem_wire_to(m, v.r.out_at + i * 4u, end));
        vm_spend(v.r, r.out_len >> 5);
    }
    tx_end(v.L, v.t, r);
}
#endif
