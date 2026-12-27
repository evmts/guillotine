// Settle kernels and the native-transfer GPU fast path.
//
// General speculative settlement:
//   chain   first kernel of a batch queued behind a previous in-flight batch
//   turn    between two exec runs: did the run finish its groups?
//   claim   fuses plan + claim + assign: validates counters, marks cells, claims & creates new keys
//   mark    publishes table ids and marks cells for compacted new keys only
//   check   every record compares its cells with its own group
//   commit  fuses gate + commit + contiguous-chunk fees and receipt log/output sizing
//
// Native-transfer fast path (round 1 parallel, empty calldata/access list):
//   xfer_prepare  verifies full EVM eligibility + sender uniqueness on GPU, resolves/creates recipients
//   xfer_commit   publishes fresh index entries, applies balance deltas, nonces, receipts and chunk fees
//
// No thread waits for another thread. A kernel only reads what an earlier dispatch finished, or
// atomic words. The protocol: DESIGN.md (Correctness rules) and abi.h.
#include "abi.h"
#include "u256.h"

// Host mirror of Settle, Control and FeePart: engine_kernels.zig.
struct Settle {              // buffer(1) of every settle kernel, 29 words
    uint seed;               // 0  hash seed of both indexes
    uint acct_mask;          // 1
    uint slot_mask;          // 2
    uint acct_cap;           // 3
    uint slot_cap;           // 4
    uint epoch;              // 5  epoch << GE_CELL_SHIFT
    uint access_cap;         // 6
    uint log_cap;            // 7
    uint out_cap;            // 8
    uint code_cap;           // 9
    uint code_bytes_cap;     // 10
    uint jump_words_cap;     // 11
    uint pair_cap;           // 12
    uint flags;              // 13 GE_SF_*
    uint tx_first;           // 14
    uint tx_count;           // 15
    uint group_count;        // 16 groups of the exec run that just ended
    uint next_groups;        // 17 threadgroups of the exec run that follows
    uint width;              // 18 threads per threadgroup of the kernels that visit the records
    uint base_fee[4];        // 19
    uint fork;               // 23 GE_FORK_*
    Addr coinbase;           // 24 native transfers must check the fee recipient too
};
#define GE_SF_STALE 1u       // some groups are dead: look at the live words
#define GE_SF_HOLD 2u        // detect conflicts but never commit
#define GE_SF_UNDO 4u        // commit leaves the old values in the records
#define GE_SF_SERIAL 8u      // coinbase access is allowed

struct Control {             // spare[2], 32 words
    uint exec[3];            // 0  threadgroups of the next exec run
    uint stalled;            // 3  an exec run stopped before it finished its groups
    uint records[3];         // 4  threadgroups over the records
    uint total;              // 7  number of records
    uint fresh[3];           // 8  threadgroups over compacted fresh keys, 0 when none
    uint run;                // 11 finished exec runs
    uint commit[3];          // 12 threadgroups of commit (covers records and fee chunks)
    uint overflow;           // 15 an arena was too small
    uint accts;              // 16 table entries before this round, written by the host
    uint slots;              // 17
    uint fresh_accts;        // 18 records with an absent account
    uint fresh_slots;        // 19 records with an absent slot
    uint broken;             // 20 the batch before this one was not committed: nothing ran
    uint first_groups;       // 21 threadgroups of the first exec run
    device atomic_uint* previous;  // 22 counters of the batch before this one
    uint payees_used;        // 24 1 when Payee table behind Control was touched
    uint xfer_fallback;      // 25 1 when native-transfer fast path fell back to interpreter
    uint in_stalled;         // 26 stalled state entering claim (read-only during claim)
    uint fresh_count;        // 27 compacted fresh key count in fresh_ids
    device uint* fresh_ids;  // 28 compacted record indices for assign/mark
    uint block_gas[2];       // 30 block gas limit for xfer_prepare
};
// Accounts that several groups pay from (DESIGN.md, rule 13), behind Control in the same buffer. The host
// clears the table before every launch. No entry is freed, so all payers of an account find the same.
struct Payee {
    atomic_uint account;     // table id + 1, 0 is free
    atomic_uint sum;         // shares of the payers so far
    atomic_uint over;        // 1: together they need more than the budget
    atomic_uint last;        // one of the payers
};
#define GE_PAYEES 512u
#define GE_PAYEE_PROBES 8u
struct FeePart {             // spare[3], 20 words, one per 256-tx chunk
    ulong fee[5];            // sums of the 32-bit limbs of gas * tip
    ulong gas;
    ulong steps;
    uint logs;
    uint topics;
    uint bytes;
    uint corrupt;
    uint executed;
    uint reserved;
};
static_assert(sizeof(Settle) == 116 && sizeof(Control) == 128 && sizeof(FeePart) == 80,
              "engine_kernels.zig has the same layout");

// Bits of counters[GE_CT_FAULT].
#define GE_FAULT_PROBE 1u    // a key found no place within GE_PROBE_MAX index entries
#define GE_FAULT_FULL 2u     // the tables have no room for the new keys
#define GE_FAULT_RECORD 4u   // an Access record names a table entry that does not exist
#define GE_XFER_NO_CREDIT (GE_NONE - 1u)
#define GE_XFER_FRESH_BIT 0x80000000u
#define GE_XFER_GAS_CAP 16777216u

static device Control& control_of(constant Gpu& g) { return *(device Control*)g.spare[2]; }

static uint count_of(constant Gpu& g, uint i) {
    return atomic_load_explicit(&g.counters[i], memory_order_relaxed);
}

static void raise(constant Gpu& g, uint fault) {
    atomic_fetch_or_explicit(&g.counters[GE_CT_FAULT], fault, memory_order_relaxed);
}

static bool alive(constant Gpu& g, constant Settle& s, uint group) {
    return (s.flags & GE_SF_STALE) == 0u || g.spare[0][group & GE_CELL_MASK] != 0u;
}

static ulong simd_sum_u64(ulong v) {
    for (ushort d = 16u; d >= 1u; d >>= 1) {
        uint2 w = as_type<uint2>(v);
        w.x = simd_shuffle_down(w.x, d);
        w.y = simd_shuffle_down(w.y, d);
        v += as_type<ulong>(w);
    }
    return v;
}

