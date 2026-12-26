// Undo journal of the running transaction. An entry is a meta word (kind << 28 | overlay word) and
// a U256 with the old value. tx_begin empties the journal: nothing is undone across transactions.
#ifndef GE_STATE_JOURNAL_H
#define GE_STATE_JOURNAL_H
#include "state_overlay.h"

// Kinds 1..4 clear the state bit 0x100 << kind.
#define GE_J_MARK 0u
#define GE_J_WARM 1u
#define GE_J_CREATED 3u
#define GE_J_DESTROYED 4u
#define GE_J_VALUE 5u   // a U256: balance or slot value
#define GE_J_NONCE 6u   // two words
#define GE_J_CODE 7u    // one word
#define GE_J_AT 0x0fffffffu

GE_FN uint journal_meta(thread const Lane& L, uint i) {
    return L.g->lane_journal[lane_ix(L.lane, lane_journal_words(*L.p), i)];
}
GE_FN uint journal_old(thread const Lane& L, uint i) { return ge_round8(L.p->journal_cap) + 8u * i; }

GE_FN bool journal_push(thread Lane& L, uint kind, uint at) {
    if (L.journal >= L.p->journal_cap) {
        lane_fault(L, GE_ST_RETRY_JOURNAL, L.journal);
        return false;
    }
    L.g->lane_journal[lane_ix(L.lane, lane_journal_words(*L.p), L.journal)] = (kind << 28) | at;
    ++L.journal;
    return true;
}
GE_FN void journal_push_old(thread Lane& L, uint kind, uint at, U256 old) {
    if (!journal_push(L, kind, at)) return;
    lane_store(L.g->lane_journal, L.lane, lane_journal_words(*L.p), journal_old(L, L.journal - 1u), old);
}

// Opens a call frame. The result goes to state_revert or state_commit.
GE_FN uint state_mark(thread Lane& L) {
    uint mark = L.journal;
    U256 v = u256_zero();
    v.l[0] = uint(L.refund);
    v.l[1] = L.logs;
    v.l[2] = L.log_count;
    v.l[3] = L.code;
    v.l[4] = L.code_keep;
    v.l[5] = L.destroyed;
    journal_push_old(L, GE_J_MARK, 0, v);
    return mark;
}

GE_FN void journal_undo(thread Lane& L, uint i) {
    uint meta = journal_meta(L, i);
    uint kind = meta >> 28;
    uint at = meta & GE_J_AT;
    if (kind == GE_J_MARK) return;
    if (kind < GE_J_VALUE) {
        ov_put(L, at, ov_get(L, at) & ~(0x100u << kind));
        return;
    }
    U256 old = lane_load(L.g->lane_journal, L.lane, lane_journal_words(*L.p), journal_old(L, i));
    if (kind == GE_J_VALUE) {
        ov_store(L, at, old);
        return;
    }
    ov_put(L, at, old.l[0]);
    if (kind == GE_J_NONCE) ov_put(L, at + 1u, old.l[1]);
}

// Undoes everything since state_mark: balances, nonces, code, warm flags, slots, transient storage,
// created and destroyed flags, the refund counter, logs and lane code.
GE_FN void state_revert(thread Lane& L, uint mark) {
    if (mark >= L.journal) return;
    for (uint i = L.journal; i-- > mark;) journal_undo(L, i);
    U256 v = lane_load(L.g->lane_journal, L.lane, lane_journal_words(*L.p), journal_old(L, mark));
    L.refund = int(v.l[0]);
    L.logs = v.l[1];
    L.log_count = v.l[2];
    L.code = v.l[3];
    L.code_keep = v.l[4];
    L.destroyed = v.l[5];
    L.journal = mark;
}

// Optional, for a frame that succeeded: drops the mark when the frame changed nothing.
GE_FN void state_commit(thread Lane& L, uint mark) {
    if (L.journal == mark + 1u) L.journal = mark;
}
#endif
