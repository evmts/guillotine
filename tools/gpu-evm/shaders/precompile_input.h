// Input, result and slicing types shared by all precompile headers.
//
// In: a functor, uint operator()(uint i) const returns wire-order input word i. The helpers never
// call it for words behind the input, and they mask the bytes of the last word that lie behind it.
#ifndef GE_PRECOMPILE_INPUT_H
#define GE_PRECOMPILE_INPUT_H
#include "u256.h"

// status: GE_ST_SUCCESS, or GE_ST_PRECOMPILE / GE_ST_OUT_OF_GAS (the call fails and burns all of its gas),
//         GE_ST_UNSUPPORTED_PRECOMPILE, GE_ST_RETRY_PRECOMPILE, or GE_ST_NONE for a call that needs
//         another slice (precompile_slice only).
// gas:    the cost of the call; the whole forwarded gas when the call fails.
// out_len: bytes of output, wire order, at the start of `out`.
struct PreResult { uint status; uint gas; uint out_len; };

// Position of a long call. `at` starts at 0. `budget` counts work units (GE_PRE_UNIT_CYCLES
// lane-cycles each) and drops by the work done.
struct PreSlice { uint at; uint budget; };

GE_FN PreResult pre_fail(uint status, uint gas) { return PreResult{status, gas, 0u}; }
GE_FN PreResult pre_done(uint cost, uint out_len) { return PreResult{GE_ST_SUCCESS, cost, out_len}; }
GE_FN void pre_spend(thread PreSlice& s, uint units) { s.budget -= min(s.budget, units); }

// Input word i. Bytes past `len` are zero.
template <typename In>
GE_FN uint pre_word(thread const In& in, uint len, uint i) {
    uint whole = len >> 2;
    if (i < whole) return in(i);
    uint bits = (len & 3u) * 8u;
    if (i > whole || bits == 0u) return 0u;
    return in(i) & ((1u << bits) - 1u);
}
// Input word i of the message followed by the byte 0x80 and zeros.
template <typename In>
GE_FN uint pre_pad_word(thread const In& in, uint len, uint i) {
    uint whole = len >> 2;
    if (i < whole) return in(i);
    if (i > whole) return 0u;
    uint bits = (len & 3u) * 8u;
    uint w = bits == 0u ? 0u : in(i) & ((1u << bits) - 1u);
    return w | (0x80u << bits);
}
// The 32 bytes from input word i as a number.
template <typename In>
GE_FN U256 pre_u256(thread const In& in, uint len, uint i) {
    U256 r;
    GE_UNROLL for (uint k = 0; k < 8u; ++k) r.l[7u - k] = bswap32(pre_word(in, len, i + k));
    return r;
}
// Writes a number as 32 output bytes from output word i.
GE_FN void pre_put(thread uint* out, uint i, U256 value) {
    GE_UNROLL for (uint k = 0; k < 8u; ++k) out[i + k] = bswap32(value.l[7u - k]);
}
#endif
