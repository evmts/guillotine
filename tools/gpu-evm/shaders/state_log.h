// Logs of the running transaction, kept in the format of the log arena: address, topic count, data
// bytes, topics as numbers, data words. tx_end copies them when the transaction succeeds.
#ifndef GE_STATE_LOG_H
#define GE_STATE_LOG_H
#include "state_journal.h"

GE_FN void log_put(thread const Lane& L, uint i, uint value) {
    if (i < L.logs && L.fault == 0) L.g->lane_logs[lane_ix(L.lane, lane_log_words(*L.p), i)] = value;
}
// Reserves a log. The handle is (topics << 28) | first word.
GE_FN uint log_begin(thread Lane& L, Addr addr, uint topics, uint data_len) {
    uint at = L.logs;
    uint data = (data_len >> 2) + ((data_len & 3u) != 0 ? 1u : 0u);
    uint words = GE_LOG_HEADER + 8u * topics + data;
    if (words > L.p->lane_log_cap - at) {
        lane_fault(L, GE_ST_RETRY_LOG, words);
        return 0;
    }
    L.logs = at + words;
    ++L.log_count;
    if (L.fault == 0u) {
        uint cap = lane_log_words(*L.p);
        device uint* dst = L.g->lane_logs;
        GE_UNROLL for (uint i = 0; i < 5u; ++i) dst[lane_ix(L.lane, cap, at + i)] = addr.w[i];
        dst[lane_ix(L.lane, cap, at + 5u)] = topics;
        dst[lane_ix(L.lane, cap, at + 6u)] = data_len;
    }
    return (topics << 28) | at;
}
GE_FN void log_topic(thread Lane& L, uint log, uint i, U256 topic) {
    uint at = (log & 0x0fffffffu) + GE_LOG_HEADER + 8u * i;
    if (L.fault != 0u || at + 8u > L.logs) return;
    uint cap = lane_log_words(*L.p);
    device uint* dst = L.g->lane_logs;
    GE_UNROLL for (uint k = 0; k < 8u; ++k) dst[lane_ix(L.lane, cap, at + k)] = topic.l[k];
}
// Data bytes 4 * i .. 4 * i + 3 in wire order. Bytes past the end of the data must be zero.
GE_FN void log_word(thread Lane& L, uint log, uint i, uint w) {
    log_put(L, (log & 0x0fffffffu) + GE_LOG_HEADER + 8u * (log >> 28) + i, w);
}
#endif
