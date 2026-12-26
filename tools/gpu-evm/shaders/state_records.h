// End of a group: created code goes to the code tables, then every observed location becomes one
// Access record. A group that hit a lane limit leaves only a counter and the receipt of the
// transaction that hit it. A group with an unsupported transaction also leaves its records: they
// tell whether the refusal holds in block order (DESIGN.md, rule 7).
#ifndef GE_STATE_RECORDS_H
#define GE_STATE_RECORDS_H
#include "state.h"

// GE_MUTANT 1 forgets the writes of earlier transactions: a location counts as written when its
// final value differs from the base state. Only tests/differential_mutant.metal sets it, to show
// that the differential tests notice.
#ifndef GE_MUTANT
#define GE_MUTANT 0
#endif

GE_FN void lane_count(thread const Lane& L, uint counter) {
    atomic_fetch_add_explicit(&L.g->counters[counter], 1u, memory_order_relaxed);
}

// Copies a lane code into the tables. Returns its CodeRec id.
GE_FN uint code_install(thread Lane& L, uint code) {
    device uint* b = code_block(L, code);
    uint len = b[GE_LC_LEN];
    uint words = code_words(len) + GE_LC_PAD;
    uint bitmap = (len >> 5) + 1u;
    uint id = lane_reserve(&L.g->counters[GE_CT_CODES], 1u);
    uint off = lane_reserve(&L.g->counters[GE_CT_CODE_BYTES], words * 4u);
    uint jump = lane_reserve(&L.g->counters[GE_CT_JUMP_WORDS], bitmap);
    bool fits = lane_fits(id, 1u, min(L.p->code_cap, GE_CODE_MASK)) &&
                lane_fits(off, words * 4u, L.p->code_bytes_cap) && lane_fits(jump, bitmap, L.p->jump_words_cap);
    // Record 0 is the empty code and offsets are word aligned. Anything else is a broken counter.
    if (!fits || id == 0 || (off & 3u) != 0) {
        lane_fault(L, GE_ST_RETRY_CODE, len);
        return 0;
    }
    U256 hash = code_hash(L, code);
    device uint* to = L.g->code + (off >> 2);
    for (uint i = 0; i < words; ++i) to[i] = b[GE_LC_HEAD + i];
    device uint* marks = L.g->jumpdests + jump;
    for (uint i = 0; i < bitmap; ++i) marks[i] = b[GE_LC_HEAD + words + i];
    device CodeRec& r = L.g->codes[id];
    r.off = off;
    r.len = len;
    r.jumpdests = jump;
    r.jit = 0;
    r.hash = hash;
    r.flags = 0;
    r.reserved[0] = 0;
    r.reserved[1] = 0;
    r.reserved[2] = 0;
    return id;
}
// Replaces lane code ids by table ids. An account with lane code was created by this group.
GE_FN void group_install(thread Lane& L) {
    if (L.code_keep == 0) return;
    for (uint i = 0; i < L.accts; ++i) {
        uint at = ov_acct(i) + GE_OA_CODE;
        uint code = ov_get(L, at);
        if ((code & GE_CODE_LANE) != 0 && L.fault == 0) ov_put(L, at, code_install(L, code));
    }
}

