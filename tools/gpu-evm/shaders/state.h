// Accounts, storage and transient storage of the running group.
//
// `ai` is an overlay account, `si` an overlay slot. An index stays valid until the group ends.
// Every change is journaled; state_revert undoes it.
//
// Observed and written flags (DESIGN.md, rule 2). An observation is recorded when a value is read,
// never undone. A change counts as a write when the value at the end of a transaction differs from
// the value at its start. The first change in a transaction stores the start value. The comparison
// happens later, when the next transaction changes the entry or when the group ends, because the
// value cannot move in between. The flag is sticky from then on.
//
// Balances (rules 10, 11 and 13). The overlay holds base + changes of this group, whatever the group knows
// about the account. The marks say what the results depend on:
//   GE_ACC_BAL    the exact balance or nonce
//   GE_ACC_SPEND  the nonce, or that the base balance is large enough
//   a share       that a part of the base balance is there, see acct_need
//   none of them  nothing: the group only added money, or spent money that it had added before
// Credits of other groups cannot turn "large enough" or "not empty" into the opposite.
#ifndef GE_STATE_H
#define GE_STATE_H
#include "state_journal.h"
#include "state_code.h"
#include "state_log.h"

// ------------------------------------------------------------ accounts
GE_FN Addr acct_addr(thread const Lane& L, uint ai) {
    Addr a;
    uint at = ov_acct(ai);
    GE_UNROLL for (uint i = 0; i < 5u; ++i) a.w[i] = ov_get(L, at + i);
    return a;
}
struct SameAcct {
    Addr addr;
    bool operator()(thread const Lane& L, uint ai) const { return addr_eq(acct_addr(L, ai), addr); }
};

// Precompiles of GE_FORK. Their addresses are warm in every transaction.
GE_FN bool addr_precompile(Addr a) {
    uint last = GE_FORK >= GE_FORK_PRAGUE ? 0x11u : 0x0au;
    if ((a.w[1] | a.w[2] | a.w[3] | a.w[4]) != 0) return false;
    return a.w[0] - 1u < last || (GE_FORK >= GE_FORK_OSAKA && a.w[0] == 0x100u);
}

// Appends an account and loads it from the base state.
GE_FN uint acct_add(thread Lane& L, Addr addr, uint hash) {
    uint ai = L.accts;
    if (ai >= ov_acct_cap(*L.p)) {
        lane_fault(L, GE_ST_RETRY_OVERLAY, 0);
        return 0;
    }
    uint id = table_acct(L.g, L.p, hash, addr);
    AccountRec r;
    if (id != GE_NONE) {
        r = L.g->accts[id];
    } else {
        r.code = 0;
        r.nonce[0] = 0;
        r.nonce[1] = 0;
        r.balance = u256_zero();
    }
    Addr coinbase = L.p->coinbase;
    uint w = id == GE_NONE ? GE_ACC_NEW : 0u;
    if (addr_eq(addr, coinbase)) w |= GE_OV_HOT | ((L.p->flags & GE_PF_SERIAL) != 0 ? 0u : GE_OV_COINBASE);
    if (addr_precompile(addr)) w |= GE_OV_HOT;
    uint at = ov_acct(ai);
    GE_UNROLL for (uint i = 0; i < 5u; ++i) ov_put(L, at + i, addr.w[i]);
    ov_put(L, at + GE_OA_ID, id);
    ov_put(L, at + GE_OA_STATE, w);
    ov_put(L, at + GE_OA_CODE, r.code);
    ov_store(L, at + GE_OA_BAL, r.balance);
    ov_put(L, at + GE_OA_NONCE, r.nonce[0]);
    ov_put(L, at + GE_OA_NONCE + 1u, r.nonce[1]);
    ov_put(L, at + GE_OA_HASH, hash);
    ov_put(L, at + GE_OA_HASH + 1u, GE_NONE);
    ov_put(L, at + GE_OA_SHARE, 0);
    L.accts = ai + 1u;
    ov_link(L, ov_accts(L));
    return ai;
}

// Finds an account or loads it. This alone is not an observation and does not warm it.
GE_FN uint acct_get(thread Lane& L, Addr addr) {
    uint hash = ge_hash_addr(L.p->hash_seed, addr);
    SameAcct same = {addr};
    uint ai = ov_find(L, ov_accts(L), hash, same);
    return ai != GE_NONE ? ai : acct_add(L, addr, hash);
}

