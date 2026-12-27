// Optional reduction of completed synthetic reverted quotes, never execution or settlement.
#ifndef GE_ABI_H
#include "abi.h"
#endif

constant uint QR_WIDTH = 256;
constant uint QR_INVALID = 1;
constant uint QR_OVERFLOW = 2;

struct QuotePart {
    U256 net;
    U256 output;
    U256 gas;
    uint index;
    uint count;
    uint errors;
    uint reserved;
};
struct QuoteTable {
    device const Receipt* receipts;
    device const uint* out;
    device QuotePart* parts;
    device atomic_uint* counters;
};
struct QuoteParams {
    uint count;
    uint sizes;
    uint out_words;
    uint log_words;
    U256 step;
    U256 price;
};
struct QuoteNode {
    U256 net;
    uint index;
    uint count;
    uint errors;
};
static_assert(sizeof(QuotePart) == 112, "QuotePart ABI");
static_assert(sizeof(QuoteParams) == 80, "QuoteParams ABI");
static_assert(sizeof(QuoteTable) == 32, "QuoteTable ABI");

// Ordinary unsigned integer arithmetic. Carries out of bit 255 are errors, never truncation.
static inline __attribute__((always_inline)) U256 qr_mul(U256 value, uint factor, thread uint& errors) {
    U256 out;
    ulong carry = 0;
    for (uint j = 0; j < 8; ++j) {
        ulong wide = ulong(value.l[j]) * factor + carry;
        out.l[j] = uint(wide);
        carry = wide >> 32;
    }
    if (carry != 0) errors |= QR_OVERFLOW;
    return out;
}
static inline __attribute__((always_inline)) U256 qr_add(U256 left, U256 right, thread uint& errors) {
    U256 out;
    ulong carry = 0;
    for (uint j = 0; j < 8; ++j) {
        ulong wide = ulong(left.l[j]) + right.l[j] + carry;
        out.l[j] = uint(wide);
        carry = wide >> 32;
    }
    if (carry != 0) errors |= QR_OVERFLOW;
    return out;
}
static inline __attribute__((always_inline)) int qr_cmp(U256 left, U256 right) {
    for (int j = 7; j >= 0; --j) {
        if (left.l[j] != right.l[j]) return left.l[j] > right.l[j] ? 1 : -1;
    }
    return 0;
}
// Only used after output > cost, so the final borrow is zero.
static inline __attribute__((always_inline)) U256 qr_sub(U256 output, U256 cost) {
    U256 out;
    ulong borrow = 0;
    for (uint j = 0; j < 8; ++j) {
        ulong sub = ulong(cost.l[j]) + borrow;
        out.l[j] = uint(ulong(output.l[j]) - sub);
        borrow = ulong(output.l[j]) < sub;
    }
    return out;
}
static inline __attribute__((always_inline)) U256 qr_load(device const uint* words, uint offset) {
    U256 out;
    for (uint j = 0; j < 8; ++j) {
        uint word = words[offset + 7 - j];
        out.l[j] = ((word & 0xffu) << 24) | ((word & 0xff00u) << 8) |
                   ((word >> 8) & 0xff00u) | (word >> 24);
    }
    return out;
}
static inline __attribute__((always_inline)) QuoteNode qr_leaf(constant QuoteTable& table, thread const QuoteParams& params, uint index) {
    QuoteNode node = {};
    node.index = GE_NONE;
    if (index >= params.count) return node;
    Receipt receipt = table.receipts[index];
    uint created = 0;
    for (uint j = 0; j < 5; ++j) created |= receipt.created.w[j];
    // Difference checks prevent wrapping offsets and reject a truncated final word.
    if (receipt.status != GE_ST_REVERT || receipt.out_len != 32 || receipt.log_count != 0 ||
        receipt.log_words != 0 || receipt.log_off > params.log_words || created != 0 ||
        receipt.out_off > params.out_words || params.out_words - receipt.out_off < 8) {
        node.errors = QR_INVALID;
        return node;
    }
    U256 input = qr_mul(params.step, index % params.sizes + 1, node.errors);
    U256 gas = qr_mul(params.price, receipt.gas_used, node.errors);
    U256 cost = qr_add(input, gas, node.errors);
    if (node.errors != 0) return node;
    U256 output = qr_load(table.out, receipt.out_off);
    if (qr_cmp(output, cost) <= 0) return node;
    node.net = qr_sub(output, cost);
    node.index = index;
    node.count = 1;
    return node;
}
static inline __attribute__((always_inline)) QuoteNode qr_join(QuoteNode left, QuoteNode right) {
    int order = qr_cmp(left.net, right.net);
    QuoteNode best = order < 0 || (order == 0 && right.index < left.index) ? right : left;
    best.count = left.count + right.count;
    best.errors = left.errors | right.errors;
    return best;
}

kernel void quote_reduce(constant QuoteTable& table [[buffer(0)]],
                         constant QuoteParams& params [[buffer(1)]],
                         uint index [[thread_position_in_grid]],
                         uint lane [[thread_index_in_threadgroup]],
                         uint group [[threadgroup_position_in_grid]]) {
    // The host always dispatches a multiple of 256. Tail lanes must reach every barrier.
    threadgroup QuoteNode nodes[256];
    threadgroup uint checked[3];
    QuoteParams bounds = params;
    if (table.counters != nullptr) {
        // The bridge inserts a buffer barrier after settle, so these values are stable for all lanes.
        // Never inspect receipts from an uncommitted launch: some may be undefined or from an old batch.
        if (lane == 0) {
            uint committed = atomic_load_explicit(&table.counters[GE_CT_COMMITTED], memory_order_relaxed);
            checked[0] = committed == 1u ? 0u : 4u;
            checked[1] = atomic_load_explicit(&table.counters[GE_CT_OUT], memory_order_relaxed);
            checked[2] = atomic_load_explicit(&table.counters[GE_CT_LOG], memory_order_relaxed);
            if (committed == 1u && (checked[1] > params.out_words || checked[2] > params.log_words ||
                atomic_load_explicit(&table.counters[GE_CT_FAULT], memory_order_relaxed) != 0u))
                checked[0] = QR_INVALID;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (checked[0] != 0u) {
            if (lane == 0) {
                QuotePart invalid = {};
                invalid.index = GE_NONE;
                invalid.errors = checked[0];
                table.parts[group] = invalid;
            }
            return; // Uniform across the entire threadgroup; overwrites even a previous winner.
        }
        bounds.out_words = checked[1];
        bounds.log_words = checked[2];
    }
    nodes[lane] = qr_leaf(table, bounds, index);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = QR_WIDTH / 2; stride != 0; stride >>= 1) {
        if (lane < stride) nodes[lane] = qr_join(nodes[lane], nodes[lane + stride]);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (lane != 0) return;
    QuoteNode node = nodes[0];
    QuotePart part = {};
    part.net = node.net;
    part.index = node.index;
    part.count = node.count;
    part.errors = node.errors;
    if (node.index != GE_NONE && node.errors == 0) {
        Receipt receipt = table.receipts[node.index];
        part.output = qr_load(table.out, receipt.out_off);
        part.gas = qr_mul(params.price, receipt.gas_used, part.errors);
    }
    table.parts[group] = part;
}
