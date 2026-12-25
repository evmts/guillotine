// Execution kernels of the interpreter tier.
//
//   exec        runs groups until the counter GE_CT_NEXT passes Params.group_count
//   exec_sizes  reports the scratch words per lane for the caps in Params
//
// Lane protocol. A lane works with a budget of Params.step_budget work units per dispatch. It takes
// new groups while at least half of the budget is left, so GE_CT_NEXT can end below group_count: the
// host dispatches again without clearing the counter. A lane that runs out of budget raises
// GE_ST_RETRY_STEPS, or with GE_PF_SUSPEND stores itself in lane_save, marks word 0 of its area and
// counts itself in GE_CT_SUSPENDED. A dispatch with GE_PF_RESUME continues the stored lanes first.
#include "interp.h"

// Work units of one transaction outside of its opcodes.
#define GE_TX_UNITS 64u
// Word 0 of a suspended lane. Compiled units use the same buffer with another mark.
#define GE_SAVE_MARK 0x494e5450u

// A suspended lane.
struct Saved {
    uint active;   // GE_SAVE_MARK while the record waits for a resume
    uint at;       // position of the transaction in the group
    uint inside;   // 1: in the middle of the transaction, 0: before it starts
    uint reserved;
    Vm v;
};
constant uint GE_SAVE_WORDS = (sizeof(Saved) / 4u + 7u) & ~7u;

GE_FN Space save_space(constant Gpu& g, uint lane) { return Space{g.lane_save, lane, GE_SAVE_WORDS}; }
GE_FN bool can_save(constant Gpu& g, constant Params& p) {
    return (p.flags & GE_PF_SUSPEND) != 0u && g.lane_save != nullptr;
}
GE_SLOW void lane_store_state(constant Gpu& g, thread Vm& v, uint at, bool inside) {
    vm_count(v);
    Saved s;
    s.active = GE_SAVE_MARK;
    s.at = at;
    s.inside = inside ? 1u : 0u;
    s.reserved = 0u;
    s.v = v;
    words_store(save_space(g, v.L.lane), 0u, s);
    lane_count(v.L, GE_CT_SUSPENDED);
}
GE_SLOW void lane_load_state(constant Gpu& g, constant Params& p, uint lane, thread Vm& v, thread uint& at,
                             thread bool& inside) {
    Saved s;
    Space area = save_space(g, lane);
    words_load(area, 0u, s);
    area.base[lane_ix(lane, GE_SAVE_WORDS, 0u)] = 0u;
    v = s.v;
    v.L.g = &g;
    v.L.p = &p;
    v.L.lane = lane;
    v.r.left = int(p.step_budget);
    v.r.from = v.r.left;
    at = s.at;
    inside = s.inside != 0u;
}

// True when the lane has to continue its group. The first dispatch of a run clears old marks.
GE_FN bool lane_waits(constant Gpu& g, constant Params& p, uint lane) {
    if (!can_save(g, p)) return false;
    device uint& mark = g.lane_save[lane_ix(lane, GE_SAVE_WORDS, 0u)];
    if ((p.flags & GE_PF_RESUME) != 0u) return mark == GE_SAVE_MARK;
    mark = 0u;
    return false;
}

GE_SLOW bool lane_begin(thread Vm& v, uint tx) {
    vm_spend(v.r, GE_TX_UNITS);
    bool go = tx_begin(v.L, tx, v.t);
    v.r.from = v.r.left;
    v.r.extra = 0u;
    if (go) tx_enter(v);
    return go;
}
GE_SLOW void lane_end(thread Vm& v) { group_end(v.L); }

// Runs the transactions of the lane's group from position `at`. False: the lane is suspended.
GE_FN bool lane_group(constant Gpu& g, constant Params& p, thread Vm& v, uint at, bool inside) {
    Group group = g.groups[v.L.group];
    for (; at < group.count && v.L.fault == 0u; ++at) {
        bool go = inside;
        if (!inside) {
            if (v.r.left <= 0) {
                if (can_save(g, p)) {
                    lane_store_state(g, v, at, false);
                    return false;
                }
                lane_fault(v.L, GE_ST_RETRY_STEPS, at);
                break;
            }
            go = lane_begin(v, g.order[group.first + at]);
        }
        inside = false;
        if (!go) continue;
        vm_run(v);
        if (v.L.fault == 0u && (v.f.flags & GE_FR_DONE) == 0u) {
            if (can_save(g, p)) {
                lane_store_state(g, v, at, true);
                return false;
            }
            lane_fault(v.L, GE_ST_RETRY_STEPS, at);
        }
        if (v.L.fault == 0u) tx_leave(v);
    }
    lane_end(v);
    return true;
}

kernel void exec(constant Gpu& g [[buffer(0)]], constant Params& p [[buffer(1)]],
                 uint lane [[thread_position_in_grid]]) {
    Vm v;
    int enough = int(p.step_budget / 2u);
    bool ready = true;  // false once the lane is suspended
    int left = int(p.step_budget);
    if (lane_waits(g, p, lane)) {
        uint at = 0;
        bool inside = false;
        lane_load_state(g, p, lane, v, at, inside);
        ready = lane_group(g, p, v, at, inside);
        left = v.r.left;
    }
    // Every round hands out one group to each lane that still wants one.
    for (uint round = 0; round <= p.group_count; ++round) {
        uint want = ready && left > enough ? 1u : 0u;
        uint total = simd_sum(want);
        uint before = simd_prefix_exclusive_sum(want);
        if (total == 0u) break;
        uint next = 0;
        if (simd_is_first()) {
            next = atomic_fetch_add_explicit(&g.counters[GE_CT_NEXT], total, memory_order_relaxed);
        }
        next = simd_broadcast_first(next);
        if (next >= p.group_count) break;
        uint id = next + before;
        if (want == 0u || id >= p.group_count) continue;
        v.L = lane_init(g, p, lane, p.group_base + id);
        v.r.left = left;
        ready = lane_group(g, p, v, 0u, false);
        left = v.r.left;
    }
}

kernel void exec_sizes(constant Gpu& g [[buffer(0)]], constant Params& p [[buffer(1)]]) {
    device uint* n = g.spare[0];
    n[0] = lane_stack_words(p);
    n[1] = lane_mem_words(p);
    n[2] = lane_overlay_words(p);
    n[3] = lane_journal_words(p);
    n[4] = lane_frame_words(p);
    n[5] = lane_log_words(p);
    n[6] = lane_code_words(p);
    n[7] = GE_SAVE_WORDS;
}
