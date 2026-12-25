// Settle kernels: they turn the Access records of a round into one commit, or report why not.
//
//   chain   first kernel of a batch that was queued before the host saw the result of the last one
//   turn    between two exec runs: did the run finish its groups?
//   plan    number of records, sizes of the following dispatches
//   claim   records with a table entry mark their cells; a new key gets one pending index entry
//   assign  the owner of a pending entry creates the table record with zero values
//   mark    records with new keys learn their table id and mark their cells
//   check   every record compares its cells with its own group
//   gate    decides whether the commit runs
//   commit  final values -> tables
//   fees    sums of fees, gas and steps of the executed transactions
//
// No thread waits for another thread. A kernel only reads what an earlier dispatch finished, or
// atomic words. The protocol: DESIGN.md (Correctness rules) and abi.h.
#include "abi.h"

// Host mirror of Settle, Control and FeePart: engine_kernels.zig.
struct Settle {              // buffer(1) of every settle kernel, 24 words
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
    uint reserved;           // 23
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
    uint fresh[3];           // 8  threadgroups over the records if some have new keys, else 0
    uint run;                // 11 finished exec runs
    uint commit[3];          // 12
    uint overflow;           // 15 an arena was too small
    uint accts;              // 16 table entries before this round, written by the host
    uint slots;              // 17
    uint fresh_accts;        // 18 records with an absent account
    uint fresh_slots;        // 19 records with an absent slot
    uint broken;             // 20 the batch before this one was not committed: nothing ran
    uint first_groups;       // 21 threadgroups of the first exec run
    device atomic_uint* previous;  // 22 counters of the batch before this one
    uint reserved[8];        // 24
};
static_assert(sizeof(Settle) == 96 && sizeof(Control) == 128, "engine_kernels.zig has the same layout");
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
struct FeePart {             // spare[3], 16 words
    ulong fee[5];            // sums of the 32-bit limbs of gas * tip
    ulong gas;
    ulong steps;
    uint executed;
    uint reserved;
};
// Bits of counters[GE_CT_FAULT].
#define GE_FAULT_PROBE 1u    // a key found no place within GE_PROBE_MAX index entries
#define GE_FAULT_FULL 2u     // the tables have no room for the new keys
#define GE_FAULT_RECORD 4u   // an Access record names a table entry that does not exist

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

// ------------------------------------------------------------------------------- sizes
static bool finished(constant Gpu& g, constant Settle& s, device Control& c) {
    return c.stalled == 0u && count_of(g, GE_CT_SUSPENDED) == 0u && count_of(g, GE_CT_NEXT) >= s.group_count;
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
    c.stalled = c.broken;
    size_to(c.exec, ready ? c.first_groups : 0u);
}

kernel void turn(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]]) {
    device Control& c = control_of(g);
    bool done = finished(g, s, c);
    c.stalled = done ? 0u : 1u;
    c.run += done ? 1u : 0u;
    size_to(c.exec, done ? s.next_groups : 0u);
    if (done) atomic_store_explicit(&g.counters[GE_CT_NEXT], 0u, memory_order_relaxed);
}

