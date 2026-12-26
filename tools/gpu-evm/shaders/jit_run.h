// Execution kernel of a compiled unit. It follows the generated contracts, which provide
//   static inline void j_dispatch(thread Lane& L, thread JFrame& f)
//
// Same protocol as `exec` of the interpreter: lanes fetch groups until GE_CT_NEXT passes
// Params.group_count or half of the step budget is used. A lane can stop between two transactions:
// with GE_PF_SUSPEND it stores itself in lane_save and a dispatch with GE_PF_RESUME continues it.
#ifndef GE_JIT_RUN_H
#define GE_JIT_RUN_H

#ifndef J_HAS_CALLS
#define J_HAS_CALLS 1
#endif

// ------------------------------------------------------------ transactions
// Moves value between accounts. The caller has checked the balance of the payer. False: the sum
// exceeds 256 bits and nothing changed.
GE_FN bool j_transfer(thread Lane& L, uint from, uint to, U256 value) {
    if (from == to || u256_is_zero(value)) return true;
    return acct_credit(L, to, value) && acct_debit(L, from, value);
}
// Contract of this unit that runs a code, GE_NONE when there is none.
GE_FN uint j_contract(thread const Lane& L, uint code) {
    if ((code & GE_CODE_LANE) != 0u || (code & GE_CODE_MASK) == 0u) return GE_NONE;
    uint jit = L.g->codes[code & GE_CODE_MASK].jit;
    return (jit >> 8) == GE_UNIT && (jit & 0xffu) != 0u ? (jit & 0xffu) - 1u : GE_NONE;
}
GE_FN bool j_is_precompile(Addr a) {
    return (a.w[1] | a.w[2] | a.w[3] | a.w[4]) == 0u && precompile_active(a.w[0]);
}
// Opens the outermost frame after tx_begin.
GE_FN void j_enter(thread Lane& L, thread const TxRun& t, thread JFrame& f) {
    device const Tx& x = L.g->txs[t.tx];
    f.fn = (t.flags & GE_TX_CREATE) != 0u ? GE_NONE : j_contract(L, t.code);
    if (f.fn == GE_NONE || t.gas > J_GAS_MAX || j_is_precompile(x.to)) {
        lane_fault(L, GE_ST_RETRY_JIT, J_OTHER_CODE);
        return;
    }
    f.entry = 0u;
    f.gas = int(t.gas);
    f.status = 0u;
    f.self = t.target;
    f.code = t.code;
    f.depth = 0u;
    f.fixed = 0u;
    f.data_at = t.data_off;
    f.data_len = t.data_len;
    f.mem = 0u;
    f.save = 0u;
    f.floor = max(int(t.gas) - J_LONG, 0);
    f.top = j_top(L);
    f.address = x.to;
    f.caller = x.from;
    f.value = t.value;
    f.ret_len = 0u;
    f.ret_at = GE_NONE;
    f.mark = state_mark(L);
    if (!j_transfer(L, t.sender, t.target, t.value)) j_halt(L, f, 0, 0u, GE_ST_CALL_BALANCE);
}
#if J_HAS_CALLS
// ------------------------------------------------------------ frames
#define J_FRAME_WORDS 32u
#define J_DEPTH_MAX 1024u

