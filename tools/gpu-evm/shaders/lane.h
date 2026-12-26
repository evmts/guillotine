// State of one execution lane: a GPU thread that runs the transactions of a group in order.
//
// Registers hold counts and the running transaction. Everything else lives in lane scratch:
//   lane_overlay  accounts and slots as the group sees them, plus two hash indexes
//   lane_journal  undo entries of the running transaction
//   lane_logs     logs of the running transaction, in the format of the log arena
//   lane_code     created code and init code, contiguous per lane
// Scratch starts dirty. No function relies on cleared memory.
#ifndef GE_LANE_H
#define GE_LANE_H
#include "abi.h"
#include "layout.h"
#include "u256.h"
#include "keccak.h"

// ------------------------------------------------------------ scratch sizes
// Words per lane for the caps in Params, each a multiple of 8. The host allocates words * lanes.
#define GE_OV_HEAD 8u          // overlay word 0: index generation of the previous group
#define GE_OV_ENTRY 32u        // words per overlay account or slot
#define GE_OV_ID_BITS 20u      // an index cell is (generation << 20) | entry
#define GE_OV_ID ((1u << GE_OV_ID_BITS) - 1u)

GE_FN uint ge_round8(uint n) { return (n + 7u) & ~7u; }
// The smallest power of two that is at least n.
GE_FN uint ge_pow2(uint n) { return n < 2u ? 1u : 1u << (32u - clz(n - 1u)); }

// At least one entry always exists, so index 0 is a valid result of a function that faults.
GE_FN uint ov_acct_cap(constant Params& p) { return clamp(p.ov_acct_cap, 1u, GE_OV_ID); }
GE_FN uint ov_slot_cap(constant Params& p) { return clamp(p.ov_slot_cap, 1u, GE_OV_ID); }
// Index cells for `cap` entries: at most half of them are in use.
GE_FN uint ov_cells(uint cap) { return max(ge_pow2(cap * 2u), 8u); }

GE_FN uint lane_overlay_words(constant Params& p) {
    uint accts = ov_acct_cap(p);
    uint slots = ov_slot_cap(p);
    return GE_OV_HEAD + GE_OV_ENTRY * (accts + slots) + ov_cells(accts) + ov_cells(slots);
}
GE_FN uint lane_journal_words(constant Params& p) { return ge_round8(p.journal_cap) + 8u * p.journal_cap; }
GE_FN uint lane_log_words(constant Params& p) { return ge_round8(p.lane_log_cap); }
// Code words, bitmap words and room for the headers of a few codes.
GE_FN uint lane_code_words(constant Params& p) {
    return ge_round8(p.lane_code_cap / 4u + p.lane_code_cap / 32u + 128u);
}

// ------------------------------------------------------------ lane
struct Lane {
    constant Gpu* g;
    constant Params* p;
    uint lane;       // scratch lane
    uint group;      // group id, stored in receipts and Access records
    uint tx;         // index of the running transaction
    uint seq;        // number of the running transaction inside the group, from 1
    uint ov;         // overlay words per lane
    uint gen;        // generation of the overlay indexes, 0 while none exists
    uint accts;      // overlay accounts in use
    uint slots;      // overlay slots in use, transient slots included
    uint records;    // overlay entries that were observed
    uint journal;    // journal entries in use
    uint logs;       // log words in use
    uint log_count;  // logs of the running transaction
    uint code;       // lane code words in use
    uint code_keep;  // lane code words that hold deployed code
    uint destroyed;  // accounts to delete at the end of the transaction
    uint coinbase;   // bit 0: this transaction observed the coinbase, bit 1: an earlier one did
    int refund;      // refund counter of the running transaction
    uint steps;      // opcodes of the running transaction, set to 0 by tx_begin
    uint fault;      // GE_ST_UNSUPPORTED_* or GE_ST_RETRY_*, 0 while the group is fine
    uint detail;     // detail of the fault
};