// ------------------------------------------------------------------------------- sizes
static bool finished(constant Gpu& g, constant Settle& s, device Control& c) {
    return c.in_stalled == 0u && count_of(g, GE_CT_SUSPENDED) == 0u && count_of(g, GE_CT_NEXT) >= s.group_count;
}

static void size_to(device uint* size, uint groups) {
    size[0] = groups;
    size[1] = 1u;
    size[2] = 1u;
}

// A queued batch starts from the table counts of the batch before it. If that batch did not commit,
// this one must not run on a state that is going to change.
kernel void chain(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]]) {
    device Control& c = control_of(g);
    device atomic_uint* previous = c.previous;
    bool ready = atomic_load_explicit(&previous[GE_CT_COMMITTED], memory_order_relaxed) != 0u;
    for (uint i = GE_CT_ACCTS; i <= GE_CT_JUMP_WORDS && ready; ++i) {
        uint n = atomic_load_explicit(&previous[i], memory_order_relaxed);
        atomic_store_explicit(&g.counters[i], n, memory_order_relaxed);
    }
    if (ready) {
        c.accts = count_of(g, GE_CT_ACCTS);
        c.slots = count_of(g, GE_CT_SLOTS);
    }
    c.broken = ready ? 0u : 1u;
    c.in_stalled = c.broken;
    c.stalled = c.broken;
    size_to(c.exec, ready ? c.first_groups : 0u);
}

kernel void turn(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]]) {
    device Control& c = control_of(g);
    bool done = finished(g, s, c);
    c.in_stalled = done ? 0u : 1u;
    c.stalled = c.in_stalled;
    c.run += done ? 1u : 0u;
    size_to(c.exec, done ? s.next_groups : 0u);
    if (done) atomic_store_explicit(&g.counters[GE_CT_NEXT], 0u, memory_order_relaxed);
}

// ------------------------------------------------------------------------------- cells
static void pair_up(constant Gpu& g, constant Settle& s, uint group, uint other) {
    uint n = atomic_fetch_add_explicit(&g.counters[GE_CT_CONFLICTS], 1u, memory_order_relaxed);
    if (n >= s.pair_cap) return;
    g.spare[1][2u * n] = group;
    g.spare[1][2u * n + 1u] = other;
}

// `cell` names a group of this epoch that is not `group`.
static bool foreign(constant Settle& s, uint cell, uint group) {
    return (cell & ~GE_CELL_MASK) == s.epoch && (cell & GE_CELL_MASK) != group;
}

// Writers of one location form a chain: each one learns the previous writer of this epoch.
static void write_cell(constant Gpu& g, constant Settle& s, device atomic_uint* cell, uint group) {
    uint last = atomic_exchange_explicit(cell, s.epoch | group, memory_order_relaxed);
    if (foreign(s, last, group)) pair_up(g, s, group, last & GE_CELL_MASK);
}

// Any group of the set is enough here, so a popular account costs one store, not one per group.
static void touch_cell(constant Settle& s, device atomic_uint* cell, uint group) {
    uint last = atomic_load_explicit(cell, memory_order_relaxed);
    if ((last & ~GE_CELL_MASK) != s.epoch) atomic_store_explicit(cell, s.epoch | group, memory_order_relaxed);
}

static void match_cell(constant Gpu& g, constant Settle& s, device atomic_uint* cell, uint group) {
    uint last = atomic_load_explicit(cell, memory_order_relaxed);
    if (foreign(s, last, group)) pair_up(g, s, group, last & GE_CELL_MASK);
}

// The budget entry of an account, or null when the table has no place for it.
static device Payee* payee_of(constant Gpu& g, uint id) {
    atomic_store_explicit((device atomic_uint*)&control_of(g).payees_used, 1u, memory_order_relaxed);
    device Payee* table = (device Payee*)(&control_of(g) + 1);
    uint home = (id * 0x9e3779b1u) >> 23, n = 0u;
    for (uint tries = 0; tries < 8u * GE_PAYEE_PROBES && n < GE_PAYEE_PROBES; ++tries) {
        device Payee* entry = &table[(home + n) % GE_PAYEES];
        uint owner = atomic_load_explicit(&entry->account, memory_order_relaxed);
        if (owner == 0u && atomic_compare_exchange_weak_explicit(&entry->account, &owner, id + 1u,
                                                                 memory_order_relaxed, memory_order_relaxed)) {
            return entry;
        }
        if (owner == id + 1u) return entry;
        if (owner != 0u) n += 1u;
    }
    return nullptr;
}

// Payers commute while their shares fit into the budget. One payer alone always does, because its
// answers were true on the base state. A payer without an entry behaves like SPEND.
static void mark_payer(constant Gpu& g, constant Settle& s, device const U256& key, uint group, uint id) {
    device atomic_uint* cells = g.acct_cells + id * GE_CELL_ACCT;
    device Payee* entry = payee_of(g, id);
    if (entry == nullptr) return write_cell(g, s, &cells[GE_CELL_BAL], group);
    touch_cell(s, &cells[GE_CELL_ADD], group);
    uint share = key.l[3], budget = key.l[4];
    if (share == 0u) return;
    atomic_store_explicit(&entry->last, group, memory_order_relaxed);
    uint old = atomic_fetch_add_explicit(&entry->sum, share, memory_order_relaxed);
    if (old != 0u && (old > budget || share > budget - old)) {
        atomic_store_explicit(&entry->over, 1u, memory_order_relaxed);
    }
}

static void check_payer(constant Gpu& g, constant Settle& s, device const U256& key, uint group, uint id) {
    device Payee* entry = payee_of(g, id);
    if (entry == nullptr) return;
    device atomic_uint* cells = g.acct_cells + id * GE_CELL_ACCT;
    match_cell(g, s, &cells[GE_CELL_SEEN], group);
    match_cell(g, s, &cells[GE_CELL_BAL], group);
    if (key.l[3] == 0u || atomic_load_explicit(&entry->over, memory_order_relaxed) == 0u) return;
    uint last = atomic_load_explicit(&entry->last, memory_order_relaxed);
    if (last != group) pair_up(g, s, group, last);
}