GE_FN Space j_records(thread const Lane& L) { return Space{L.g->lane_frames, L.lane, lane_frame_words(*L.p)}; }
// Stores the frame that waits for its call. False: no room, the lane faulted.
GE_FN bool j_push(thread Lane& L, thread const JFrame& f) {
    Space s = j_records(L);
    uint at = f.depth * J_FRAME_WORDS;
    if (at + J_FRAME_WORDS > s.cap) {
        lane_fault(L, GE_ST_RETRY_FRAMES, f.depth);
        return false;
    }
    space_store(s, at, U256{{f.fn, f.entry, uint(f.gas), f.self, f.code, f.fixed, f.data_at, f.data_len}});
    space_store(s, at + 8u, U256{{f.mem, f.mark, f.save, uint(f.floor), f.call.out_at, f.call.out_len, f.address.w[0],
                                  f.address.w[1]}});
    space_store(s, at + 16u, U256{{f.address.w[2], f.address.w[3], f.address.w[4], f.caller.w[0], f.caller.w[1],
                                   f.caller.w[2], f.caller.w[3], f.caller.w[4]}});
    space_store(s, at + 24u, f.value);
    return true;
}
GE_FN void j_pop(thread const Lane& L, thread JFrame& f) {
    Space s = j_records(L);
    f.depth -= 1u;
    uint at = f.depth * J_FRAME_WORDS;
    U256 a = space_load(s, at);
    U256 b = space_load(s, at + 8u);
    U256 c = space_load(s, at + 16u);
    f.fn = a.l[0];
    f.entry = a.l[1];
    f.gas = int(a.l[2]);
    f.self = a.l[3];
    f.code = a.l[4];
    f.fixed = a.l[5];
    f.data_at = a.l[6];
    f.data_len = a.l[7];
    f.mem = b.l[0];
    f.mark = b.l[1];
    f.save = b.l[2];
    f.floor = int(b.l[3]);
    f.out_at = b.l[4];
    f.out_len = b.l[5];
    f.address = Addr{{b.l[6], b.l[7], c.l[0], c.l[1], c.l[2]}};
    f.caller = Addr{{c.l[3], c.l[4], c.l[5], c.l[6], c.l[7]}};
    f.value = space_load(s, at + 24u);
}
// Copies the return data to the place in lane memory that the caller has named.
GE_FN void j_deliver(thread Lane& L, thread JFrame& f, uint at, uint room) {
    uint n = min(f.ret_len, room);
    if (n == 0u) return;
    Space m = mem_space(L);
    mem_copy(m, at, j_output(L, f, m), 0u, n);
}
// The identity precompile. False: not enough gas. Others leave the compiled subset.
GE_FN bool j_precompile(thread Lane& L, thread JFrame& f, thread int& gas) {
    uint id = f.call.to.w[0];
    if (id != 4u || !u256_is_zero(f.call.value)) {
        lane_fault(L, GE_ST_RETRY_JIT, J_PRECOMPILE + id);
        return false;
    }
    gas -= int(15u + 3u * ((f.call.in_len + 31u) >> 5));
    if (gas < 0) return false;
    f.ret_len = f.call.in_len;
    if (f.ret_len == 0u) return true;
    uint limit = mem_limit(*L.p);
    uint area = limit - min(max(mem_round(f.ret_len), 128u), limit);
    if (area < f.call.mem) {
        lane_fault(L, GE_ST_RETRY_MEMORY, f.call.mem + f.ret_len);
        return false;
    }
    mem_move(mem_space(L), area, f.call.in_at, f.ret_len);
    f.ret_at = area;
    f.top = area;
    return true;
}
// Starts the call that the frame has asked for, or completes it when no code has to run.
GE_SLOW void j_open(thread Lane& L, thread JFrame& f) {
    if (f.gas < f.floor) {
        j_stop(L, f, f.gas, 0u);
        return;
    }
    uint op = f.call.op;
    bool pays = op == 0xf1u && !u256_is_zero(f.call.value);
    bool cold = false;
    uint ai = acct_warm(L, f.call.to, cold);
    if (L.fault != 0u) return;
    uint code = acct_code(L, ai);
    if (code_delegates(L, code)) {
        lane_fault(L, GE_ST_RETRY_JIT, J_DELEGATED);
        return;
    }
    int gas = f.gas - (cold ? 2600 : 100) - (pays ? 9000 : 0);
    if (gas >= 0 && pays && code == 0u && acct_empty(L, ai)) gas -= 25000;
    if (gas < f.floor) {
        j_stop(L, f, gas, 0u);
        return;
    }
    int give = int(min(f.call.want, uint(gas - gas / 64)));
    int left = gas - f.floor + (pays ? 2300 : 0);  // what the transaction may still use here
    f.gas = gas - give;
    give += pays ? 2300 : 0;
    f.ret_len = 0u;
    f.ret_at = GE_NONE;
    f.top = j_top(L);
    bool refused = f.depth >= J_DEPTH_MAX || (pays && !acct_covers(L, f.self, f.call.value));
    bool pre = j_is_precompile(f.call.to);
    if (refused || code == 0u || pre) {
        bool ok = !refused;
        if (ok && pre) ok = j_precompile(L, f, give);
        else if (ok && pays) ok = j_transfer(L, f.self, ai, f.call.value);
        f.gas += ok || refused ? give : 0;
        f.ok = ok ? 1u : 0u;
        if (L.fault == 0u) j_deliver(L, f, f.call.out_at + f.mem, f.call.out_len);
        return;
    }
    uint fn = j_contract(L, code);
    if (fn == GE_NONE) {
        lane_fault(L, GE_ST_RETRY_JIT, J_OTHER_CODE);
        return;
    }
    if (!j_push(L, f)) return;
    f.mark = state_mark(L);
    bool moved = !pays || j_transfer(L, f.self, ai, f.call.value);
    if (op != 0xf4u) {
        f.caller = f.address;
        f.value = f.call.value;
        f.self = ai;
        f.address = f.call.to;
    }
    f.fn = fn;
    f.code = code;
    f.entry = 0u;
    f.depth += 1u;
    f.fixed |= op == 0xfau ? 1u : 0u;
    f.data_at = f.call.in_at;
    f.data_len = f.call.in_len;
    f.mem = f.call.mem;
    f.save = f.call.save;
    f.gas = give;
    f.floor = max(give - left, 0);
    if (!moved) j_halt(L, f, 0, 0u, GE_ST_CALL_BALANCE);
}
// Ends an inner frame: the caller gets the output and the gas that is left and can go on.
GE_SLOW void j_close(thread Lane& L, thread JFrame& f) {
    bool ok = f.status == GE_ST_SUCCESS;
    if (ok) state_commit(L, f.mark);
    else state_revert(L, f.mark);
    f.top = j_top(L);
    if (f.ret_len != 0u && f.ret_at != GE_NONE) {
        uint limit = mem_limit(*L.p);
        uint area = limit - min(max(mem_round(f.ret_len), 128u), limit);
        if (area < f.mem) {
            lane_fault(L, GE_ST_RETRY_MEMORY, f.mem + f.ret_len);
            return;
        }
        mem_move(mem_space(L), area, f.ret_at, f.ret_len);
        f.ret_at = area;
        f.top = area;
    }
    int gas = f.gas;
    j_pop(L, f);
    f.gas += gas;
    f.ok = ok ? 1u : 0u;
    f.status = 0u;
    j_deliver(L, f, f.out_at + f.mem, f.out_len);
}
// Runs the frames of a transaction until the outermost one has ended. Every call costs gas, so the
// loop is bounded.
GE_FN void j_frames(thread Lane& L, thread JFrame& f) {
    while (L.fault == 0u) {
        j_dispatch(L, f);
        if (L.fault == 0u && f.status == 0u) j_open(L, f);
        if (L.fault != 0u || f.status == 0u) continue;
        if (f.depth == 0u) return;
        j_close(L, f);
    }
}
#else
GE_FN void j_frames(thread Lane& L, thread JFrame& f) { j_dispatch(L, f); }
#endif