// Marks a loaded account as warm. Returns true when it was cold.
GE_FN bool acct_heat(thread Lane& L, uint ai) {
    uint at = ov_acct(ai) + GE_OA_STATE;
    uint w = ov_state(L, at);
    if ((w & (GE_OV_WARM | GE_OV_HOT)) != 0) return false;
    journal_push(L, GE_J_WARM, at);
    ov_put(L, at, w | GE_OV_WARM);
    return true;
}
// EIP-2929 access. Precompiles, the coinbase, the sender, the recipient and the access list are warm.
GE_FN uint acct_warm(thread Lane& L, Addr addr, thread bool& cold) {
    uint ai = acct_get(L, addr);
    cold = acct_heat(L, ai);
    return ai;
}

// Records what the group learned about the account: GE_ACC_BAL, GE_ACC_SPEND, GE_ACC_CODE.
GE_FN void acct_see(thread Lane& L, uint ai, uint bits) {
    uint at = ov_acct(ai) + GE_OA_STATE;
    uint w = ov_get(L, at);
    if ((w & GE_OV_COINBASE) != 0 && (bits & GE_ACC_BAL) != 0) L.coinbase |= 1u;
    if ((w & bits) == bits) return;
    if ((w & GE_OV_SEEN) == 0) ++L.records;
    ov_put(L, at, w | bits);
}
// The mark for a nonce or a sufficient balance. From 2^255 on a sum with foreign credits could
// overflow, so such a balance counts as read.
GE_FN uint acct_spends(U256 balance) { return (balance.l[7] >> 31) != 0 ? GE_ACC_BAL : GE_ACC_SPEND; }

GE_FN U256 acct_balance(thread Lane& L, uint ai) {
    acct_see(L, ai, GE_ACC_BAL);
    return ov_load(L, ov_acct(ai) + GE_OA_BAL);
}
GE_FN ulong acct_nonce(thread Lane& L, uint ai) {
    uint at = ov_acct(ai);
    if ((ov_get(L, at + GE_OA_STATE) & (GE_ACC_SPEND | GE_ACC_BAL)) == 0) {
        acct_see(L, ai, acct_spends(ov_load(L, at + GE_OA_BAL)));
    }
    return ov_get64(L, at + GE_OA_NONCE);
}
// Code id: a table record, a GE_CODE_LANE id, or 0.
GE_FN uint acct_code(thread Lane& L, uint ai) {
    acct_see(L, ai, GE_ACC_CODE);
    return ov_get(L, ov_acct(ai) + GE_OA_CODE) & ~GE_ACCT_STORAGE;
}
// EIP-161: nonce, balance and code are zero. Missing accounts are empty.
// The answer "not empty" needs no mark besides the code: an account that is not empty stays so,
// whatever other groups pay or spend, unless a transaction deletes it. tx_delete reports that as a
// code write.
GE_FN bool acct_empty(thread Lane& L, uint ai) {
    if (acct_code(L, ai) != 0) return false;
    uint at = ov_acct(ai);
    if (ov_get64(L, at + GE_OA_NONCE) != 0 || !u256_is_zero(ov_load(L, at + GE_OA_BAL))) return false;
    acct_see(L, ai, GE_ACC_BAL);
    return true;
}
// EIP-7610: the account holds storage although it has neither code nor nonce.
GE_FN bool acct_has_storage(thread Lane& L, uint ai) {
    acct_see(L, ai, GE_ACC_CODE);
    return (ov_get(L, ov_acct(ai) + GE_OA_CODE) & GE_ACCT_STORAGE) != 0;
}