kernel void plan(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]]) {
    device Control& c = control_of(g);
    bool done = finished(g, s, c);
    c.stalled = done ? 0u : 1u;
    c.run += done ? 1u : 0u;
    uint total = count_of(g, GE_CT_ACCESS);
    bool fits = total <= s.access_cap && count_of(g, GE_CT_LOG) <= s.log_cap && count_of(g, GE_CT_OUT) <= s.out_cap;
    fits = fits && count_of(g, GE_CT_CODES) <= s.code_cap && count_of(g, GE_CT_CODE_BYTES) <= s.code_bytes_cap
        && count_of(g, GE_CT_JUMP_WORDS) <= s.jump_words_cap;
    c.overflow = fits ? 0u : 1u;
    c.total = done && fits ? total : 0u;
    size_to(c.records, (c.total + s.width - 1u) / s.width);
    size_to(c.fresh, 0u);
    size_to(c.commit, 0u);
    c.fresh_accts = 0u;
    c.fresh_slots = 0u;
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
    atomic_store_explicit((device atomic_uint*)&control_of(g).reserved[0], 1u, memory_order_relaxed);
    device Payee* table = (device Payee*)(&control_of(g) + 1);
    uint home = (id * 0x9e3779b1u) >> 23, n = 0u;
    // A weak exchange may fail without a reason, so the attempts have their own bound.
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
    // A SPEND record depends on no foreign credit, so it leaves no trace in SEEN (DESIGN.md, rule 11).
    if (kind & (GE_ACC_WRITE | GE_ACC_SPEND)) write_cell(g, s, &cells[GE_CELL_BAL], group);
    if (kind & (GE_ACC_WRITE | GE_ACC_BAL)) touch_cell(s, &cells[GE_CELL_SEEN], group);
    if (kind & GE_ACC_ADD) touch_cell(s, &cells[GE_CELL_ADD], group);
    if (kind & GE_ACC_PAY) mark_payer(g, s, g.access[i].key, group, id);
    if (kind & GE_ACC_CODE_WRITE) write_cell(g, s, &cells[GE_CELL_CODE], group);
}

// ------------------------------------------------------------------------------ new keys
static bool same_addr(device const Addr& a, device const Addr& b) {
    uint d = 0;
    for (uint i = 0; i < 5u; ++i) d |= a.w[i] ^ b.w[i];
    return d == 0u;
}

