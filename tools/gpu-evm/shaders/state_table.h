// Lookups in the base state. The tables do not change while an execution kernel runs.
#ifndef GE_STATE_TABLE_H
#define GE_STATE_TABLE_H
#include "lane.h"

// The id in an index cell when its tag matches, GE_NONE otherwise. Cells of keys that a settle
// pass has not finished (GE_IX_PENDING) never match.
GE_FN uint table_id(uint cell, uint hash) {
    return (cell >> 24) == ((hash >> 24) & 127u) ? (cell & GE_IX_ID_MASK) - 1u : GE_NONE;
}

// Record of an account, or GE_NONE.
GE_FN uint table_acct(constant Gpu* g, constant Params* p, uint hash, Addr addr) {
    device const uint* index = (device const uint*)g->acct_index;
    for (uint n = 0; n < GE_PROBE_MAX; ++n) {
        uint cell = index[(hash + n) & p->acct_mask];
        if (cell == 0) break;
        uint id = table_id(cell, hash);
        if (id < p->acct_cap && addr_eq(g->accts[id].addr, addr)) return id;
    }
    return GE_NONE;
}

// Record of a storage slot, or GE_NONE.
GE_FN uint table_slot(constant Gpu* g, constant Params* p, uint hash, Addr addr, U256 key) {
    device const uint* index = (device const uint*)g->slot_index;
    for (uint n = 0; n < GE_PROBE_MAX; ++n) {
        uint cell = index[(hash + n) & p->slot_mask];
        if (cell == 0) break;
        uint id = table_id(cell, hash);
        if (id < p->slot_cap && u256_eq(g->slots[id].key, key) && addr_eq(g->slots[id].addr, addr)) return id;
    }
    return GE_NONE;
}
#endif