// Settles the outermost frame, copies its output and writes the receipt.
GE_FN void j_leave(thread Lane& L, thread const TxRun& t, thread const JFrame& f) {
    if (f.status == GE_ST_SUCCESS) state_commit(L, f.mark);
    else state_revert(L, f.mark);
    RunResult r;
    r.status = f.status;
    r.gas_left = uint(f.gas);
    r.out_len = f.ret_len;
    r.out_off = 0u;
    r.detail = 0u;
    r.created = f.address;
    if (f.ret_len != 0u) {
        r.out_off = out_begin(L, f.ret_len);
        if (L.fault != 0u) return;
        device uint* dst = L.g->out + r.out_off;
        if (f.ret_at == GE_NONE) {
            if (f.ret_len == 32u) {
                device packed_uint4* p = (device packed_uint4*)dst;
                p[0] = uint4(bswap32(f.ret[0].l[7]), bswap32(f.ret[0].l[6]),
                             bswap32(f.ret[0].l[5]), bswap32(f.ret[0].l[4]));
                p[1] = uint4(bswap32(f.ret[0].l[3]), bswap32(f.ret[0].l[2]),
                             bswap32(f.ret[0].l[1]), bswap32(f.ret[0].l[0]));
            } else {
                uint words = code_words(f.ret_len);
                for (uint i = 0; i < words; ++i) {
                    U256 v = (i >> 3) == 0u ? f.ret[0]
                           : (i >> 3) == 1u ? f.ret[1]
                           : (i >> 3) == 2u ? f.ret[2]
                                            : f.ret[3];
                    dst[i] = bswap32(v.l[7u - (i & 7u)]);
                }
            }
        } else {
            Space m = mem_space(L);
            uint words = code_words(f.ret_len);
            for (uint i = 0; i < words; ++i) {
                dst[i] = mem_wire_to(m, f.ret_at + i * 4u, f.ret_at + f.ret_len);
            }
        }
    }
    tx_end(L, t, r);
}
GE_FN void j_transaction(thread Lane& L, uint tx) {
    TxRun t;
    if (!tx_begin(L, tx, t)) return;
    JFrame f;
    j_enter(L, t, f);
    if (L.fault == 0u && f.status == 0u) j_frames(L, f);
    if (L.fault == 0u) j_leave(L, t, f);
}

