// The group's private view of accounts and slots. Entries are appended on first use and stay until
// the group ends. An entry has four blocks of eight words; a block is either one U256 (ov_load,
// ov_store) or eight single words (ov_get, ov_put):
//
//          account                                  slot
//   0..7   0..4 address, 5 table id, 6 state,       0 owner, 1 table id, 2 state, 3 hash, 4 cell
//          7 code word of AccountRec
//   8..15  balance                                  key
//   16..23 balance at the start of the transaction  value
//   24..31 24 nonce, 26 nonce at the start,         value at the start of the transaction
//          28 code at the start, 29 hash, 30 cell,
//          31 share of the base balance (rule 13)
//
// Up to GE_OV_SCAN entries are found by comparing hashes one after the other. Larger sets use an
// open-addressing index. An index cell counts only when the entry it names points back to it, so
// stale cells of earlier groups are harmless and the index is never cleared.
#ifndef GE_STATE_OVERLAY_H
#define GE_STATE_OVERLAY_H
#include "state_table.h"

#ifndef GE_OV_SCAN
#define GE_OV_SCAN 8u
#endif

#define GE_OA_ID 5u
#define GE_OA_STATE 6u
#define GE_OA_CODE 7u
#define GE_OA_BAL 8u
#define GE_OA_BAL0 16u
#define GE_OA_NONCE 24u
#define GE_OA_NONCE0 26u
#define GE_OA_CODE0 28u
#define GE_OA_HASH 29u
#define GE_OA_SHARE 31u

#define GE_OS_OWNER 0u         // (account << 1) | transient
#define GE_OS_ID 1u
#define GE_OS_STATE 2u
#define GE_OS_HASH 3u
#define GE_OS_KEY 8u
#define GE_OS_VALUE 16u
#define GE_OS_VALUE0 24u

// State word. Bits 0..8 last for the whole group and are never undone. Bits 9..12 belong to the
// transaction whose number is in bits 13..31, so a new transaction starts cold without a loop.
// GE_ACC_WRITE, _BAL, _CODE, _CODE_WRITE, _NEW and _SPEND keep their values. Slots use GE_ACC_BAL
// for "observed".
#define GE_OV_DIRTY 1u         // some transaction changed the entry, its start values are stored
#define GE_OV_COINBASE 64u     // account: the coinbase, and fees are not credited to it here
#define GE_OV_HOT 0x100u       // account: warm in every transaction (precompile or coinbase)
#define GE_OV_KEEP 0x1ffu
#define GE_OV_WARM 0x200u
#define GE_OV_STARTED 0x400u   // the start values belong to this transaction
#define GE_OV_CREATED 0x800u
#define GE_OV_DESTROYED 0x1000u
#define GE_OV_SEQ 13u
#define GE_OV_SEEN (GE_ACC_BAL | GE_ACC_CODE | GE_ACC_SPEND)

GE_FN uint ov_acct(uint ai) { return GE_OV_HEAD + ai * GE_OV_ENTRY; }
GE_FN uint ov_slot(thread const Lane& L, uint si) {
    return GE_OV_HEAD + (ov_acct_cap(*L.p) + si) * GE_OV_ENTRY;
}
// A state word without the bits of an earlier transaction.
GE_FN uint ov_state(thread const Lane& L, uint at) {
    uint w = ov_get(L, at);
    return (w >> GE_OV_SEQ) == L.seq ? w : (w & GE_OV_KEEP) | (L.seq << GE_OV_SEQ);
}

// ------------------------------------------------------------ finding entries
struct OvSet {
    uint first;  // word of entry 0
    uint count;
    uint hash;   // word of the hash inside an entry, followed by the cell
    uint cells;  // word of index cell 0
    uint mask;
};
GE_FN OvSet ov_accts(thread const Lane& L) {
    uint accts = ov_acct_cap(*L.p);
    uint cells = GE_OV_HEAD + GE_OV_ENTRY * (accts + ov_slot_cap(*L.p));
    return {GE_OV_HEAD, L.accts, GE_OA_HASH, cells, ov_cells(accts) - 1u};
}
GE_FN OvSet ov_slots(thread const Lane& L) {
    uint accts = ov_acct_cap(*L.p);
    uint slots = ov_slot_cap(*L.p);
    uint cells = GE_OV_HEAD + GE_OV_ENTRY * (accts + slots) + ov_cells(accts);
    return {GE_OV_HEAD + GE_OV_ENTRY * accts, L.slots, GE_OS_HASH, cells, ov_cells(slots) - 1u};
}

// The entry behind index cell `at`, or GE_NONE when the cell is free.
GE_FN uint ov_cell(thread const Lane& L, OvSet s, uint at) {
    uint cell = ov_get(L, at);
    uint id = cell & GE_OV_ID;
    if (((cell ^ (L.gen << GE_OV_ID_BITS)) >> GE_OV_ID_BITS) != 0 || id >= s.count) return GE_NONE;
    return ov_get(L, s.first + id * GE_OV_ENTRY + s.hash + 1u) == at ? id : GE_NONE;
}

// Same: a functor, bool operator()(thread const Lane& L, uint id) const compares the full key.
template <typename Same>
GE_FN uint ov_find(thread const Lane& L, OvSet s, uint hash, thread const Same& same) {
    if (s.count <= GE_OV_SCAN) {
        for (uint i = min(s.count, GE_OV_SCAN); i-- > 0;) {
            if (ov_get(L, s.first + i * GE_OV_ENTRY + s.hash) == hash && same(L, i)) return i;
        }
        return GE_NONE;
    }
    for (uint n = 0; n <= s.mask; ++n) {
        uint id = ov_cell(L, s, s.cells + ((hash + n) & s.mask));
        if (id == GE_NONE) break;
        if (ov_get(L, s.first + id * GE_OV_ENTRY + s.hash) == hash && same(L, id)) return id;
    }
    return GE_NONE;
}

GE_FN void ov_link_one(thread Lane& L, OvSet s, uint id) {
    uint entry = s.first + id * GE_OV_ENTRY + s.hash;
    uint hash = ov_get(L, entry);
    for (uint n = 0; n <= s.mask; ++n) {
        uint at = s.cells + ((hash + n) & s.mask);
        if (ov_cell(L, s, at) != GE_NONE) continue;
        ov_put(L, at, (L.gen << GE_OV_ID_BITS) | id);
        ov_put(L, entry + 1u, at);
        return;
    }
}
// Registers the entry that was appended last. The index starts when a set outgrows the scan.
GE_FN void ov_link(thread Lane& L, OvSet s) {
    if (s.count <= GE_OV_SCAN) return;
    if (L.gen == 0) {
        // Bits 0..11 are the generation, bit 12 says that it is set.
        L.gen = ((ov_get(L, 0) + 1u) & 0xfffu) | 0x1000u;
        ov_put(L, 0, L.gen);
    }
    uint from = s.count == GE_OV_SCAN + 1u ? 0u : s.count - 1u;
    for (uint i = from; i < s.count; ++i) ov_link_one(L, s, i);
}
#endif
