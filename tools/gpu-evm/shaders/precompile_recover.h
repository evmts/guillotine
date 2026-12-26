// Batch recovery of transaction senders. Optional: the engine takes transactions whose sender is
// already known, this kernel computes the senders for a host that has signatures.
//
// One thread recovers one signature. The host keeps a dispatch below a second (about 2^18 threads).
#ifndef GE_PRECOMPILE_RECOVER_H
#define GE_PRECOMPILE_RECOVER_H
#include "precompile_secp.h"

struct RecoverItem {      // 28 words, 112 bytes
    U256 hash;            // 0   signing hash as a number
    U256 r;               // 8
    U256 s;               // 16
    uint odd;             // 24  parity of the nonce point (yParity)
    uint reserved[3];     // 25
};
struct RecoverResult {    // 6 words, 24 bytes
    uint ok;              // 0   1 when a key exists
    Addr sender;          // 1   zero when ok is 0
};
struct RecoverTable { device RecoverResult* out; device const RecoverItem* items; };
struct RecoverParams { uint base; uint low_s; };  // low_s = 1 refuses s above n / 2 (EIP-2)

GE_FN RecoverResult recover_sender(RecoverItem item, bool low_s) {
    RecoverResult r = {0u, {{0u, 0u, 0u, 0u, 0u}}};
    if (low_s) {
        U256 top = u256_shr_bits(GE_SECP_N, 1u);
        if (u256_gt(item.s, top)) return r;
    }
    U256 x, y;
    if (item.odd > 1u || !secp_recover(item.hash, item.r, item.s, item.odd, x, y)) return r;
    r.ok = 1u;
    r.sender = addr_u256(keccak_words64(x, y));
    return r;
}
#endif