// The balance in the base state.
GE_FN U256 acct_base(thread const Lane& L, uint at) {
    uint id = ov_get(L, at + GE_OA_ID);
    return id == GE_NONE ? u256_zero() : L.g->accts[id].balance;
}
// Rule 13 counts a base balance below 2^96 in units of 2^k wei, so that it has at most 24 bits.
GE_FN uint pay_shift(U256 base) { return max(u256_bits(base), 24u) - 24u; }
GE_FN uint pay_budget(U256 base) { return u256_shr_bits(base, pay_shift(base)).l[0]; }
// `need` in units, rounded up.
GE_FN uint pay_share(U256 base, U256 need) {
    uint k = pay_shift(base);
    U256 units = u256_shr_bits(need, k);
    return units.l[0] + (u256_eq(u256_shl_bits(units, k), need) ? 0u : 1u);
}
// The group relies on `need` > 0 wei of the base balance. Several groups may do that when the account
// has code, because it cannot become empty then, and when its nonce stays as it is. The largest share
// counts. Like every mark it is not journaled: a question of a frame that rolls back was answered too.
GE_FN void acct_need(thread Lane& L, uint ai, U256 base, U256 need) {
    uint at = ov_acct(ai);
    bool small = (base.l[3] | base.l[4] | base.l[5] | base.l[6] | base.l[7]) == 0;
    if (!small || (ov_get(L, at + GE_OA_CODE) & ~GE_ACCT_STORAGE) == 0) {
        acct_see(L, ai, acct_spends(ov_load(L, at + GE_OA_BAL)));
        return;
    }
    acct_see(L, ai, GE_ACC_CODE);
    uint share = pay_share(base, need);
    if (share > ov_get(L, at + GE_OA_SHARE)) ov_put(L, at + GE_OA_SHARE, share);
}
// True when the balance is at least `amount`. Money that the group itself has added before does not
// depend on the base state and leaves no mark.
GE_FN bool acct_covers(thread Lane& L, uint ai, U256 amount) {
    if (u256_is_zero(amount)) return true;
    uint at = ov_acct(ai);
    U256 have = ov_load(L, at + GE_OA_BAL);
    if (u256_lt(have, amount)) {
        acct_see(L, ai, GE_ACC_BAL);
        return false;
    }
    if ((ov_get(L, at + GE_OA_STATE) & (GE_ACC_SPEND | GE_ACC_BAL)) != 0) return true;
    // The rest may be smaller than the base balance: an earlier payment of the group is a part of the need.
    U256 base = acct_base(L, at);
    U256 rest = u256_sub(have, amount);
    if (u256_lt(rest, base)) acct_need(L, ai, base, u256_sub(base, rest));
    return true;
}

// Adds the written flags that the last transaction with a change has earned.
GE_FN uint acct_settle(thread const Lane& L, uint at, uint w) {
    if ((w & GE_OV_DIRTY) == 0) return w;
    if ((w & GE_ACC_WRITE) == 0) {
        bool same = u256_eq(ov_load(L, at + GE_OA_BAL), ov_load(L, at + GE_OA_BAL0)) &&
                    ov_get64(L, at + GE_OA_NONCE) == ov_get64(L, at + GE_OA_NONCE0);
        if (!same) w |= GE_ACC_WRITE;
    }
    if (ov_get(L, at + GE_OA_CODE) != ov_get(L, at + GE_OA_CODE0)) w |= GE_ACC_CODE_WRITE;
    return w;
}
// Stores the start values before the first change of a transaction. They are not needed any more
// once the written flag is set, except for the code.
GE_FN void acct_start(thread Lane& L, uint ai, bool code) {
    uint at = ov_acct(ai);
    uint w = ov_state(L, at + GE_OA_STATE);
    if ((w & GE_OV_STARTED) != 0 || (!code && (w & GE_ACC_WRITE) != 0)) return;
    w = acct_settle(L, at, w);
    ov_store(L, at + GE_OA_BAL0, ov_load(L, at + GE_OA_BAL));
    ov_put64(L, at + GE_OA_NONCE0, ov_get64(L, at + GE_OA_NONCE));
    ov_put(L, at + GE_OA_CODE0, ov_get(L, at + GE_OA_CODE));
    ov_put(L, at + GE_OA_STATE, w | GE_OV_STARTED | GE_OV_DIRTY);
}
GE_FN void acct_set_balance(thread Lane& L, uint ai, U256 old, U256 value) {
    uint at = ov_acct(ai) + GE_OA_BAL;
    acct_start(L, ai, false);
    journal_push_old(L, GE_J_VALUE, at, old);
    ov_store(L, at, value);
}