// The running transaction raised a fault: what it changed is not a write.
GE_FN bool record_open(thread const Lane& L, uint w) {
    return L.fault != 0 && (w & GE_OV_STARTED) != 0 && (w >> GE_OV_SEQ) == L.seq;
}
// An account has one record: exact (GE_ACC_BAL, with GE_ACC_WRITE when some transaction left it
// changed), or the change of its balance as GE_ACC_SPEND, GE_ACC_PAY or GE_ACC_ADD (DESIGN.md, rules 10,
// 11 and 13). A touched nonce needs SPEND, whatever else the group asked.
GE_FN uint record_acct(thread const Lane& L, uint ai, uint to) {
    uint at = ov_acct(ai);
    U256 head = ov_load(L, at);
    uint raw = head.l[GE_OA_STATE];
    if ((raw & GE_OV_SEEN) == 0) return to;
    uint id = head.l[GE_OA_ID];
    uint code = head.l[GE_OA_CODE];
    U256 value = ov_load(L, at + GE_OA_BAL);
    U256 tail = ov_load(L, at + GE_OA_NONCE);
    uint w;
#if GE_MUTANT == 1
    AccountRec r = L.g->accts[id == GE_NONE ? 0u : id];
    ulong nonce = id == GE_NONE ? 0ul : ge_join(r.nonce[1], r.nonce[0]);
    U256 base0 = id == GE_NONE ? u256_zero() : r.balance;
    bool same = u256_eq(value, base0) && ge_join(tail.l[1], tail.l[0]) == nonce;
    w = raw & ~(GE_ACC_WRITE | GE_ACC_CODE_WRITE);
    if (!same) w |= GE_ACC_WRITE;
    if (code != (id == GE_NONE ? 0u : r.code)) w |= GE_ACC_CODE_WRITE;
#else
    w = raw;
    if (!record_open(L, raw) && (raw & GE_OV_DIRTY) != 0) {
        if ((raw & GE_ACC_WRITE) == 0) {
            bool same = u256_eq(value, ov_load(L, at + GE_OA_BAL0)) &&
                        tail.l[0] == tail.l[2] && tail.l[1] == tail.l[3];
            if (!same) w |= GE_ACC_WRITE;
        }
        if (code != tail.l[4]) w |= GE_ACC_CODE_WRITE;
    }
#endif
    uint kind = w & (GE_ACC_CODE | GE_ACC_CODE_WRITE | GE_ACC_NEW);
    U256 key = u256_zero();
    uint share = tail.l[7];
    if ((w & GE_ACC_BAL) != 0) {
        kind |= w & (GE_ACC_BAL | GE_ACC_WRITE);
    } else if ((w & (GE_ACC_SPEND | GE_ACC_WRITE)) != 0 || share != 0) {
        U256 base = id == GE_NONE ? u256_zero() : L.g->accts[id].balance;
        value = u256_sub(value, base);
        if ((w & GE_ACC_SPEND) != 0) {
            kind |= GE_ACC_SPEND;
        } else if (share != 0) {
            kind |= GE_ACC_PAY;
            key.l[3] = share;
            key.l[4] = pay_budget(base);
        } else {
            kind |= GE_ACC_ADD;
        }
    }
    device Access& a = L.g->access[to];
    a.kind = kind;
    a.group = L.group;
    a.id = id;
    a.addr = Addr{{head.l[0], head.l[1], head.l[2], head.l[3], head.l[4]}};
    key.l[0] = tail.l[0];
    key.l[1] = tail.l[1];
    key.l[2] = code;
    a.key = key;
    a.value = value;
    return to + 1u;
}
GE_FN uint record_slot(thread const Lane& L, uint si, uint to) {
    uint at = ov_slot(L, si);
    U256 head = ov_load(L, at);
    uint w = head.l[GE_OS_STATE];
    if ((w & GE_OV_SEEN) == 0) return to;
    uint id = head.l[GE_OS_ID];
    U256 value = ov_load(L, at + GE_OS_VALUE);
#if GE_MUTANT == 1
    U256 base = id == GE_NONE ? u256_zero() : L.g->slots[id].value;
    w = u256_eq(value, base) ? w & ~GE_ACC_WRITE : w | GE_ACC_WRITE;
#else
    if (!record_open(L, w) && slot_changed(L, at, w, value)) w |= GE_ACC_WRITE;
#endif
    device Access& a = L.g->access[to];
    a.kind = GE_ACC_SLOT | (w & (GE_ACC_WRITE | GE_ACC_NEW));
    a.group = L.group;
    a.id = id;
    a.addr = acct_addr(L, head.l[GE_OS_OWNER] >> 1);
    a.key = ov_load(L, at + GE_OS_KEY);
    a.value = value;
    return to + 1u;
}

GE_FN void group_records(thread Lane& L) {
    uint n = L.records;
    uint at = lane_reserve(&L.g->counters[GE_CT_ACCESS], n);
    if (n == 0) return;
    if (!lane_fits(at, n, L.p->access_cap)) {
        lane_fault(L, GE_ST_RETRY_ACCESS, n);
        return;
    }
    for (uint i = 0; i < L.accts; ++i) at = record_acct(L, i, at);
    for (uint i = 0; i < L.slots; ++i) at = record_slot(L, i, at);
    if (L.coinbase != 0) lane_count(L, GE_CT_COINBASE);
}

GE_FN void receipt_put(thread const Lane& L, Receipt r) {
    r.group = L.group | ((L.coinbase & 1u) != 0 ? GE_RC_COINBASE : 0u);
    L.g->receipts[L.tx] = r;
}
GE_FN Receipt receipt_new(uint status) {
    Receipt r;
    r.status = status;
    r.gas_used = 0;
    r.gas_refund = 0;
    r.out_off = 0;
    r.out_len = 0;
    r.log_off = 0;
    r.log_count = 0;
    r.log_words = 0;
    GE_UNROLL for (uint i = 0; i < 5u; ++i) r.created.w[i] = 0;
    r.steps = 0;
    r.detail = 0;
    r.group = 0;
    return r;
}

// Ends a group. Every lane of the SIMD group that ran a group calls it once.
GE_FN void group_end(thread Lane& L) {
    bool refused = L.fault >= GE_ST_UNSUPPORTED_FIRST && L.fault < GE_ST_RETRY_FIRST;
    if (refused) state_revert(L, 0);
    if (L.fault == 0) group_install(L);
    if (L.fault == 0 || refused) group_records(L);
    if (L.fault == 0) return;
    lane_count(L, L.fault < GE_ST_RETRY_FIRST ? GE_CT_UNSUPPORTED : GE_CT_RETRY);
    Receipt r = receipt_new(L.fault);
    r.detail = L.detail;
    receipt_put(L, r);
}
#endif