static void mark_record(constant Gpu& g, constant Settle& s, uint i, uint kind, uint group, uint id) {
    if (id >= ((kind & GE_ACC_SLOT) != 0u ? s.slot_cap : s.acct_cap)) {
        raise(g, GE_FAULT_RECORD);
        return;
    }
    if (kind & GE_ACC_SLOT) {
        if (kind & GE_ACC_WRITE) write_cell(g, s, &g.slot_cells[id], group);
        return;
    }
    device atomic_uint* cells = g.acct_cells + id * GE_CELL_ACCT;
    if (kind & (GE_ACC_WRITE | GE_ACC_SPEND)) write_cell(g, s, &cells[GE_CELL_BAL], group);
    if (kind & (GE_ACC_WRITE | GE_ACC_BAL)) touch_cell(s, &cells[GE_CELL_SEEN], group);
    if (kind & GE_ACC_ADD) touch_cell(s, &cells[GE_CELL_ADD], group);
    if (kind & GE_ACC_PAY) mark_payer(g, s, g.access[i].key, group, id);
    if (kind & GE_ACC_CODE_WRITE) write_cell(g, s, &cells[GE_CELL_CODE], group);
}

// ------------------------------------------------------------------------------ new keys
static bool same_addr(device const Addr& a, device const Addr& b) {
    uint d = 0;
    GE_UNROLL for (uint i = 0; i < 5u; ++i) d |= a.w[i] ^ b.w[i];
    return d == 0u;
}

static bool same_key(device const U256& a, device const U256& b) {
    uint d = 0;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) d |= a.l[i] ^ b.l[i];
    return d == 0u;
}

// Compares record `r` with the key behind a used index entry.
static bool same_entry(constant Gpu& g, device const Access& r, uint entry) {
    uint id = (entry & GE_IX_ID_MASK) - 1u;
    bool slot = (r.kind & GE_ACC_SLOT) != 0u;
    if (entry & GE_IX_PENDING) {
        device const Access& o = g.access[id];
        return same_addr(o.addr, r.addr) && (!slot || same_key(o.key, r.key));
    }
    if (slot) return same_addr(g.slots[id].addr, r.addr) && same_key(g.slots[id].key, r.key);
    return same_addr(g.accts[id].addr, r.addr);
}

// Finds or creates the index entry of a new key and returns its position, GE_NONE on failure.
// Sets `is_owner` when this thread inserted the pending entry.
static uint claim_key(constant Gpu& g, constant Settle& s, uint i, thread bool& is_owner) {
    is_owner = false;
    device const Access& r = g.access[i];
    bool slot = (r.kind & GE_ACC_SLOT) != 0u;
    device atomic_uint* index = slot ? g.slot_index : g.acct_index;
    uint mask = slot ? s.slot_mask : s.acct_mask;
    uint hash = slot ? ge_hash_slot(s.seed, r.addr, r.key) : ge_hash_addr(s.seed, r.addr);
    uint tag = (hash >> 24) & 127u;
    uint mine = GE_IX_PENDING | (tag << 24) | (i + 1u);
    uint n = 0u;
    for (uint tries = 0; tries < 4u * GE_PROBE_MAX && n < GE_PROBE_MAX; ++tries) {
        uint at = (hash + n) & mask;
        uint entry = atomic_load_explicit(&index[at], memory_order_relaxed);
        if (entry == 0u) {
            if (atomic_compare_exchange_weak_explicit(&index[at], &entry, mine, memory_order_relaxed,
                                                      memory_order_relaxed)) {
                is_owner = true;
                return at;
            }
            if (entry == 0u) continue;
        }
        if (((entry >> 24) & 127u) == tag && same_entry(g, r, entry)) return at;
        n += 1u;
    }
    return GE_NONE;
}

static void create(constant Gpu& g, uint i, uint id, bool slot) {
    device const Access& r = g.access[i];
    if (slot) {
        SlotRec made;
        made.addr = r.addr;
        GE_UNROLL for (uint k = 0; k < 3u; ++k) made.reserved[k] = 0u;
        made.key = r.key;
        GE_UNROLL for (uint k = 0; k < 8u; ++k) made.value.l[k] = 0u;
        g.slots[id] = made;
        return;
    }
    AccountRec made;
    made.addr = r.addr;
    made.code = 0u;
    made.nonce[0] = made.nonce[1] = 0u;
    GE_UNROLL for (uint k = 0; k < 8u; ++k) made.balance.l[k] = 0u;
    g.accts[id] = made;
}

// One number per thread that asks, reserved with one atomic operation per SIMD group.
static uint take(device atomic_uint* counter, bool ask) {
    uint n = simd_sum(uint(ask)), before = simd_prefix_exclusive_sum(uint(ask)), base = 0u;
    if (simd_is_first() && n != 0u) base = atomic_fetch_add_explicit(counter, n, memory_order_relaxed);
    return simd_broadcast_first(base) + before;
}

