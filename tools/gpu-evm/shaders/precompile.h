// The EVM precompiles. The interpreter calls precompile_run or precompile_slice for every active
// precompile except identity (0x04), which it copies itself after precompile_identity_gas.
//
// Precompiles that need large code or large private memory exist only when GE_HEAVY is 1. With
// GE_HEAVY 0 they return GE_ST_RETRY_PRECOMPILE after the gas and length checks. A precompile
// without an implementation returns GE_ST_UNSUPPORTED_PRECOMPILE at the same place.
#ifndef GE_PRECOMPILE_H
#define GE_PRECOMPILE_H
#include "abi.h"
#include "u256.h"
#include "keccak.h"
#include "precompile_input.h"
#include "precompile_gas.h"
#include "precompile_hash.h"
#include "precompile_secp.h"
#include "precompile_p256.h"
#include "precompile_modexp.h"

// Work units: about 64 lane-cycles each, comparable with one simple opcode of the interpreter.
#define GE_PRE_SHA256_UNITS 48u    // per block
#define GE_PRE_RIPEMD_UNITS 64u    // per block
#define GE_PRE_BLAKE2_UNITS 8u     // per round
#define GE_PRE_ECRECOVER_UNITS 20000u
#define GE_PRE_P256_UNITS 35000u
// One slice of precompile_run. Longer calls need precompile_slice.
#define GE_PRE_RUN_BUDGET 4000000u

GE_FN PreResult pre_missing(uint cost) {
    return PreResult{GE_HEAVY != 0u ? GE_ST_UNSUPPORTED_PRECOMPILE : GE_ST_RETRY_PRECOMPILE, cost, 0u};
}

// Runs a call until it is finished or s.budget is used up. In the second case the status is
// GE_ST_NONE: keep s.at and all 256 words of `out`, then call again with the same input, the same
// gas and a new budget. Start with s.at = 0. Every slice makes progress, also with a budget of 0.
template <typename In>
GE_FN PreResult precompile_slice(uint id, thread const In& in, uint len, uint gas, thread uint* out,
                                 thread PreSlice& s) {
    ModexpLens lens;
    PreResult r = precompile_check(id, in, len, gas, lens);
    if (r.status != GE_ST_NONE) return r;
    switch (id) {
        case 0x02u: {
            uint h[8];
            sha256_run(in, len, h);
            GE_UNROLL for (uint i = 0; i < 8u; ++i) out[i] = bswap32(h[i]);
            pre_spend(s, pre_hash_blocks(len) * GE_PRE_SHA256_UNITS);
            return pre_done(r.gas, 32u);
        }
        case 0x03u: {
            uint h[5];
            rmd_run(in, len, h);
            GE_UNROLL for (uint i = 0; i < 8u; ++i) out[i] = i < 3u ? 0u : h[i - 3u];
            pre_spend(s, pre_hash_blocks(len) * GE_PRE_RIPEMD_UNITS);
            return pre_done(r.gas, 32u);
        }
        case 0x09u: {
            uint start = s.at;
            bool done = blake2f_run(in, out, s, max(s.budget / GE_PRE_BLAKE2_UNITS, 1u));
            pre_spend(s, (s.at - start + 1u) * GE_PRE_BLAKE2_UNITS);
            if (!done) return r;
            return pre_done(r.gas, 64u);
        }
        case 0x01u: {
            if (GE_HEAVY == 0u) return pre_missing(r.gas);
            pre_spend(s, GE_PRE_ECRECOVER_UNITS);
            return pre_done(r.gas, ecrecover_run(in, len, out));
        }
        case 0x100u: {
            if (GE_HEAVY == 0u) return pre_missing(r.gas);
            pre_spend(s, GE_PRE_P256_UNITS);
            return pre_done(r.gas, p256verify_run(in, len, out));
        }
        case 0x05u: {
            if (GE_HEAVY == 0u) return pre_missing(r.gas);
            // Only Cancun and Prague allow longer numbers; they cost more than 5,000 gas.
            if (lens.modulus > 1024u || lens.exponent >= 1u << 28) return pre_missing(r.gas);
            if (!modexp_run(in, len, lens, out, s)) return r;
            return pre_done(r.gas, lens.modulus);
        }
        case 0x06u:
        case 0x07u:
        case 0x08u: return pre_missing(r.gas);
        default: return PreResult{GE_ST_UNSUPPORTED_PRECOMPILE, r.gas, 0u};
    }
}

// Runs a call to its end. A call that needs more work than one dispatch should hold is refused
// with GE_ST_UNSUPPORTED_PRECOMPILE.
template <typename In>
GE_FN PreResult precompile_run(uint id, thread const In& in, uint len, uint gas, thread uint* out) {
    PreSlice s = {0u, GE_PRE_RUN_BUDGET};
    PreResult r = precompile_slice(id, in, len, gas, out, s);
    if (r.status == GE_ST_NONE) r.status = GE_ST_UNSUPPORTED_PRECOMPILE;
    return r;
}
#endif