// Takes `amount` from the balance. Returns false and changes nothing when the balance is too small.
GE_FN bool acct_debit(thread Lane& L, uint ai, U256 amount) {
    if (!acct_covers(L, ai, amount)) return false;
    U256 old = ov_load(L, ov_acct(ai) + GE_OA_BAL);
    if (!u256_is_zero(amount)) acct_set_balance(L, ai, old, u256_sub(old, amount));
    return true;
}
// The sum of the balance and a credit. A credit is blind as long as it is below 2^192 and the balance
// stays below 2^255. A blind credit marks only the code, so that the account gets a record.
// Returns false when the sum exceeds 256 bits.
GE_FN bool acct_raise(thread Lane& L, uint ai, U256 amount, thread U256& old, thread U256& value) {
    old = ov_load(L, ov_acct(ai) + GE_OA_BAL);
    bool over = u256_add_carry(old, amount, value);
    bool blind = !over && (amount.l[6] | amount.l[7] | (value.l[7] >> 31)) == 0;
    acct_see(L, ai, blind ? GE_ACC_CODE : GE_ACC_BAL);
    return !over;
}
// Adds `amount` to the balance. Returns false and changes nothing when the sum exceeds 256 bits.
GE_FN bool acct_credit(thread Lane& L, uint ai, U256 amount) {
    if (u256_is_zero(amount)) return true;
    U256 old;
    U256 value;
    if (!acct_raise(L, ai, amount, old, value)) return false;
    acct_set_balance(L, ai, old, value);
    return true;
}
GE_FN void acct_set_nonce(thread Lane& L, uint ai, ulong nonce) {
    ulong old = acct_nonce(L, ai);
    uint at = ov_acct(ai) + GE_OA_NONCE;
    acct_start(L, ai, false);
    journal_push_old(L, GE_J_NONCE, at, u256_u64(old));
    ov_put64(L, at, nonce);
}
// `code` comes from code_begin and code_finish. A code without bytes becomes id 0.
GE_FN void acct_set_code(thread Lane& L, uint ai, uint code) {
    if (code_view(L, code).len == 0) code = 0;
    acct_see(L, ai, GE_ACC_CODE);
    uint at = ov_acct(ai) + GE_OA_CODE;
    acct_start(L, ai, true);
    journal_push_old(L, GE_J_CODE, at, u256_u32(ov_get(L, at)));
    ov_put(L, at, code);
    if ((code & GE_CODE_LANE) != 0) L.code_keep = L.code;
}

GE_FN bool acct_bit(thread const Lane& L, uint ai, uint bit) {
    return (ov_state(L, ov_acct(ai) + GE_OA_STATE) & bit) != 0;
}
GE_FN void acct_set_bit(thread Lane& L, uint ai, uint bit, uint kind) {
    uint at = ov_acct(ai) + GE_OA_STATE;
    journal_push(L, kind, at);
    ov_put(L, at, ov_state(L, at) | bit);
}
// Created by the running transaction.
GE_FN bool acct_created(thread const Lane& L, uint ai) { return acct_bit(L, ai, GE_OV_CREATED); }
GE_FN void acct_mark_created(thread Lane& L, uint ai) {
    if (!acct_created(L, ai)) acct_set_bit(L, ai, GE_OV_CREATED, GE_J_CREATED);
}
// Deletes the account at the end of the transaction. Only for accounts it created (EIP-6780).
GE_FN void acct_destroy(thread Lane& L, uint ai) {
    if (acct_bit(L, ai, GE_OV_DESTROYED)) return;
    acct_set_bit(L, ai, GE_OV_DESTROYED, GE_J_DESTROYED);
    ++L.destroyed;
}

// ------------------------------------------------------------ slots
struct SameSlot {
    uint owner;
    U256 key;
    bool operator()(thread const Lane& L, uint si) const {
        uint at = ov_slot(L, si);
        return ov_get(L, at + GE_OS_OWNER) == owner && u256_eq(ov_load(L, at + GE_OS_KEY), key);
    }
};
// The inverse of ge_fmix.
GE_FN uint ge_unfmix(uint h) {
    h ^= h >> 16;
    h *= 0x7ed1b41du;
    h ^= (h >> 13) ^ (h >> 26);
    h *= 0xa5cb9243u;
    return h ^ (h >> 16);
}
// ge_hash_slot continues where the mixing of the address stopped, which the account hash still tells.
GE_FN uint slot_hash(thread const Lane& L, uint owner, U256 key) {
    uint h = ge_unfmix(ov_get(L, ov_acct(owner >> 1) + GE_OA_HASH)) ^ (0u - (owner & 1u));
    GE_UNROLL for (uint i = 0; i < 8u; ++i) h = ge_mix(h, key.l[i]);
    return ge_fmix(h);
}
// Appends a slot. A persistent slot is loaded from the base state.
GE_FN uint slot_add(thread Lane& L, uint owner, U256 key, uint hash) {
    uint si = L.slots;
    if (si >= ov_slot_cap(*L.p)) {
        lane_fault(L, GE_ST_RETRY_OVERLAY, 1);
        return 0;
    }
    uint id = GE_NONE;
    U256 value = u256_zero();
    if ((owner & 1u) == 0) {
        id = table_slot(L.g, L.p, hash, acct_addr(L, owner >> 1), key);
        if (id != GE_NONE) value = L.g->slots[id].value;
    }
    uint at = ov_slot(L, si);
    ov_put(L, at + GE_OS_OWNER, owner);
    ov_put(L, at + GE_OS_ID, id);
    ov_put(L, at + GE_OS_STATE, id == GE_NONE ? GE_ACC_NEW : 0u);
    ov_put(L, at + GE_OS_HASH, hash);
    ov_put(L, at + GE_OS_HASH + 1u, GE_NONE);
    ov_store(L, at + GE_OS_KEY, key);
    ov_store(L, at + GE_OS_VALUE, value);
    L.slots = si + 1u;
    ov_link(L, ov_slots(L));
    return si;
}
GE_FN uint slot_get(thread Lane& L, uint owner, U256 key, bool add) {
    uint hash = slot_hash(L, owner, key);
    SameSlot same = {owner, key};
    uint si = ov_find(L, ov_slots(L), hash, same);
    return si != GE_NONE || !add ? si : slot_add(L, owner, key, hash);
}