// Fuses plan + claim + assign: validates counters, marks existing keys, claims & creates new keys,
// and compacts (record_idx, index_slot) pairs into Control.fresh_ids for `mark`.
kernel void claim(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                  uint tid [[thread_position_in_grid]], uint grid [[threads_per_grid]]) {
    device Control& c = control_of(g);
    bool done = finished(g, s, c);
    uint raw_total = count_of(g, GE_CT_ACCESS);
    bool fits = raw_total <= s.access_cap && count_of(g, GE_CT_LOG) <= s.log_cap
        && count_of(g, GE_CT_OUT) <= s.out_cap && count_of(g, GE_CT_CODES) <= s.code_cap
        && count_of(g, GE_CT_CODE_BYTES) <= s.code_bytes_cap
        && count_of(g, GE_CT_JUMP_WORDS) <= s.jump_words_cap;
    uint total = done && fits ? raw_total : 0u;
    if (tid == 0u) {
        c.stalled = done ? 0u : 1u;
        c.run += done ? 1u : 0u;
        c.overflow = fits ? 0u : 1u;
        c.total = total;
        uint rec_tgs = (total + s.width - 1u) / s.width;
        size_to(c.records, rec_tgs);
        uint fee_tgs = (s.tx_count + 255u) >> 8;
        if (done && fits) {
            size_to(c.commit, max(rec_tgs, max(fee_tgs, 1u)));
        } else {
            size_to(c.commit, 0u);
            atomic_store_explicit(&g.counters[GE_CT_COMMITTED], 0u, memory_order_relaxed);
        }
    }
    if (!done || !fits || total == 0u) return;
    uint total_aligned = (total + 31u) & ~31u;
    for (uint i = tid; i < total_aligned; i += grid) {
        bool active = i < total;
        uint kind = 0u, group = 0u;
        bool live = false;
        if (active) {
            kind = g.access[i].kind;
            group = g.access[i].group;
            live = alive(g, s, group);
        }
        bool fresh = live && (kind & GE_ACC_NEW) != 0u;
        if (live && !fresh) mark_record(g, s, i, kind, group, g.access[i].id);
        uint fresh_n = simd_sum(uint(fresh));
        if (fresh_n != 0u) {
            uint before = simd_prefix_exclusive_sum(uint(fresh));
            uint slots = simd_sum(uint(fresh && (kind & GE_ACC_SLOT) != 0u));
            uint accts = fresh_n - slots;
            uint pos = 0u;
            if (simd_is_first()) {
                pos = atomic_fetch_add_explicit((device atomic_uint*)&c.fresh_count, fresh_n, memory_order_relaxed);
                if (accts != 0u) {
                    atomic_fetch_add_explicit((device atomic_uint*)&c.fresh_accts, accts, memory_order_relaxed);
                }
                if (slots != 0u) {
                    atomic_fetch_add_explicit((device atomic_uint*)&c.fresh_slots, slots, memory_order_relaxed);
                }
                uint tg = (pos + fresh_n + s.width - 1u) / s.width;
                atomic_fetch_max_explicit((device atomic_uint*)&c.fresh[0], tg, memory_order_relaxed);
            }
            pos = simd_broadcast_first(pos) + before;
            bool is_owner = false;
            bool slot = fresh && (kind & GE_ACC_SLOT) != 0u;
            if (fresh) {
                uint at = claim_key(g, s, i, is_owner);
                if (at == GE_NONE) raise(g, GE_FAULT_PROBE);
                c.fresh_ids[2u * pos] = i;
                c.fresh_ids[2u * pos + 1u] = at;
            }
            uint acct_id = take(&g.counters[GE_CT_ACCTS], is_owner && !slot);
            uint slot_id = take(&g.counters[GE_CT_SLOTS], is_owner && slot);
            if (is_owner) {
                uint id = slot ? slot_id : acct_id;
                uint cap = slot ? s.slot_cap : s.acct_cap;
                if (id >= cap) {
                    raise(g, GE_FAULT_FULL);
                } else {
                    create(g, i, id, slot);
                    g.access[i].id = id;
                }
            }
        }
    }
}

kernel void mark(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                 uint idx [[thread_position_in_grid]]) {
    device Control& c = control_of(g);
    if (idx >= c.fresh_count || count_of(g, GE_CT_FAULT) != 0u) return;
    uint i = c.fresh_ids[2u * idx];
    uint at = c.fresh_ids[2u * idx + 1u];
    uint kind = g.access[i].kind, group = g.access[i].group;
    device atomic_uint* index = (kind & GE_ACC_SLOT) != 0u ? g.slot_index : g.acct_index;
    uint entry = atomic_load_explicit(&index[at], memory_order_relaxed);
    uint id;
    if ((entry & GE_IX_PENDING) != 0u) {
        uint owner = (entry & GE_IX_ID_MASK) - 1u;
        id = g.access[owner].id;
        if (owner == i) {
            atomic_store_explicit(&index[at], (entry & (127u << 24)) | (id + 1u), memory_order_relaxed);
        } else {
            g.access[i].id = id;
        }
    } else {
        id = (entry & GE_IX_ID_MASK) - 1u;
        g.access[i].id = id;
    }
    g.access[i].kind = kind & ~GE_ACC_NEW;
    mark_record(g, s, i, kind, group, id);
}

// ------------------------------------------------------------------------------ verdict
kernel void check(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                  uint i [[thread_position_in_grid]]) {
    if (i >= control_of(g).total || count_of(g, GE_CT_FAULT) != 0u) return;
    uint kind = g.access[i].kind, group = g.access[i].group, id = g.access[i].id;
    if (!alive(g, s, group)) return;
    if (kind & GE_ACC_SLOT) {
        if ((kind & GE_ACC_WRITE) == 0u) match_cell(g, s, &g.slot_cells[id], group);
        return;
    }
    device atomic_uint* cells = g.acct_cells + id * GE_CELL_ACCT;
    if ((kind & (GE_ACC_BAL | GE_ACC_WRITE)) == GE_ACC_BAL) match_cell(g, s, &cells[GE_CELL_BAL], group);
    if (kind & (GE_ACC_BAL | GE_ACC_WRITE)) match_cell(g, s, &cells[GE_CELL_ADD], group);
    if (kind & GE_ACC_ADD) match_cell(g, s, &cells[GE_CELL_SEEN], group);
    if (kind & GE_ACC_PAY) check_payer(g, s, g.access[i].key, group, id);
    if ((kind & (GE_ACC_CODE | GE_ACC_CODE_WRITE)) == GE_ACC_CODE) match_cell(g, s, &cells[GE_CELL_CODE], group);
}

// ------------------------------------------------------------------------------- commit + fees
static U256 load_u256_fast(device const U256& src_ref) {
    device const packed_uint4* src = (device const packed_uint4*)&src_ref;
    uint4 a = src[0], b = src[1];
    return {{a.x, a.y, a.z, a.w, b.x, b.y, b.z, b.w}};
}

static void add_balance_val(device U256& balance, U256 sum) {
    device atomic_uint* limbs = (device atomic_uint*)&balance;
    uint carry = 0u;
    GE_UNROLL for (uint k = 0; k < 8u; ++k) {
        uint add = sum.l[k] + carry;
        uint over = add < carry ? 1u : 0u;
        if (add != 0u) {
            uint old = atomic_fetch_add_explicit(&limbs[k], add, memory_order_relaxed);
            over |= old + add < old ? 1u : 0u;
        }
        carry = over;
    }
}

static void sub_balance_val(device U256& balance, U256 dec) {
    device atomic_uint* limbs = (device atomic_uint*)&balance;
    uint borrow = 0u;
    GE_UNROLL for (uint k = 0; k < 8u; ++k) {
        uint sub = dec.l[k] + borrow;
        uint under = sub < borrow ? 1u : 0u;
        if (sub != 0u) {
            uint old = atomic_fetch_sub_explicit(&limbs[k], sub, memory_order_relaxed);
            under |= old < sub ? 1u : 0u;
        }
        borrow = under;
    }
}

static void add_balance(device U256& balance, device const U256& sum) {
    add_balance_val(balance, load_u256_fast(sum));
}