static bool same_key(device const U256& a, device const U256& b) {
    uint d = 0;
    for (uint i = 0; i < 8u; ++i) d |= a.l[i] ^ b.l[i];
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
static uint claim_key(constant Gpu& g, constant Settle& s, uint i) {
    device const Access& r = g.access[i];
    bool slot = (r.kind & GE_ACC_SLOT) != 0u;
    device atomic_uint* index = slot ? g.slot_index : g.acct_index;
    uint mask = slot ? s.slot_mask : s.acct_mask;
    uint hash = slot ? ge_hash_slot(s.seed, r.addr, r.key) : ge_hash_addr(s.seed, r.addr);
    uint tag = (hash >> 24) & 127u;
    uint mine = GE_IX_PENDING | (tag << 24) | (i + 1u);
    uint n = 0u;
    // A weak exchange may fail without a reason, so the attempts have their own bound.
    for (uint tries = 0; tries < 4u * GE_PROBE_MAX && n < GE_PROBE_MAX; ++tries) {
        uint at = (hash + n) & mask;
        uint entry = atomic_load_explicit(&index[at], memory_order_relaxed);
        if (entry == 0u) {
            if (atomic_compare_exchange_weak_explicit(&index[at], &entry, mine, memory_order_relaxed,
                                                      memory_order_relaxed)) return at;
            if (entry == 0u) continue;
        }
        if (((entry >> 24) & 127u) == tag && same_entry(g, r, entry)) return at;
        n += 1u;
    }
    return GE_NONE;
}

kernel void claim(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                  uint i [[thread_position_in_grid]]) {
    device Control& c = control_of(g);
    if (i >= c.total) return;
    uint kind = g.access[i].kind, group = g.access[i].group;
    if (!alive(g, s, group)) return;
    bool fresh = (kind & GE_ACC_NEW) != 0u;
    if (!fresh) mark_record(g, s, i, kind, group, g.access[i].id);
    uint slots = simd_sum(uint(fresh && (kind & GE_ACC_SLOT) != 0u));
    uint accts = simd_sum(uint(fresh && (kind & GE_ACC_SLOT) == 0u));
    if (simd_is_first() && slots + accts != 0u) {
        atomic_store_explicit((device atomic_uint*)&c.fresh[0], c.records[0], memory_order_relaxed);
        atomic_fetch_add_explicit((device atomic_uint*)&c.fresh_accts, accts, memory_order_relaxed);
        atomic_fetch_add_explicit((device atomic_uint*)&c.fresh_slots, slots, memory_order_relaxed);
    }
    if (!fresh) return;
    uint at = claim_key(g, s, i);
    g.access[i].id = at;  // the index position until `mark` replaces it with the table id
    if (at == GE_NONE) raise(g, GE_FAULT_PROBE);
}

static void create(constant Gpu& g, uint i, uint id, bool slot) {
    device const Access& r = g.access[i];
    if (slot) {
        SlotRec made;
        made.addr = r.addr;
        for (uint k = 0; k < 3u; ++k) made.reserved[k] = 0u;
        made.key = r.key;
        for (uint k = 0; k < 8u; ++k) made.value.l[k] = 0u;
        g.slots[id] = made;
        return;
    }
    AccountRec made;
    made.addr = r.addr;
    made.code = 0u;
    made.nonce[0] = made.nonce[1] = 0u;
    for (uint k = 0; k < 8u; ++k) made.balance.l[k] = 0u;
    g.accts[id] = made;
}

// One number per thread that asks, reserved with one atomic operation per SIMD group.
static uint take(device atomic_uint* counter, bool ask) {
    uint n = simd_sum(uint(ask)), before = simd_prefix_exclusive_sum(uint(ask)), base = 0u;
    if (simd_is_first() && n != 0u) base = atomic_fetch_add_explicit(counter, n, memory_order_relaxed);
    return simd_broadcast_first(base) + before;
}

kernel void assign(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                   uint i [[thread_position_in_grid]]) {
    device Control& c = control_of(g);
    if (i >= c.total || count_of(g, GE_CT_FAULT) != 0u) return;
    if (c.fresh_accts > s.acct_cap - c.accts || c.fresh_slots > s.slot_cap - c.slots) {
        raise(g, GE_FAULT_FULL);
        return;
    }
    uint kind = g.access[i].kind;
    bool fresh = (kind & GE_ACC_NEW) != 0u && alive(g, s, g.access[i].group);
    bool slot = (kind & GE_ACC_SLOT) != 0u;
    device atomic_uint* entry = (slot ? g.slot_index : g.acct_index) + (fresh ? g.access[i].id : 0u);
    uint seen = fresh ? atomic_load_explicit(entry, memory_order_relaxed) : 0u;
    bool owner = fresh && (seen & GE_IX_PENDING) != 0u && (seen & GE_IX_ID_MASK) == i + 1u;
    uint acct_id = take(&g.counters[GE_CT_ACCTS], owner && !slot);
    uint slot_id = take(&g.counters[GE_CT_SLOTS], owner && slot);
    if (!owner) return;
    uint id = slot ? slot_id : acct_id;
    create(g, i, id, slot);
    atomic_store_explicit(entry, (seen & (127u << 24)) | (id + 1u), memory_order_relaxed);
}

kernel void mark(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                 uint i [[thread_position_in_grid]]) {
    device Control& c = control_of(g);
    if (i >= c.total || count_of(g, GE_CT_FAULT) != 0u) return;
    uint kind = g.access[i].kind, group = g.access[i].group;
    if ((kind & GE_ACC_NEW) == 0u || !alive(g, s, group)) return;
    device atomic_uint* index = (kind & GE_ACC_SLOT) != 0u ? g.slot_index : g.acct_index;
    uint id = (atomic_load_explicit(&index[g.access[i].id], memory_order_relaxed) & GE_IX_ID_MASK) - 1u;
    g.access[i].id = id;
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

kernel void gate(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]]) {
    device Control& c = control_of(g);
    uint dirty = c.stalled | c.overflow | count_of(g, GE_CT_CONFLICTS) | count_of(g, GE_CT_UNSUPPORTED)
        | count_of(g, GE_CT_RETRY) | count_of(g, GE_CT_FAULT) | (s.flags & GE_SF_HOLD);
    if ((s.flags & GE_SF_SERIAL) == 0u) dirty |= count_of(g, GE_CT_COINBASE);
    c.commit[0] = dirty == 0u ? c.records[0] : 0u;
    atomic_store_explicit(&g.counters[GE_CT_COMMITTED], dirty == 0u ? 1u : 0u, memory_order_relaxed);
}