// EIP-2929 access. `bits` is GE_ACC_BAL when the caller will use the value.
GE_FN uint slot_touch(thread Lane& L, uint ai, U256 key, uint bits, thread bool& cold) {
    uint si = slot_get(L, ai << 1, key, true);
    uint at = ov_slot(L, si) + GE_OS_STATE;
    uint w = ov_state(L, at);
    cold = (w & GE_OV_WARM) == 0;
    if ((~w & bits) != 0) ++L.records;
    if (cold) journal_push(L, GE_J_WARM, at);
    if (cold || (~w & bits) != 0) ov_put(L, at, w | bits | GE_OV_WARM);
    return si;
}
GE_FN uint slot_warm(thread Lane& L, uint ai, U256 key, thread bool& cold) {
    return slot_touch(L, ai, key, GE_ACC_BAL, cold);
}
GE_FN U256 slot_value(thread const Lane& L, uint si) { return ov_load(L, ov_slot(L, si) + GE_OS_VALUE); }
// The value at the start of the transaction (EIP-2200).
GE_FN U256 slot_original(thread const Lane& L, uint si) {
    uint at = ov_slot(L, si);
    bool started = (ov_state(L, at + GE_OS_STATE) & GE_OV_STARTED) != 0;
    return ov_load(L, at + (started ? GE_OS_VALUE0 : GE_OS_VALUE));
}
// True when the last transaction with a change left another value than it found.
GE_FN bool slot_changed(thread const Lane& L, uint at, uint w, U256 value) {
    return (w & (GE_OV_DIRTY | GE_ACC_WRITE)) == GE_OV_DIRTY && !u256_eq(ov_load(L, at + GE_OS_VALUE0), value);
}
GE_FN void slot_write(thread Lane& L, uint si, U256 value) {
    uint at = ov_slot(L, si);
    U256 old = ov_load(L, at + GE_OS_VALUE);
    if (u256_eq(old, value)) return;
    uint w = ov_state(L, at + GE_OS_STATE);
    if ((w & GE_OV_STARTED) == 0) {
        if (slot_changed(L, at, w, old)) w |= GE_ACC_WRITE;
        ov_store(L, at + GE_OS_VALUE0, old);
        ov_put(L, at + GE_OS_STATE, w | GE_OV_STARTED | GE_OV_DIRTY);
    }
    journal_push_old(L, GE_J_VALUE, at + GE_OS_VALUE, old);
    ov_store(L, at + GE_OS_VALUE, value);
}

// ------------------------------------------------------------ transient storage (EIP-1153)
// The value counts only while the state word carries the number of the running transaction.
GE_FN U256 tslot_value(thread const Lane& L, uint si) {
    uint at = ov_slot(L, si);
    bool live = (ov_get(L, at + GE_OS_STATE) >> GE_OV_SEQ) == L.seq;
    return live ? ov_load(L, at + GE_OS_VALUE) : u256_zero();
}
GE_FN U256 tload(thread Lane& L, uint ai, U256 key) {
    uint si = slot_get(L, (ai << 1) | 1u, key, false);
    return si == GE_NONE ? u256_zero() : tslot_value(L, si);
}
GE_FN void tstore(thread Lane& L, uint ai, U256 key, U256 value) {
    uint si = slot_get(L, (ai << 1) | 1u, key, true);
    U256 old = tslot_value(L, si);
    if (u256_eq(old, value)) return;
    uint at = ov_slot(L, si);
    ov_put(L, at + GE_OS_STATE, L.seq << GE_OV_SEQ);
    journal_push_old(L, GE_J_VALUE, at + GE_OS_VALUE, old);
    ov_store(L, at + GE_OS_VALUE, value);
}
#endif
