// Test and measurement kernels of the precompiles. tests/precompiles*.zig is the host side.
#include "abi.h"
#include "u256.h"
#include "keccak.h"
#include "precompile.h"
#include "precompile_recover.h"

struct PreItem { uint id; uint off; uint len; uint gas; };  // off: word offset in the input arena
struct PreUnitTable {
    device const PreItem* items;
    device const uint* data;
    device uint4* results;  // status, gas, output bytes, slices
    device uint* out;       // `stride` words per item
};
// slice: work units per slice, 0 runs the call through precompile_run.
struct PreUnitParams { uint base; uint stride; uint slice; };

struct PreArena {
    device const uint* at;
    uint operator()(uint i) const { return at[i]; }
};

// Runs a call slice by slice. Only `out`, in device memory, and s.at survive between slices, as in
// a lane that is suspended.
static uint4 pre_unit_sliced(PreItem item, thread const PreArena& in, device uint* save, uint stride, uint budget) {
    PreSlice s = {0u, 0u};
    PreResult r = {GE_ST_NONE, 0u, 0u};
    uint n = 0;
    for (; n < 4096u && r.status == GE_ST_NONE; ++n) {
        uint out[256];
        for (uint i = 0; i < 256u; ++i) out[i] = n == 0u ? 0xdeadbeefu : save[i];
        s.budget = budget;
        r = precompile_slice(item.id, in, item.len, item.gas, out, s);
        for (uint i = 0; i < min(stride, 256u); ++i) save[i] = out[i];
    }
    return uint4(r.status, r.gas, r.out_len, n);
}

kernel void pre_unit(constant PreUnitTable& g [[buffer(0)]], constant PreUnitParams& p [[buffer(1)]],
                     uint t [[thread_position_in_grid]]) {
    uint k = p.base + t;
    PreItem item = g.items[k];
    PreArena in = {g.data + item.off};
    device uint* save = g.out + ulong(k) * p.stride;
    if (!precompile_active(item.id)) {
        g.results[k] = uint4(0u);
        return;
    }
    if (p.slice != 0u) {
        g.results[k] = pre_unit_sliced(item, in, save, p.stride, p.slice);
        return;
    }
    uint out[256];
    for (uint i = 0; i < min(p.stride, 256u); ++i) out[i] = 0xdeadbeefu;
    PreResult r = precompile_run(item.id, in, item.len, item.gas, out);
    g.results[k] = uint4(r.status, r.gas, r.out_len, 1u);
    for (uint i = 0; i < min(p.stride, 256u); ++i) save[i] = out[i];
}

// ------------------------------------------------------------ batch sender recovery
kernel void recover(constant RecoverTable& g [[buffer(0)]], constant RecoverParams& p [[buffer(1)]],
                    uint t [[thread_position_in_grid]]) {
    g.out[p.base + t] = recover_sender(g.items[p.base + t], p.low_s != 0u);
}