// Starts a group on a lane. Call it once per group.
GE_FN Lane lane_init(constant Gpu& g, constant Params& p, uint lane, uint group) {
    Lane L;
    L.g = &g;
    L.p = &p;
    L.lane = lane;
    L.group = group;
    L.tx = 0;
    L.seq = 0;
    L.ov = lane_overlay_words(p);
    L.gen = 0;
    L.accts = 0;
    L.slots = 0;
    L.records = 0;
    L.journal = 0;
    L.logs = 0;
    L.log_count = 0;
    L.code = 0;
    L.code_keep = 0;
    L.destroyed = 0;
    L.coinbase = 0;
    L.refund = 0;
    L.steps = 0;
    L.fault = 0;
    L.detail = 0;
    return L;
}

// Ends the group. The first fault wins. Every function stays memory safe after a fault, so the
// caller may finish its current step before it looks at L.fault.
GE_FN void lane_fault(thread Lane& L, uint status, uint detail) {
    if (L.fault != 0) return;
    L.fault = status;
    L.detail = detail;
}

// A suspended lane as plain words. g, p and lane are not stored: resume calls lane_init first.
#define GE_LANE_WORDS 19u
GE_FN void lane_pack(thread const Lane& L, thread uint* w) {
    w[0] = L.group;
    w[1] = L.tx;
    w[2] = L.seq;
    w[3] = L.gen;
    w[4] = L.accts;
    w[5] = L.slots;
    w[6] = L.records;
    w[7] = L.journal;
    w[8] = L.logs;
    w[9] = L.log_count;
    w[10] = L.code;
    w[11] = L.code_keep;
    w[12] = L.destroyed;
    w[13] = uint(L.refund);
    w[14] = L.steps;
    w[15] = L.fault;
    w[16] = L.detail;
    w[17] = L.ov;
    w[18] = L.coinbase;
}
GE_FN void lane_unpack(thread Lane& L, thread const uint* w) {
    L.group = w[0];
    L.tx = w[1];
    L.seq = w[2];
    L.gen = w[3];
    L.accts = w[4];
    L.slots = w[5];
    L.records = w[6];
    L.journal = w[7];
    L.logs = w[8];
    L.log_count = w[9];
    L.code = w[10];
    L.code_keep = w[11];
    L.destroyed = w[12];
    L.refund = int(w[13]);
    L.steps = w[14];
    L.fault = w[15];
    L.detail = w[16];
    L.ov = w[17];
    L.coinbase = w[18];
}

// ------------------------------------------------------------ overlay words
GE_FN uint ov_get(thread const Lane& L, uint i) { return L.g->lane_overlay[lane_ix(L.lane, L.ov, i)]; }
GE_FN void ov_put(thread const Lane& L, uint i, uint value) { L.g->lane_overlay[lane_ix(L.lane, L.ov, i)] = value; }
GE_FN U256 ov_load(thread const Lane& L, uint i) { return lane_load(L.g->lane_overlay, L.lane, L.ov, i); }
GE_FN void ov_store(thread const Lane& L, uint i, U256 value) {
    lane_store(L.g->lane_overlay, L.lane, L.ov, i, value);
}
GE_FN ulong ov_get64(thread const Lane& L, uint i) { return ge_join(ov_get(L, i + 1u), ov_get(L, i)); }
GE_FN void ov_put64(thread const Lane& L, uint i, ulong value) {
    ov_put(L, i, uint(value));
    ov_put(L, i + 1u, uint(value >> 32));
}

// ------------------------------------------------------------ shared arenas
// Reserves n units for every active lane with one atomic operation per SIMD group. Returns the
// start of this lane's part.
GE_FN uint lane_reserve(device atomic_uint* counter, uint n) {
    uint before = simd_prefix_exclusive_sum(n);
    uint total = simd_sum(n);
    uint base = 0;
    if (total != 0 && simd_is_first()) base = atomic_fetch_add_explicit(counter, total, memory_order_relaxed);
    return simd_broadcast_first(base) + before;
}
// True when [at, at + n) lies inside an arena of `cap` units.
GE_FN bool lane_fits(uint at, uint n, uint cap) { return at <= cap && n <= cap - at; }
#endif
