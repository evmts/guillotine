// Reports the layout of shaders/abi.h as the GPU compiler sees it. tests/device.zig compares it
// with abi.zig. Regenerate the list when a structure changes.
#include "abi.h"

#define FIELD(T, f) out[n++] = uint(__builtin_offsetof(T, f));

kernel void abi_layout(device uint* out [[buffer(0)]]) {
    uint n = 0;
    out[n++] = uint(sizeof(Tx));
    FIELD(Tx, from)
    FIELD(Tx, to)
    FIELD(Tx, flags)
    FIELD(Tx, gas_limit)
    FIELD(Tx, nonce)
    FIELD(Tx, value)
    FIELD(Tx, max_fee)
    FIELD(Tx, tip)
    FIELD(Tx, data_off)
    FIELD(Tx, data_len)
    FIELD(Tx, acl_off)
    FIELD(Tx, acl_words)
    FIELD(Tx, reserved)
    out[n++] = uint(sizeof(AccountRec));
    FIELD(AccountRec, addr)
    FIELD(AccountRec, code)
    FIELD(AccountRec, nonce)
    FIELD(AccountRec, balance)
    out[n++] = uint(sizeof(SlotRec));
    FIELD(SlotRec, addr)
    FIELD(SlotRec, reserved)
    FIELD(SlotRec, key)
    FIELD(SlotRec, value)
    out[n++] = uint(sizeof(CodeRec));
    FIELD(CodeRec, off)
    FIELD(CodeRec, len)
    FIELD(CodeRec, jumpdests)
    FIELD(CodeRec, jit)
    FIELD(CodeRec, hash)
    FIELD(CodeRec, flags)
    FIELD(CodeRec, reserved)
    out[n++] = uint(sizeof(Receipt));
    FIELD(Receipt, status)
    FIELD(Receipt, gas_used)
    FIELD(Receipt, gas_refund)
    FIELD(Receipt, out_off)
    FIELD(Receipt, out_len)
    FIELD(Receipt, log_off)
    FIELD(Receipt, log_count)
    FIELD(Receipt, log_words)
    FIELD(Receipt, created)
    FIELD(Receipt, steps)
    FIELD(Receipt, detail)
    FIELD(Receipt, group)
    out[n++] = uint(sizeof(Access));
    FIELD(Access, kind)
    FIELD(Access, group)
    FIELD(Access, id)
    FIELD(Access, addr)
    FIELD(Access, key)
    FIELD(Access, value)
    out[n++] = uint(sizeof(Params));
    FIELD(Params, coinbase)
    FIELD(Params, fork)
    FIELD(Params, number)
    FIELD(Params, timestamp)
    FIELD(Params, block_gas)
    FIELD(Params, chain_id)
    FIELD(Params, base_fee)
    FIELD(Params, blob_fee)
    FIELD(Params, prevrandao)
    FIELD(Params, tx_count)
    FIELD(Params, group_base)
    FIELD(Params, group_count)
    FIELD(Params, lanes)
    FIELD(Params, epoch)
    FIELD(Params, flags)
    FIELD(Params, acct_mask)
    FIELD(Params, slot_mask)
    FIELD(Params, acct_cap)
    FIELD(Params, slot_cap)
    FIELD(Params, code_cap)
    FIELD(Params, code_bytes_cap)
    FIELD(Params, jump_words_cap)
    FIELD(Params, hash_seed)
    FIELD(Params, access_cap)
    FIELD(Params, log_cap)
    FIELD(Params, out_cap)
    FIELD(Params, stack_cap)
    FIELD(Params, mem_cap)
    FIELD(Params, ov_acct_cap)
    FIELD(Params, ov_slot_cap)
    FIELD(Params, journal_cap)
    FIELD(Params, frame_cap)
    FIELD(Params, lane_log_cap)
    FIELD(Params, lane_code_cap)
    FIELD(Params, step_budget)
    FIELD(Params, reserved)
    out[n++] = GE_NONE;
}

struct HashIn { Addr addr; U256 key; uint seed; };

kernel void abi_hash(device HashIn* in [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    HashIn v = in[i];
    in[i].addr.w[0] = ge_hash_addr(v.seed, v.addr);
    in[i].addr.w[1] = ge_hash_slot(v.seed, v.addr, v.key);
}

// Match tests/device.zig. The last word stays outside the bitmap even at length 127.
#include "state_code.h"
struct JumpCase { uint code[32]; uint words[5]; };

kernel void abi_jumpdests(device JumpCase* cases [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    code_jumpdests(cases[i].code, i % 128u, cases[i].words);
}