static void add_balance_plain_val(device U256& balance, U256 delta) {
    U256 out = u256_add(load_u256_fast(balance), delta);
    device packed_uint4* dst = (device packed_uint4*)&balance;
    dst[0] = packed_uint4(out.l[0], out.l[1], out.l[2], out.l[3]);
    dst[1] = packed_uint4(out.l[4], out.l[5], out.l[6], out.l[7]);
}

static void sub_balance_plain_val(device U256& balance, U256 dec) {
    U256 out = u256_sub(load_u256_fast(balance), dec);
    device packed_uint4* dst = (device packed_uint4*)&balance;
    dst[0] = packed_uint4(out.l[0], out.l[1], out.l[2], out.l[3]);
    dst[1] = packed_uint4(out.l[4], out.l[5], out.l[6], out.l[7]);
}

static void add_balance_plain(device U256& balance, device const U256& sum) {
    add_balance_plain_val(balance, load_u256_fast(sum));
}

static void store_u256_fast(device U256& dst_ref, device const U256& src_ref) {
    device const packed_uint4* src = (device const packed_uint4*)&src_ref;
    device packed_uint4* dst = (device packed_uint4*)&dst_ref;
    dst[0] = src[0];
    dst[1] = src[1];
}

// Stores the final value and leaves the old one in the record when the batch may be undone.
static void swap_word(device uint& table, device uint& record, bool undo) {
    uint value = record;
    if (undo) record = table;
    table = value;
}

// min(max_fee - base_fee, tip); an executed transaction has max_fee >= base_fee.
static void tip_of(device const Tx& tx, constant uint* base, thread uint* out) {
    uint room[4], borrow = 0u;
    GE_UNROLL for (uint k = 0; k < 4u; ++k) {
        ulong d = ulong(tx.max_fee[k]) - ulong(base[k]) - ulong(borrow);
        room[k] = uint(d);
        borrow = uint(d >> 32) & 1u;
    }
    bool less = false, equal = true;
    GE_UNROLL for (uint k = 4u; k-- > 0u;) {
        less = less || (equal && room[k] < tx.tip[k]);
        equal = equal && room[k] == tx.tip[k];
    }
    GE_UNROLL for (uint k = 0; k < 4u; ++k) out[k] = less ? room[k] : tx.tip[k];
}

// Fuses gate + commit + contiguous 256-tx chunk fee & receipt-size reduction.
kernel void commit(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                   uint i [[thread_position_in_grid]], uint lid [[thread_index_in_threadgroup]],
                   uint tg [[threadgroup_position_in_grid]]) {
    threadgroup FeePart tg_parts[8];
    threadgroup ulong tg_bytes[8];

    device Control& c = control_of(g);
    uint dirty = c.stalled | c.overflow | count_of(g, GE_CT_CONFLICTS) | count_of(g, GE_CT_UNSUPPORTED)
        | count_of(g, GE_CT_RETRY) | count_of(g, GE_CT_FAULT) | (s.flags & GE_SF_HOLD);
    if ((s.flags & GE_SF_SERIAL) == 0u) dirty |= count_of(g, GE_CT_COINBASE);
    if (i == 0u) atomic_store_explicit(&g.counters[GE_CT_COMMITTED], dirty == 0u ? 1u : 0u, memory_order_relaxed);
    if (dirty != 0u) return;

    if (i < c.total) {
        device Access& r = g.access[i];
        uint kind = r.kind, id = r.id;
        uint written = GE_ACC_WRITE | GE_ACC_CODE_WRITE | GE_ACC_ADD | GE_ACC_SPEND | GE_ACC_PAY;
        if ((kind & written) != 0u && alive(g, s, r.group)) {
            bool undo = (s.flags & GE_SF_UNDO) != 0u;
            if (kind & GE_ACC_SLOT) {
                if (!undo) store_u256_fast(g.slots[id].value, r.value);
                else {
                    GE_UNROLL for (uint k = 0; k < 8u; ++k) swap_word(g.slots[id].value.l[k], r.value.l[k], true);
                }
            } else {
                if (kind & GE_ACC_SPEND) {
                    uint add_cell = atomic_load_explicit(&g.acct_cells[id * GE_CELL_ACCT + GE_CELL_ADD],
                                                         memory_order_relaxed);
                    if ((add_cell & ~GE_CELL_MASK) != s.epoch) add_balance_plain(g.accts[id].balance, r.value);
                    else add_balance(g.accts[id].balance, r.value);
                } else if (kind & (GE_ACC_ADD | GE_ACC_PAY)) {
                    add_balance(g.accts[id].balance, r.value);
                }
                if (kind & (GE_ACC_WRITE | GE_ACC_SPEND)) {
                    swap_word(g.accts[id].nonce[0], r.key.l[0], undo);
                    swap_word(g.accts[id].nonce[1], r.key.l[1], undo);
                }
                if (kind & GE_ACC_WRITE) {
                    if (!undo) store_u256_fast(g.accts[id].balance, r.value);
                    else {
                        GE_UNROLL for (uint k = 0; k < 8u; ++k) swap_word(g.accts[id].balance.l[k], r.value.l[k], true);
                    }
                }
                if (kind & GE_ACC_CODE_WRITE) swap_word(g.accts[id].code, r.key.l[2], undo);
            }
        }
    }

    uint num_chunks = (s.tx_count + 255u) >> 8;
    if (tg >= num_chunks) return;

    ulong my_fee[5] = {0ul, 0ul, 0ul, 0ul, 0ul};
    ulong my_gas = 0ul;
    ulong my_steps = 0ul;
    ulong my_bytes = 0ul;
    uint my_logs = 0u;
    uint my_topics = 0u;
    uint my_corrupt = 0u;
    uint my_exec = 0u;
    uint n = tg * 256u + lid;
    if (n < s.tx_count) {
        device const Receipt& receipt = g.receipts[s.tx_first + n];
        uint status = receipt.status, gas = receipt.gas_used;
        my_steps = receipt.steps;
        if (status == GE_ST_NONE) {
            my_corrupt = 1u;
        } else {
            ulong out_end = ulong(receipt.out_off) * 4ul + ulong(receipt.out_len);
            ulong log_end = ulong(receipt.log_off) + ulong(receipt.log_words);
            if (out_end > ulong(s.out_cap) * 4ul || log_end > ulong(s.log_cap)) {
                my_corrupt = 1u;
            } else {
                my_bytes = ulong(receipt.out_len);
                if (receipt.log_count != 0u) {
                    my_logs = receipt.log_count;
                    uint off = receipt.log_off;
                    uint rem = receipt.log_words;
                    for (uint l = 0u; l < receipt.log_count; ++l) {
                        if (rem < GE_LOG_HEADER) { my_corrupt = 1u; break; }
                        uint tc = g.logs[off + 5u];
                        uint dlen = g.logs[off + 6u];
                        if (tc > 4u) { my_corrupt = 1u; break; }
                        ulong sz = ulong(GE_LOG_HEADER) + ulong(tc) * 8ul + ((ulong(dlen) + 3ul) >> 2);
                        if (ulong(rem) < sz) { my_corrupt = 1u; break; }
                        my_topics += tc;
                        my_bytes += ulong(dlen);
                        off += uint(sz);
                        rem -= uint(sz);
                    }
                }
            }
        }
        if (status != GE_ST_NONE && status < GE_ST_INVALID_FIRST) {
            uint tip[4];
            tip_of(g.txs[s.tx_first + n], s.base_fee, tip);
            GE_UNROLL for (uint k = 0; k < 4u; ++k) {
                ulong product = ulong(tip[k]) * ulong(gas);
                my_fee[k] += product & 0xfffffffful;
                my_fee[k + 1u] += product >> 32;
            }
            my_gas = gas;
            my_exec = 1u;
        }
    }

    GE_UNROLL for (uint k = 0; k < 5u; ++k) my_fee[k] = simd_sum_u64(my_fee[k]);
    my_gas = simd_sum_u64(my_gas);
    my_steps = simd_sum_u64(my_steps);
    my_bytes = simd_sum_u64(my_bytes);
    my_logs = simd_sum(my_logs);
    my_topics = simd_sum(my_topics);
    my_corrupt = uint(simd_any(my_corrupt != 0u));
    my_exec = simd_sum(my_exec);

    uint sg = lid >> 5;
    if ((lid & 31u) == 0u) {
        FeePart p;
        GE_UNROLL for (uint k = 0; k < 5u; ++k) p.fee[k] = my_fee[k];
        p.gas = my_gas;
        p.steps = my_steps;
        p.logs = my_logs;
        p.topics = my_topics;
        p.bytes = 0u;
        p.corrupt = my_corrupt;
        p.executed = my_exec;
        p.reserved = 0u;
        tg_parts[sg] = p;
        tg_bytes[sg] = my_bytes;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lid == 0u) {
        FeePart total = tg_parts[0];
        ulong bytes_sum = tg_bytes[0];
        GE_UNROLL for (uint s_i = 1u; s_i < 8u; ++s_i) {
            GE_UNROLL for (uint k = 0; k < 5u; ++k) total.fee[k] += tg_parts[s_i].fee[k];
            total.gas += tg_parts[s_i].gas;
            total.steps += tg_parts[s_i].steps;
            total.logs += tg_parts[s_i].logs;
            total.topics += tg_parts[s_i].topics;
            total.corrupt |= tg_parts[s_i].corrupt;
            total.executed += tg_parts[s_i].executed;
            bytes_sum += tg_bytes[s_i];
        }
        if (bytes_sum > 0xfffffffful) total.corrupt = 1u;
        total.bytes = uint(bytes_sum);
        ((device FeePart*)g.spare[3])[tg] = total;
    }
}