// ------------------------------------------------------------------------------- commit
// Adds a 256-bit sum with one atomic addition per limb. A wrap in one limb is carried into the
// next, so concurrent additions give the exact total.
static void add_balance(device U256& balance, device const U256& sum) {
    device atomic_uint* limbs = (device atomic_uint*)&balance;
    uint carry = 0u;
    for (uint k = 0; k < 8u; ++k) {
        uint add = sum.l[k] + carry;
        uint over = add < carry ? 1u : 0u;
        if (add != 0u) {
            uint old = atomic_fetch_add_explicit(&limbs[k], add, memory_order_relaxed);
            over |= old + add < old ? 1u : 0u;
        }
        carry = over;
    }
}

// Stores the final value and leaves the old one in the record when the batch may be undone.
static void swap_word(device uint& table, device uint& record, bool undo) {
    uint value = record;
    if (undo) record = table;
    table = value;
}

kernel void commit(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                   uint i [[thread_position_in_grid]]) {
    if (i >= control_of(g).total) return;
    device Access& r = g.access[i];
    uint kind = r.kind, id = r.id;
    uint written = GE_ACC_WRITE | GE_ACC_CODE_WRITE | GE_ACC_ADD | GE_ACC_SPEND | GE_ACC_PAY;
    if ((kind & written) == 0u || !alive(g, s, r.group)) return;
    bool undo = (s.flags & GE_SF_UNDO) != 0u;
    if (kind & GE_ACC_SLOT) {
        for (uint k = 0; k < 8u; ++k) swap_word(g.slots[id].value.l[k], r.value.l[k], undo);
        return;
    }
    if (kind & (GE_ACC_ADD | GE_ACC_SPEND | GE_ACC_PAY)) add_balance(g.accts[id].balance, r.value);
    if (kind & (GE_ACC_WRITE | GE_ACC_SPEND)) {
        swap_word(g.accts[id].nonce[0], r.key.l[0], undo);
        swap_word(g.accts[id].nonce[1], r.key.l[1], undo);
    }
    if (kind & GE_ACC_WRITE) {
        for (uint k = 0; k < 8u; ++k) swap_word(g.accts[id].balance.l[k], r.value.l[k], undo);
    }
    if (kind & GE_ACC_CODE_WRITE) swap_word(g.accts[id].code, r.key.l[2], undo);
}

// min(max_fee - base_fee, tip); an executed transaction has max_fee >= base_fee.
static void tip_of(device const Tx& tx, constant uint* base, thread uint* out) {
    uint room[4], borrow = 0u;
    for (uint k = 0; k < 4u; ++k) {
        ulong d = ulong(tx.max_fee[k]) - ulong(base[k]) - ulong(borrow);
        room[k] = uint(d);
        borrow = uint(d >> 32) & 1u;
    }
    bool less = false, equal = true;
    for (uint k = 4u; k-- > 0u;) {
        less = less || (equal && room[k] < tx.tip[k]);
        equal = equal && room[k] == tx.tip[k];
    }
    for (uint k = 0; k < 4u; ++k) out[k] = less ? room[k] : tx.tip[k];
}

// Thread t sums every threads-th transaction (coalesced across SIMD lanes); the host adds the parts.
kernel void fees(constant Gpu& g [[buffer(0)]], constant Settle& s [[buffer(1)]],
                 uint t [[thread_position_in_grid]], uint threads [[threads_per_grid]]) {
    if (count_of(g, GE_CT_COMMITTED) == 0u) return;
    FeePart part;
    for (uint k = 0; k < 5u; ++k) part.fee[k] = 0u;
    part.gas = part.steps = 0u;
    part.executed = part.reserved = 0u;
    for (uint n = t; n < s.tx_count; n += threads) {
        device const Receipt& receipt = g.receipts[s.tx_first + n];
        uint status = receipt.status, gas = receipt.gas_used;
        part.steps += receipt.steps;
        if (status == GE_ST_NONE || status >= GE_ST_INVALID_FIRST) continue;
        uint tip[4];
        tip_of(g.txs[s.tx_first + n], s.base_fee, tip);
        for (uint k = 0; k < 4u; ++k) {
            ulong product = ulong(tip[k]) * ulong(gas);
            part.fee[k] += product & 0xffffffffu;
            part.fee[k + 1u] += product >> 32;
        }
        part.gas += gas;
        part.executed += 1u;
    }
    ((device FeePart*)g.spare[3])[t] = part;
}
