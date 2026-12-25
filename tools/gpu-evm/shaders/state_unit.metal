// Device side of tests/txstate.zig: runs scripted operations through lane.h, state.h and tx.h.
//
// A script takes the place of the contract code of one transaction. Every operation reports one
// ScriptOut, which the host compares with its model. The operation numbers are the enum `Code` of
// tests/txstate_script.zig.
//   spare[1]  uint2 per transaction: first operation, operation count
//   spare[2]  ScriptOp[]
//   spare[3]  ScriptOut[], one per operation
#include "tx.h"

struct ScriptOp { uint code; uint a; uint b; Addr addr; U256 key; U256 value; };
struct ScriptOut { uint a; uint b; uint c; uint d; U256 value; };

#define SCRIPT_DEPTH 64u

// Pseudo-random words with many JUMPDEST and PUSH bytes.
GE_FN uint script_word(uint seed, uint i) {
    uint w = ge_fmix(ge_mix(seed, i));
    uint s = ge_fmix(w ^ 0x5bd1e995u);
    uint r = 0;
    for (uint k = 0; k < 4u; ++k) {
        uint b = (w >> (8u * k)) & 0xffu;
        uint mode = (s >> (2u * k)) & 3u;
        if (mode == 0) b = 0x5bu;
        if (mode == 1u) b = 0x60u + (b & 31u);
        r |= b << (8u * k);
    }
    return r;
}
GE_FN uint script_tail(uint w, uint len, uint i) {
    uint left = len - 4u * i;
    return left >= 4u ? w : w & ((1u << (8u * left)) - 1u);
}
GE_FN uint script_code(thread Lane& L, uint len, uint seed, bool hash) {
    uint code = code_begin(L, len);
    for (uint i = 0; i < code_words(len) && L.fault == 0; ++i) code_word(L, code, i, script_word(seed, i));
    code_finish(L, code, hash);
    return code;
}

// What the host can compare of a code: length, digest, one code word and one bitmap word.
GE_FN ScriptOut script_view(thread Lane& L, uint code, uint at, ScriptOut out) {
    CodeView v = code_view(L, code);
    out.a = v.len;
    out.b = v.words[min(at, code_words(v.len))];
    out.c = v.jumpdests[min(at >> 3, v.len >> 5)];
    out.value = code_hash(L, code);
    return out;
}

GE_FN ScriptOut script_account(thread Lane& L, ScriptOp op, ScriptOut out) {
    bool cold = false;
    uint ai = op.code == 7u ? acct_warm(L, op.addr, cold) : acct_get(L, op.addr);
    switch (op.code) {
        case 2u: out.value = acct_balance(L, ai); break;
        case 3u: out.value = u256_u64(acct_nonce(L, ai)); break;
        case 4u: return script_view(L, acct_code(L, ai), op.a, out);
        case 5u: out.a = acct_empty(L, ai); break;
        case 6u: out.a = acct_has_storage(L, ai); break;
        case 7u: out.a = cold; break;
        case 8u: out.a = addr_eq(acct_addr(L, ai), op.addr); break;
        case 9u: out.a = acct_debit(L, ai, op.value); break;
        case 10u: out.a = acct_credit(L, ai, op.value); break;
        case 11u: acct_set_nonce(L, ai, ge_join(op.value.l[1], op.value.l[0])); break;
        case 12u: out.a = acct_created(L, ai); break;
        case 13u: acct_mark_created(L, ai); break;
        case 14u: acct_destroy(L, ai); break;
        case 34u: out.a = acct_covers(L, ai, op.value); break;
        case 15u: acct_set_code(L, ai, script_code(L, op.a, op.b, (op.b & 1u) != 0)); break;
        default: break;
    }
    return out;
}

GE_FN ScriptOut script_slot(thread Lane& L, ScriptOp op, ScriptOut out) {
    uint ai = acct_get(L, op.addr);
    if (op.code == 21u) {
        out.value = tload(L, ai, op.key);
        return out;
    }
    if (op.code == 22u) {
        tstore(L, ai, op.key, op.value);
        return out;
    }
    bool cold;
    uint si = slot_warm(L, ai, op.key, cold);
    out.a = cold;
    if (op.code == 18u) out.value = slot_value(L, si);
    if (op.code == 19u) out.value = slot_original(L, si);
    if (op.code == 20u) slot_write(L, si, op.value);
    return out;
}

GE_FN void script_log(thread Lane& L, ScriptOp op) {
    uint log = log_begin(L, op.addr, op.a, op.b);
    for (uint i = 0; i < op.a; ++i) log_topic(L, log, i, u256_add(op.key, u256_u32(i)));
    for (uint i = 0; i < code_words(op.b) && L.fault == 0; ++i) {
        log_word(L, log, i, script_tail(op.value.l[i & 7u] + i, op.b, i));
    }
}

struct ScriptState {
    uint frames[SCRIPT_DEPTH];  // journal mark, or code mark of an open init code
    uint codes[SCRIPT_DEPTH];
    uint depth;
};