// ------------------------------------------------------------------------------- native-transfer fast path
static U256 xfer_fee_wide(uint a, uint b, uint c, uint d) { return {{a, b, c, d, 0u, 0u, 0u, 0u}}; }

static U256 xfer_fee_mul(uint gas, U256 price) {
    U256 r = u256_zero();
    ulong c = 0ul;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        c = ulong(gas) * ulong(price.l[i]) + (c >> 32);
        r.l[i] = uint(c);
    }
    r.l[4] = uint(c >> 32);
    return r;
}

static bool xfer_precompile(uint fork, Addr a) {
    if ((a.w[1] | a.w[2] | a.w[3] | a.w[4]) != 0u) return false;
    uint last = fork >= GE_FORK_PRAGUE ? 0x11u : 0x0au;
    return (a.w[0] - 1u) < last || (fork >= GE_FORK_OSAKA && a.w[0] == 0x100u);
}

static uint xfer_find_acct(constant Gpu& g, constant Settle& s, uint hash, Addr addr) {
    uint tag = (hash >> 24) & 127u;
    for (uint n = 0u; n < GE_PROBE_MAX; ++n) {
        uint entry = atomic_load_explicit(&g.acct_index[(hash + n) & s.acct_mask], memory_order_relaxed);
        if (entry == 0u) return GE_NONE;
        if ((entry >> 24) != tag) continue;
        uint id = (entry & GE_IX_ID_MASK) - 1u;
        if (id < s.acct_cap && addr_eq(g.accts[id].addr, addr)) return id;
    }
    return GE_NONE;
}