// ------------------------------------------------------------ lanes
// Work units of a transaction beside its opcodes, and opcodes per unit.
#define J_TX_UNITS 64
#define J_OPS_PER_UNIT 8u

// A suspended lane: mark, position in the group, the lane.
#define J_SAVE_WORDS 24u
#define J_SAVED 0x4a495453u  // word 0 of a lane that waits for a resume
GE_FN device uint& j_saved(constant Gpu& g, uint lane, uint i) {
    return g.lane_save[lane_ix(lane, J_SAVE_WORDS, i)];
}
GE_SLOW void j_suspend(constant Gpu& g, thread Lane& L, uint at) {
    uint w[GE_LANE_WORDS];
    lane_pack(L, w);
    for (uint i = 0; i < GE_LANE_WORDS; ++i) j_saved(g, L.lane, i + 2u) = w[i];
    j_saved(g, L.lane, 1u) = at;
    j_saved(g, L.lane, 0u) = J_SAVED;
    lane_count(L, GE_CT_SUSPENDED);
}
GE_SLOW void j_group_end(thread Lane& L) { group_end(L); }

// Runs the transactions of the group from position `at`. False: the lane is suspended.
GE_FN bool j_group(constant Gpu& g, constant Params& p, thread Lane& L, uint at, thread int& left) {
    Group group = g.groups[L.group];
    for (; at < group.count && L.fault == 0u; ++at) {
        if (left <= 0) {
            if ((p.flags & GE_PF_SUSPEND) != 0u) {
                j_suspend(g, L, at);
                return false;
            }
            lane_fault(L, GE_ST_RETRY_STEPS, at);
            break;
        }
        j_transaction(L, g.order[group.first + at]);
        left -= J_TX_UNITS + int(min(L.steps / J_OPS_PER_UNIT, 0x1000000u));
    }
    j_group_end(L);
    return true;
}

kernel void exec_unit(constant Gpu& g [[buffer(0)]], constant Params& p [[buffer(1)]],
                      uint lane [[thread_position_in_grid]]) {
    int left = int(p.step_budget);
    int enough = left / 2;
    bool ready = true;  // false once the lane is suspended
    bool direct = (p.flags & GE_PF_RESUME) == 0u && p.group_count <= p.lanes;
    bool resumed = false;
    uint resume_at = 0u;
    Lane L = lane_init(g, p, lane, 0u);
    if ((p.flags & GE_PF_RESUME) != 0u) {
        if (j_saved(g, lane, 0u) == J_SAVED) {
            j_saved(g, lane, 0u) = 0u;
            uint w[GE_LANE_WORDS];
            for (uint i = 0; i < GE_LANE_WORDS; ++i) w[i] = j_saved(g, lane, i + 2u);
            lane_unpack(L, w);
            resume_at = j_saved(g, lane, 1u);
            resumed = true;
        }
    } else if ((p.flags & GE_PF_SUSPEND) != 0u) {
        if (j_saved(g, lane, 0u) == J_SAVED) j_saved(g, lane, 0u) = 0u;
    }
    if (direct && lane == 0u) {
        atomic_store_explicit(&g.counters[GE_CT_NEXT], p.group_count, memory_order_relaxed);
    }
    // Every round hands out one group to each lane that still wants one.
    for (uint round = 0; round <= p.group_count; ++round) {
        uint at = 0u;
        if (resumed) {
            resumed = false;
            at = resume_at;
        } else if (direct) {
            if (round != 0u || lane >= p.group_count) break;
            L = lane_init(g, p, lane, p.group_base + lane);
        } else {
            uint want = ready && left > enough ? 1u : 0u;
            uint total = simd_sum(want);
            uint before = simd_prefix_exclusive_sum(want);
            if (total == 0u) break;
            uint next = 0;
            if (simd_is_first()) {
                next = atomic_fetch_add_explicit(&g.counters[GE_CT_NEXT], total, memory_order_relaxed);
            }
            next = simd_broadcast_first(next);
            if (next >= p.group_count) break;
            uint id = next + before;
            if (want == 0u || id >= p.group_count) continue;
            L = lane_init(g, p, lane, p.group_base + id);
        }
        ready = j_group(g, p, L, at, left);
        if (direct) break;
    }
}
#endif