GE_FN ScriptOut script_scope(thread Lane& L, ScriptOp op, thread ScriptState& s, ScriptOut out) {
    if (op.code == 23u || op.code == 16u) {
        if (s.depth >= SCRIPT_DEPTH) return out;
        if (op.code == 16u) {
            s.frames[s.depth] = code_mark(L);
            s.codes[s.depth] = script_code(L, op.a, op.b, (op.b & 1u) != 0);
            out.value = code_hash(L, s.codes[s.depth]);
        } else {
            s.frames[s.depth] = state_mark(L);
        }
        ++s.depth;
        return out;
    }
    if (s.depth == 0) return out;
    --s.depth;
    if (op.code == 24u) state_revert(L, s.frames[s.depth]);
    if (op.code == 25u) state_commit(L, s.frames[s.depth]);
    if (op.code == 17u) {
        out = script_view(L, s.codes[s.depth], op.a, out);
        code_release(L, s.frames[s.depth]);
    }
    return out;
}

GE_FN RunResult script_run(thread Lane& L, thread const TxRun& t) {
    uint2 range = ((device const uint2*)L.g->spare[1])[t.tx];
    device const ScriptOp* ops = (device const ScriptOp*)L.g->spare[2] + range.x;
    device ScriptOut* outs = (device ScriptOut*)L.g->spare[3] + range.x;
    ScriptState s;
    s.depth = 0;
    RunResult r;
    r.status = GE_ST_SUCCESS;
    r.gas_left = 0;
    r.out_off = 0;
    r.out_len = 0;
    r.detail = 0;
    r.created = acct_addr(L, t.target);
    for (uint i = 0; i < range.y && L.fault == 0; ++i) {
        ScriptOp op = ops[i];
        ScriptOut out = {0, 0, 0, 0, u256_zero()};
        if (op.code == 1u) {
            out = script_view(L, t.code, op.a, out);
            if (op.b == 1u) out = {t.gas, t.floor, t.data_len, t.flags, t.price};
            if (op.b == 2u) {
                out = {t.data_off - L.g->txs[t.tx].data_off, uint(u256_eq(t.price, tx_price(L))), 0, 0, t.value};
            }
            if (op.b == 3u) out = {0, 0, 0, 0, u256_addr(acct_addr(L, t.target))};
        } else if (op.code < 16u || op.code == 34u) {
            out = script_account(L, op, out);
        } else if (op.code >= 18u && op.code <= 22u) {
            out = script_slot(L, op, out);
        } else if (op.code <= 25u) {
            out = script_scope(L, op, s, out);
        } else if (op.code == 26u) {
            L.refund += int(op.a);
        } else if (op.code == 27u) {
            script_log(L, op);
        } else if (op.code == 28u) {
            L.steps += op.a;
        } else if (op.code == 29u) {
            out.value = u256_addr(addr_create(op.addr, ge_join(op.key.l[1], op.key.l[0])));
        } else if (op.code == 30u) {
            out.value = u256_addr(addr_create2(op.addr, op.key, op.value));
        } else if (op.code == 31u) {
            r.out_len = op.a;
            r.out_off = out_begin(L, op.a);
            for (uint k = 0; k < code_words(op.a) && L.fault == 0; ++k) {
                out_word(L, r.out_off, k, script_tail(script_word(op.b, k), op.a, k));
            }
        } else if (op.code == 32u) {
            r.status = op.a;
            r.gas_left = op.b;
            r.detail = op.key.l[0];
        } else if (op.code == 33u) {
            lane_fault(L, op.a, op.b);
        }
        outs[i] = out;
    }
    return r;
}

GE_FN void script_group(constant Gpu& g, constant Params& p, uint lane, uint id) {
    Lane L = lane_init(g, p, lane, id);
    Group group = g.groups[id];
    for (uint i = 0; i < group.count && L.fault == 0; ++i) {
        TxRun t;
        if (!tx_begin(L, g.order[group.first + i], t)) continue;
        // A suspended lane must survive a round trip through plain words.
        uint words[GE_LANE_WORDS];
        uint run[GE_TXRUN_WORDS];
        lane_pack(L, words);
        txrun_pack(t, run);
        L = lane_init(g, p, lane, 0);
        lane_unpack(L, words);
        txrun_unpack(t, run);
        RunResult r = script_run(L, t);
        if (L.fault == 0) tx_end(L, t, r);
    }
    group_end(L);
}

// Lanes fetch groups until none is left, so later groups run on dirty scratch.
kernel void state_script(constant Gpu& g [[buffer(0)]], constant Params& p [[buffer(1)]],
                         uint lane [[thread_position_in_grid]], uint local [[thread_index_in_simdgroup]]) {
    for (uint n = 0; n < p.group_count; ++n) {
        uint at = 0;
        if (simd_is_first()) at = atomic_fetch_add_explicit(&g.counters[GE_CT_NEXT], 32u, memory_order_relaxed);
        at = simd_broadcast_first(at);
        if (at >= p.group_count) break;
        if (at + local < p.group_count) script_group(g, p, lane, p.group_base + at + local);
    }
}

// Scratch words per lane for the caps in Params, in the order overlay, journal, logs, code.
kernel void state_sizes(constant Gpu& g [[buffer(0)]], constant Params& p [[buffer(1)]]) {
    device uint* n = g.spare[0];
    n[0] = lane_overlay_words(p);
    n[1] = lane_journal_words(p);
    n[2] = lane_log_words(p);
    n[3] = lane_code_words(p);
}