// Looks up `addr` in acct_index, or claims a pending entry pointing to tx_first + i.
// Returns table id (< 2^31) if present, (0x80000000 | at) if claimed pending, or GE_NONE on probe limit.
// Sets `is_owner` when this thread inserted the pending entry.
static uint xfer_resolve_to(constant Gpu& g, constant Settle& s, uint i, Addr addr, thread bool& is_owner) {
    is_owner = false;
    uint hash = ge_hash_addr(s.seed, addr);
    uint tag = (hash >> 24) & 127u;
    uint mine = GE_IX_PENDING | (tag << 24) | (i + 1u);
    uint n = 0u;
    for (uint tries = 0u; tries < 4u * GE_PROBE_MAX && n < GE_PROBE_MAX; ++tries) {
        uint at = (hash + n) & s.acct_mask;
        uint entry = atomic_load_explicit(&g.acct_index[at], memory_order_relaxed);
        if (entry == 0u) {
            if (atomic_compare_exchange_weak_explicit(&g.acct_index[at], &entry, mine,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                is_owner = true;
                return GE_XFER_FRESH_BIT | at;
            }
            if (entry == 0u) continue;
        }
        if (((entry >> 24) & 127u) == tag) {
            uint id = (entry & GE_IX_ID_MASK) - 1u;
            if ((entry & GE_IX_PENDING) != 0u) {
                if (addr_eq(g.txs[s.tx_first + id].to, addr)) return GE_XFER_FRESH_BIT | at;
            } else if (id < s.acct_cap && addr_eq(g.accts[id].addr, addr)) {
                return id;
            }
        }
        n += 1u;
    }
    return GE_NONE;
}

// Stage 1: verifies full EVM eligibility and sender uniqueness on GPU, resolves/creates recipients,
// and marks single-vs-contended account balance accesses in acct_cells.
kernel void xfer_prepare(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                         uint i [[thread_position_in_grid]]) {
    device Control& c = control_of(g);
    if (c.broken != 0u) return;
    // The recipient of deferred fees need not be a transfer endpoint. Read it on the device,
    // after any preceding flight, and let the interpreter mark/replay fees against high balances.
    // xfer_commit gates on xfer_fallback before publishing transfers.
    if (i == 0u && s.tx_count != 0u) {
        uint id = xfer_find_acct(g, s, ge_hash_addr(s.seed, s.coinbase), s.coinbase);
        if (id != GE_NONE && (g.accts[id].balance.l[7] >> 31) != 0u) {
            atomic_store_explicit((device atomic_uint*)&c.xfer_fallback, 1u, memory_order_relaxed);
        }
    }
    bool active = i < s.tx_count;
    bool bail = false;
    bool is_fresh = false;
    bool is_owner = false;
    uint from_id = GE_NONE;
    uint to_slot = GE_XFER_NO_CREDIT;
    if (active) {
        Tx x = g.txs[s.tx_first + i];
        uint type = x.flags & GE_TX_TYPE_MASK;
        uint limit = x.gas_limit;
        U256 base = xfer_fee_wide(s.base_fee[0], s.base_fee[1], s.base_fee[2], s.base_fee[3]);
        U256 cap = xfer_fee_wide(x.max_fee[0], x.max_fee[1], x.max_fee[2], x.max_fee[3]);
        U256 tip = xfer_fee_wide(x.tip[0], x.tip[1], x.tip[2], x.tip[3]);
        bail = type > 2u || (x.flags & GE_TX_CREATE) != 0u || x.data_len != 0u || x.acl_words != 0u
            || (s.fork >= GE_FORK_OSAKA && limit > GE_XFER_GAS_CAP)
            || (c.block_gas[1] == 0u && limit > c.block_gas[0])
            || limit < 21000u
            || u256_lt(cap, tip) || u256_lt(cap, base)
            || xfer_precompile(s.fork, x.to)
            || ((x.value.l[6] | x.value.l[7]) != 0u);
        if (!bail) {
            from_id = xfer_find_acct(g, s, ge_hash_addr(s.seed, x.from), x.from);
            if (from_id == GE_NONE) {
                bail = true;
            } else {
                // Claim this epoch's BAL cell for the sender; any duplicate sender in the batch bails.
                uint prev_bal = atomic_exchange_explicit(
                    &g.acct_cells[from_id * GE_CELL_ACCT + GE_CELL_BAL], s.epoch | 1u, memory_order_relaxed);
                if ((prev_bal & ~GE_CELL_MASK) == s.epoch) {
                    bail = true;
                } else {
                    AccountRec fr = g.accts[from_id];
                    ulong nonce = ge_join(fr.nonce[1], fr.nonce[0]);
                    U256 need;
                    bool over = u256_add_carry(xfer_fee_mul(limit, cap), x.value, need);
                    if ((fr.code & ~GE_ACCT_STORAGE) != 0u || nonce == ~0ul
                        || nonce != ge_join(x.nonce[1], x.nonce[0])
                        || (fr.balance.l[7] >> 31) != 0u || over || u256_lt(fr.balance, need)) {
                        bail = true;
                    }
                }
            }
        }
        if (!bail) {
            if (addr_eq(x.from, x.to)) {
                to_slot = GE_XFER_NO_CREDIT;
            } else if (u256_is_zero(x.value)) {
                uint tid = xfer_find_acct(g, s, ge_hash_addr(s.seed, x.to), x.to);
                if (tid != GE_NONE && (g.accts[tid].code & ~GE_ACCT_STORAGE) != 0u) bail = true;
                to_slot = GE_XFER_NO_CREDIT;
            } else {
                uint res = xfer_resolve_to(g, s, i, x.to, is_owner);
                if (res == GE_NONE) {
                    raise(g, GE_FAULT_PROBE);
                } else if ((res & GE_XFER_FRESH_BIT) != 0u) {
                    to_slot = res;
                    is_fresh = true;
                } else {
                    AccountRec tr = g.accts[res];
                    U256 sum;
                    bool ov = u256_add_carry(tr.balance, x.value, sum);
                    if ((tr.code & ~GE_ACCT_STORAGE) != 0u || (tr.balance.l[7] >> 31) != 0u
                        || ov || (sum.l[7] >> 31) != 0u) {
                        bail = true;
                    } else {
                        to_slot = res;
                        uint prev_add = atomic_exchange_explicit(
                            &g.acct_cells[res * GE_CELL_ACCT + GE_CELL_ADD], s.epoch | 1u, memory_order_relaxed);
                        if ((prev_add & ~GE_CELL_MASK) == s.epoch) {
                            atomic_store_explicit(
                                &g.acct_cells[res * GE_CELL_ACCT + GE_CELL_SEEN], s.epoch | 1u, memory_order_relaxed);
                        }
                    }
                }
            }
        }
    }
    if (simd_any(bail) && simd_is_first()) {
        atomic_store_explicit((device atomic_uint*)&c.xfer_fallback, 1u, memory_order_relaxed);
    }
    uint fresh_n = simd_sum(uint(is_fresh));
    if (fresh_n != 0u) {
        uint before = simd_prefix_exclusive_sum(uint(is_fresh));
        uint pos = 0u;
        if (simd_is_first()) {
            pos = atomic_fetch_add_explicit((device atomic_uint*)&c.fresh_accts, fresh_n, memory_order_relaxed);
        }
        pos = simd_broadcast_first(pos) + before;
        if (is_fresh) c.fresh_ids[pos] = i;
        uint acct_id = take(&g.counters[GE_CT_ACCTS], is_owner);
        if (is_owner) {
            if (acct_id >= s.acct_cap) {
                raise(g, GE_FAULT_FULL);
            } else {
                AccountRec made;
                made.addr = g.txs[s.tx_first + i].to;
                made.code = 0u;
                made.nonce[0] = made.nonce[1] = 0u;
                GE_UNROLL for (uint k = 0; k < 8u; ++k) made.balance.l[k] = 0u;
                g.accts[acct_id] = made;
                g.spare[0][i] = acct_id;
            }
        }
    }
    if (active) {
        g.spare[1][2u * i] = from_id;
        g.spare[1][2u * i + 1u] = to_slot;
    }
}

// Stage 2: publishes fresh index entries, commits sender/recipient balance deltas, nonces,
// vectorized receipts and chunk fees in a single pass.
kernel void xfer_commit(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                        uint i [[thread_position_in_grid]], uint lid [[thread_index_in_threadgroup]],
                        uint tg [[threadgroup_position_in_grid]]) {
    threadgroup FeePart tg_parts[8];

    device Control& c = control_of(g);
    if (c.broken != 0u || c.xfer_fallback != 0u || count_of(g, GE_CT_FAULT) != 0u) return;

    ulong my_fee[5] = {0ul, 0ul, 0ul, 0ul, 0ul};
    ulong my_gas = 0ul;
    uint my_exec = 0u;
    if (i < s.tx_count) {
        uint from_id = g.spare[1][2u * i];
        uint to_slot = g.spare[1][2u * i + 1u];
        Tx x = g.txs[s.tx_first + i];
        U256 base = xfer_fee_wide(s.base_fee[0], s.base_fee[1], s.base_fee[2], s.base_fee[3]);
        U256 cap = xfer_fee_wide(x.max_fee[0], x.max_fee[1], x.max_fee[2], x.max_fee[3]);
        U256 tip_in = xfer_fee_wide(x.tip[0], x.tip[1], x.tip[2], x.tip[3]);
        U256 want = u256_add(base, tip_in);
        U256 price = u256_select(want, cap, u256_lt(cap, want));
        U256 eff_tip = u256_sub(price, base);
        U256 fee = xfer_fee_mul(21000u, price);
        bool has_credit = to_slot != GE_XFER_NO_CREDIT;
        U256 debit = has_credit ? u256_add(fee, x.value) : fee;
        uint from_add = atomic_load_explicit(&g.acct_cells[from_id * GE_CELL_ACCT + GE_CELL_ADD],
                                             memory_order_relaxed);
        if ((from_add & ~GE_CELL_MASK) != s.epoch) {
            sub_balance_plain_val(g.accts[from_id].balance, debit);
        } else {
            sub_balance_val(g.accts[from_id].balance, debit);
        }
        ulong next_nonce = ge_join(x.nonce[1], x.nonce[0]) + 1ul;
        g.accts[from_id].nonce[0] = uint(next_nonce);
        g.accts[from_id].nonce[1] = uint(next_nonce >> 32);
        if (has_credit) {
            if ((to_slot & GE_XFER_FRESH_BIT) != 0u) {
                uint at = to_slot & ~GE_XFER_FRESH_BIT;
                uint entry = atomic_load_explicit(&g.acct_index[at], memory_order_relaxed);
                uint to_id;
                if ((entry & GE_IX_PENDING) != 0u) {
                    uint owner = (entry & GE_IX_ID_MASK) - 1u;
                    to_id = g.spare[0][owner];
                    if (owner == i) {
                        atomic_store_explicit(&g.acct_index[at], (entry & (127u << 24)) | (to_id + 1u),
                                              memory_order_relaxed);
                    }
                } else {
                    to_id = (entry & GE_IX_ID_MASK) - 1u;
                }
                add_balance_val(g.accts[to_id].balance, x.value);
            } else {
                uint to_id = to_slot;
                uint to_bal = atomic_load_explicit(&g.acct_cells[to_id * GE_CELL_ACCT + GE_CELL_BAL],
                                                   memory_order_relaxed);
                uint to_seen = atomic_load_explicit(&g.acct_cells[to_id * GE_CELL_ACCT + GE_CELL_SEEN],
                                                    memory_order_relaxed);
                if ((to_bal & ~GE_CELL_MASK) != s.epoch && (to_seen & ~GE_CELL_MASK) != s.epoch) {
                    add_balance_plain_val(g.accts[to_id].balance, x.value);
                } else {
                    add_balance_val(g.accts[to_id].balance, x.value);
                }
            }
        }
        device packed_uint4* rc = (device packed_uint4*)&g.receipts[s.tx_first + i];
        rc[0] = packed_uint4(GE_ST_SUCCESS, 21000u, 0u, 0u);
        rc[1] = packed_uint4(0u, 0u, 0u, 0u);
        rc[2] = packed_uint4(0u, 0u, 0u, 0u);
        rc[3] = packed_uint4(0u, 0u, 0u, i);
        GE_UNROLL for (uint k = 0; k < 4u; ++k) {
            ulong product = ulong(eff_tip.l[k]) * 21000ul;
            my_fee[k] += product & 0xfffffffful;
            my_fee[k + 1u] += product >> 32;
        }
        my_gas = 21000ul;
        my_exec = 1u;
    }

    GE_UNROLL for (uint k = 0; k < 5u; ++k) my_fee[k] = simd_sum_u64(my_fee[k]);
    my_gas = simd_sum_u64(my_gas);
    my_exec = simd_sum(my_exec);

    uint sg = lid >> 5;
    if ((lid & 31u) == 0u) {
        FeePart p;
        GE_UNROLL for (uint k = 0; k < 5u; ++k) p.fee[k] = my_fee[k];
        p.gas = my_gas;
        p.steps = 0ul;
        p.logs = 0u;
        p.topics = 0u;
        p.bytes = 0u;
        p.corrupt = 0u;
        p.executed = my_exec;
        p.reserved = 0u;
        tg_parts[sg] = p;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lid == 0u) {
        FeePart total = tg_parts[0];
        GE_UNROLL for (uint s_i = 1u; s_i < 8u; ++s_i) {
            GE_UNROLL for (uint k = 0; k < 5u; ++k) total.fee[k] += tg_parts[s_i].fee[k];
            total.gas += tg_parts[s_i].gas;
            total.executed += tg_parts[s_i].executed;
        }
        ((device FeePart*)g.spare[3])[tg] = total;
    }
    if (i == 0u) atomic_store_explicit(&g.counters[GE_CT_COMMITTED], 1u, memory_order_relaxed);
}
