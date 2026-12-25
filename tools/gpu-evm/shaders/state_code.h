// Code: table records and code created by the running group.
//
// A created code is a block of lane_code: header, code words, at least 36 zero bytes, jumpdest
// bitmap. Blocks form a stack. The id is GE_CODE_LANE | word offset of the block.
#ifndef GE_STATE_CODE_H
#define GE_STATE_CODE_H
#include "state_journal.h"

#define GE_LC_LEN 0u      // bytes
#define GE_LC_JUMP 1u     // word offset of the bitmap inside the block
#define GE_LC_HASHED 2u   // 1 when the digest is valid
#define GE_LC_HASH 8u
#define GE_LC_HEAD 16u    // header words
#define GE_LC_PAD 9u      // zero words behind the code

struct CodeView { device const uint* words; device const uint* jumpdests; uint len; };
struct CodeWords {
    device const uint* at;
    uint operator()(uint i) const { return at[i]; }
};

GE_FN uint code_words(uint len) { return (len >> 2) + ((len & 3u) != 0 ? 1u : 0u); }
GE_FN device uint* code_block(thread const Lane& L, uint code) {
    return L.g->lane_code + ulong(L.lane) * lane_code_words(*L.p) + (code & GE_CODE_MASK);
}
// Any code id. After a fault the view is empty, because the block may not exist.
GE_FN CodeView code_view(thread const Lane& L, uint code) {
    if ((code & GE_CODE_LANE) != 0 && L.fault == 0) {
        device const uint* b = code_block(L, code);
        return {b + GE_LC_HEAD, b + b[GE_LC_JUMP], b[GE_LC_LEN]};
    }
    device const CodeRec& r = L.g->codes[(code & GE_CODE_LANE) != 0 ? 0u : code & GE_CODE_MASK];
    return {L.g->code + (r.off >> 2), L.g->jumpdests + r.jumpdests, r.len};
}

// Reserves a code of `len` bytes. Write it with code_word, then call code_finish.
GE_FN uint code_begin(thread Lane& L, uint len) {
    uint words = code_words(len);
    uint total = GE_LC_HEAD + words + GE_LC_PAD + (len >> 5) + 1u;
    uint room = lane_code_words(*L.p) - L.code;
    if (len > L.p->lane_code_cap || total > room) {
        lane_fault(L, GE_ST_RETRY_CODE, len);
        return GE_CODE_LANE;
    }
    uint id = GE_CODE_LANE | L.code;
    device uint* b = code_block(L, id);
    b[GE_LC_LEN] = len;
    b[GE_LC_JUMP] = GE_LC_HEAD + words + GE_LC_PAD;
    b[GE_LC_HASHED] = 0;
    for (uint i = 0; i < GE_LC_PAD; ++i) b[GE_LC_HEAD + words + i] = 0;
    L.code += total;
    return id;
}
// Stores code bytes 4 * i .. 4 * i + 3 in wire order.
GE_FN void code_word(thread Lane& L, uint code, uint i, uint wire_word) {
    uint at = (code & GE_CODE_MASK) + GE_LC_HEAD;
    if (L.fault == 0 && at < L.code && i < L.code - at) code_block(L, code)[GE_LC_HEAD + i] = wire_word;
}

// Marks every JUMPDEST that is not push data. One bit per code byte.
GE_FN void code_jumpdests(device uint* words, uint len, device uint* bitmap) {
    uint count = code_words(len);
    uint skip = 0;
    uint bits = 0;
    for (uint i = 0; i < count; ++i) {
        uint w = words[i];
        for (uint k = 0; k < 4u; ++k) {
            uint op = (w >> (8u * k)) & 0xffu;
            bool live = skip == 0;
            if (live && op == 0x5bu) bits |= 1u << ((4u * i + k) & 31u);
            uint push = op - 0x5fu;
            skip = live ? (push <= 32u ? push : 0u) : skip - 1u;
        }
        if ((i & 7u) == 7u) {
            bitmap[i >> 3] = bits;
            bits = 0;
        }
    }
    // For lengths of 29 to 31 bytes modulo 32 the loop has written the last word already.
    if ((count >> 3) <= (len >> 5)) bitmap[count >> 3] = (count & 7u) != 0 ? bits : 0u;
}

GE_FN U256 code_digest(device uint* block) {
    CodeWords in = {block + GE_LC_HEAD};
    U256 h = keccak_read(in, block[GE_LC_LEN]);
    for (uint i = 0; i < 8u; ++i) block[GE_LC_HASH + i] = h.l[i];
    block[GE_LC_HASHED] = 1;
    return h;
}
// Completes a code: clears the bytes behind it, builds the bitmap and, on request, the digest.
GE_FN void code_finish(thread Lane& L, uint code, bool hash) {
    if (L.fault != 0) return;
    device uint* b = code_block(L, code);
    uint len = b[GE_LC_LEN];
    if ((len & 3u) != 0) b[GE_LC_HEAD + (len >> 2)] &= (1u << (8u * (len & 3u))) - 1u;
    code_jumpdests(b + GE_LC_HEAD, len, b + b[GE_LC_JUMP]);
    if (hash) code_digest(b);
}

GE_FN U256 code_hash(thread const Lane& L, uint code) {
    if ((code & GE_CODE_LANE) != 0) {
        if (L.fault != 0) return u256_zero();
        device uint* b = code_block(L, code);
        if (b[GE_LC_HASHED] != 1u) return code_digest(b);
        U256 h;
        for (uint i = 0; i < 8u; ++i) h.l[i] = b[GE_LC_HASH + i];
        return h;
    }
    if ((code & GE_CODE_MASK) == 0) {
        // keccak256 of the empty string
        return {{0x5d85a470u, 0x7bfad804u, 0xca82273bu, 0xe500b653u,
                 0xdcc703c0u, 0x927e7db2u, 0x86f7233cu, 0xc5d24601u}};
    }
    return L.g->codes[code & GE_CODE_MASK].hash;
}
// True for an EIP-7702 designator. Before Prague such a code is ordinary code.
GE_FN bool code_delegates(thread const Lane& L, uint code) {
    if (GE_FORK < GE_FORK_PRAGUE || (code & GE_CODE_LANE) != 0 || (code & GE_CODE_MASK) == 0) return false;
    return (L.g->codes[code & GE_CODE_MASK].flags & GE_CODE_DELEGATION) != 0;
}

// Init code is dropped when its creation ends. Code that was deployed in between stays.
GE_FN uint code_mark(thread const Lane& L) { return L.code; }
GE_FN void code_release(thread Lane& L, uint mark) { L.code = min(L.code, max(mark, L.code_keep)); }
#endif
