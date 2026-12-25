// Random lookups in the state tables: open-addressing index, then a 64 or 96 byte record.
//
//   SLOT 0 AccountRec (64 bytes, key of 5 words)  1 SlotRec (96 bytes, key of 13 words)
//   AHEAD lookups that one thread issues together (1, 2, 4)
//   TAG 1 compares the 7 tag bits of the index word before it touches the record
//   p0 lookups per thread, p1 records, p2 index mask, p3 multiplier of ALU work between lookups
// Buffers: 0 checksum, 1 index, 2 records
#include "abi.h"
#ifndef SLOT
#define SLOT 0
#endif
#ifndef AHEAD
#define AHEAD 1
#endif
#ifndef TAG
#define TAG 1
#endif
#if SLOT
typedef SlotRec Rec;
#else
typedef AccountRec Rec;
#endif
struct Table { device uint* out; device atomic_uint* index; device Rec* recs; };

static Addr addr_of(uint id) {
    Addr a;
    for (uint k = 0; k < 5u; ++k) a.w[k] = ge_fmix(id * 5u + k + 1u);
    return a;
}
static U256 key_of(uint id) {
    U256 v;
    for (uint k = 0; k < 8u; ++k) v.l[k] = k == 0u ? id & 1023u : 0u;
    return v;
}
static uint hash_of(uint id) {
#if SLOT
    return ge_hash_slot(1u, addr_of(id >> 4), key_of(id));
#else
    return ge_hash_addr(1u, addr_of(id));
#endif
}
static bool same(device const Rec& r, uint id) {
    uint d = 0;
#if SLOT
    Addr a = addr_of(id >> 4);
    U256 k = key_of(id);
    for (uint i = 0; i < 8u; ++i) d |= r.key.l[i] ^ k.l[i];
#else
    Addr a = addr_of(id);
#endif
    for (uint i = 0; i < 5u; ++i) d |= r.addr.w[i] ^ a.w[i];
    return d == 0u;
}
static U256 value_of(device const Rec& r) {
#if SLOT
    return r.value;
#else
    return r.balance;
#endif
}

kernel void fill(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]], uint id [[thread_position_in_grid]]) {
    device Rec& r = g.recs[id];
#if SLOT
    r.addr = addr_of(id >> 4);
    r.key = key_of(id);
    for (uint k = 0; k < 8u; ++k) r.value.l[k] = ge_fmix(id + k);
#else
    r.addr = addr_of(id);
    for (uint k = 0; k < 8u; ++k) r.balance.l[k] = ge_fmix(id + k);
#endif
    uint h = hash_of(id), word = ((h >> 24) & 127u) << 24 | (id + 1u);
    for (uint i = 0; i < GE_PROBE_MAX; ++i) {
        uint was = 0;
        device atomic_uint* cell = &g.index[(h + i) & p[2]];
        for (uint n = 0; n < 8u && was == 0u; ++n)
            if (atomic_compare_exchange_weak_explicit(cell, &was, word, memory_order_relaxed, memory_order_relaxed)) return;
    }
}

static uint find(constant Table& g, constant uint* p, uint id, uint h) {
    uint tag = (h >> 24) & 127u;
    for (uint i = 0; i < GE_PROBE_MAX; ++i) {
        uint word = atomic_load_explicit(&g.index[(h + i) & p[2]], memory_order_relaxed);
        if (word == 0u) return GE_NONE;
        uint at = (word & GE_IX_ID_MASK) - 1u;
        if ((!TAG || (word >> 24) == tag) && at < p[1] && same(g.recs[at], id)) return at;
    }
    return GE_NONE;
}

kernel void lookup(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]],
                   uint t [[thread_position_in_grid]]) {
    uint x = ge_fmix(t + 1u), sum = 0, missing = 0;
    for (uint n = 0; n < p[0]; n += AHEAD) {
        uint id[AHEAD], h[AHEAD], first[AHEAD], at[AHEAD];
        for (uint k = 0; k < AHEAD; ++k) { id[k] = ge_fmix(x + k) % p[1]; h[k] = hash_of(id[k]); }
        for (uint k = 0; k < AHEAD; ++k) first[k] = atomic_load_explicit(&g.index[h[k] & p[2]], memory_order_relaxed);
        for (uint k = 0; k < AHEAD; ++k) {
            uint guess = (first[k] & GE_IX_ID_MASK) - 1u;
            at[k] = guess < p[1] && (first[k] >> 24) == ((h[k] >> 24) & 127u) && same(g.recs[guess], id[k])
                ? guess : find(g, p, id[k], h[k]);
        }
        for (uint k = 0; k < AHEAD; ++k) {
            if (at[k] == GE_NONE) { ++missing; continue; }
            U256 v = value_of(g.recs[at[k]]);
            for (uint j = 0; j < 8u; ++j) x = x * 31u + v.l[j];
        }
        for (uint i = 0; i < p[3]; ++i) x = x * 33u + (x >> 7);
        sum += x;
    }
    g.out[t] = missing ? 0xdead0000u + missing : sum | 1u;
}

// Only the index word, to separate its cost from the record.
kernel void probe(constant Table& g [[buffer(0)]], constant uint* p [[buffer(1)]], uint t [[thread_position_in_grid]]) {
    uint x = ge_fmix(t + 1u);
    for (uint n = 0; n < p[0]; ++n) x = ge_fmix(x + atomic_load_explicit(&g.index[x & p[2]], memory_order_relaxed));
    g.out[t] = x;
}
