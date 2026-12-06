//! Mainnet JIT heuristic auditor: measures exact per-contract True Positives,
//! False Positives (wasted compiles: unamortized vs anti-JIT execution regression),
//! False Negatives (missed opportunities), break-even thresholds, and clairvoyant
//! oracle regret on real Ethereum mainnet blocks.
//!
//! Runs deterministic paired passes (Pass A: pure interpreter, Pass B: pre-compiled
//! all-JIT, plus uninstrumented wall-clock baselines and live Pass C cross-checks)
//! over an arbitrary mainnet block bundle with 100% receipt status+gas verification.

const std = @import("std");
const builtin = @import("builtin");
const evm = @import("guillotine");
const voltaire = @import("voltaire");
const replay = @import("main.zig");

const audit = evm.jit.audit;
const AuditRecorder = audit.AuditRecorder;
const FrameEvent = audit.FrameEvent;
const StaticProfile = audit.StaticProfile;

pub const std_options: std.Options = .{ .log_level = .err };

const AuditInterpConfig = blk: {
    var c = replay.EvmConfig;
    c.enable_jit_audit = true;
    break :blk c;
};
const AuditInterpEvm = evm.Evm(AuditInterpConfig);

const AuditJitConfig = blk: {
    var c = replay.JitEvmConfig;
    c.enable_jit_audit = true;
    break :blk c;
};
const AuditJitEvm = evm.Evm(AuditJitConfig);

const AuditOpts = struct {
    bundle_path: []const u8 = ".cache/mainnet-blocks/26560000-26560199.json",
    reps: usize = 3,
    json_out: ?[]const u8 = null,
    skip_uninstrumented: bool = false,
    skip_live_pass_c: bool = false,
};

fn parseArgs(args: []const []const u8) !AuditOpts {
    var opts = AuditOpts{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--bundle")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.bundle_path = args[i];
        } else if (std.mem.eql(u8, a, "--reps")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.reps = try std.fmt.parseInt(usize, args[i], 10);
            if (opts.reps == 0) return error.InvalidArgument;
        } else if (std.mem.eql(u8, a, "--json")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.json_out = args[i];
        } else if (std.mem.eql(u8, a, "--skip-uninstrumented")) {
            opts.skip_uninstrumented = true;
        } else if (std.mem.eql(u8, a, "--skip-live-pass-c")) {
            opts.skip_live_pass_c = true;
        } else {
            return error.UnknownArgument;
        }
    }
    return opts;
}

const AlignedFrame = struct {
    contract_id: u32,
    block_idx: u16,
    depth: u16,
    self_gas: u32,
    gas_forwarded: u32,
    interp_self_ns: u32,
    jit_self_ns: u32,
};

const GroundTruthClass = enum {
    ineligible,
    should_jit,
    unamortized,
    anti_jit,
};

const ContractTruth = struct {
    cid: u32,
    hash: [32]u8,
    first_addr: [20]u8,
    first_block: u16,
    profile: StaticProfile,
    calls: u32 = 0,
    calls_second_half: u32 = 0,
    self_gas_total: u64 = 0,
    self_gas_second_half: u64 = 0,
    interp_ns_total: u64 = 0,
    jit_ns_total: u64 = 0,
    interp_ns_second_half: u64 = 0,
    jit_ns_second_half: u64 = 0,
    /// First 1-based call index where cumulative (interp - jit) >= compile_ns_median, or 0 if never.
    breakeven_call: u32 = 0,
    breakeven_gas: u64 = 0,
    truth_class: GroundTruthClass = .ineligible,
};

const UninstRow = struct {
    label: []const u8,
    jit: bool,
    threshold: u32,
    capacity: usize,
    cost_weighted: bool,
    cold_ms: f64,
    realistic_warm_ms: f64,
    compiles: u64,
    evictions: u64,
    rejects: u64,
    native_frames: u64,
    interpreted_frames: u64,
};

const LivePassCRow = struct {
    label: []const u8,
    threshold: u32,
    capacity: usize,
    cost_weighted: bool,
    wall_ms: f64,
    compiles: u64,
    evictions: u64,
    rejects: u64,
    compile_ms: f64,
    native_frames: u64,
    interp_frames: u64,
    self_exec_ms: f64,
    /// Exact realized net gain across all compiled contracts vs Pass A interp baseline (ms).
    realized_gain_ms: f64,
    tp: u32,
    fp: u32,
    fp_unamort: u32,
    fp_antijit: u32,
    fn_cnt: u32,
    tn: u32,
};

const PolicyKind = enum {
    oracle_sync,
    oracle_async,
    call_count,
    cost_weighted,
    gas_budget,
    interp_time_budget,
    static_gas_budget,
    async_call_count,
    async_gas_budget,
};

const PolicySpec = struct {
    name: []const u8,
    kind: PolicyKind,
    threshold: u32 = 2,
    capacity: usize = 24576,
    bytes_per_hit: u32 = 0,
    min_code_bytes: u32 = 0,
    min_gas: u64 = 0,
    gas_per_byte: u64 = 0,
    time_mult_x10: u64 = 10, // e.g. 10 = 1.0x estimated compile_ns
    skip_proxies: bool = false,
    min_alu_pct: u32 = 0,
    require_loop_or_gas: u64 = 0,
    min_avg_gas: u64 = 0,
    min_calls: u32 = 0,
};

const SimResult = struct {
    name: []const u8,
    compiled_contracts: u32 = 0,
    total_compiles: u64 = 0,
    evictions: u64 = 0,
    tp: u32 = 0,
    fp: u32 = 0,
    fp_unamort: u32 = 0,
    fp_antijit: u32 = 0,
    fp_zero_post: u32 = 0,
    fn_cnt: u32 = 0,
    tn: u32 = 0,
    ineligible_cnt: u32 = 0,
    compile_ns_total: u64 = 0,
    compile_ns_fp: u64 = 0,
    compile_ns_tp: u64 = 0,
    native_frames: u64 = 0,
    interp_frames: u64 = 0,
    /// Sum of (interp - jit - compile) across all contracts (positive = faster than interp).
    net_gain_ns: i64 = 0,
    /// Exact milliseconds lost on FP contracts.
    fp_regret_ns: u64 = 0,
    /// Exact milliseconds missed on FN contracts (oracle_gain of uncompiled positives).
    fn_regret_ns: u64 = 0,
    /// Exact milliseconds missed on TP contracts before they compiled (oracle_gain - realized_gain).
    late_regret_ns: u64 = 0,
    /// Sum of oracle_gain across all Oracle Positives (ceiling).
    oracle_ceiling_ns: u64 = 0,
    /// Sum of oracle_gain for TPs (for time-weighted recall).
    tp_oracle_gain_ns: u64 = 0,
    /// Realistic warm (second half blocks) net gain (ms).
    second_half_net_gain_ns: i64 = 0,
    second_half_compile_ns: u64 = 0,
};

fn initVm(comptime Vm: type, allocator: std.mem.Allocator, db: *evm.Database, bundle: *const replay.Bundle) !*Vm {
    const vm = try allocator.create(Vm);
    errdefer allocator.destroy(vm);
    vm.* = try Vm.init(
        allocator,
        db,
        .{
            .chain_id = bundle.chain_id,
            .number = bundle.start_block,
            .timestamp = bundle.blocks[0].timestamp,
            .difficulty = 0,
            .gas_limit = bundle.blocks[0].gas_limit,
            .coinbase = bundle.blocks[0].coinbase,
            .base_fee = bundle.blocks[0].base_fee,
            .prev_randao = bundle.blocks[0].prev_randao,
        },
        .{
            .gas_limit = bundle.blocks[0].gas_limit,
            .coinbase = bundle.blocks[0].coinbase,
            .chain_id = bundle.chain_id,
        },
        0,
        voltaire.ZERO_ADDRESS,
    );
    return vm;
}

fn runUninstrumentedConfig(
    io: std.Io,
    allocator: std.mem.Allocator,
    bundle: *const replay.Bundle,
    pre: *const replay.TruePrestate,
    label: []const u8,
    use_jit: bool,
    jit_cfg: replay.JitRuntimeConfig,
) !UninstRow {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    try replay.populateFromTruePrestate(&db, bundle, pre);

    if (use_jit) {
        const vm = try initVm(replay.JitEvmType, allocator, &db, bundle);
        defer {
            vm.deinit();
            allocator.destroy(vm);
        }
        try replay.configureJitEx(replay.JitEvmType, vm, jit_cfg);
        const st = try replay.replayAllBlocks(replay.JitWorkerEvm, io, allocator, &db, vm, bundle, &.{}, jit_cfg, null, 5);
        if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
        const c = if (vm.jit_bridge.cache) |*cache| cache else null;
        return .{
            .label = label,
            .jit = true,
            .threshold = jit_cfg.policy.call_threshold,
            .capacity = jit_cfg.policy.cache_capacity,
            .cost_weighted = jit_cfg.policy.bytes_per_hit > 0,
            .cold_ms = @as(f64, @floatFromInt(st.elapsed_ns)) / 1e6,
            .realistic_warm_ms = @as(f64, @floatFromInt(st.realistic_warm_ns)) / 1e6,
            .compiles = if (c) |cache| cache.compiles else 0,
            .evictions = if (c) |cache| cache.evictions else 0,
            .rejects = if (c) |cache| cache.admission_rejects else 0,
            .native_frames = vm.jit_bridge.stats.native_frames,
            .interpreted_frames = vm.jit_bridge.stats.interpreted_frames,
        };
    } else {
        const vm = try initVm(replay.EvmType, allocator, &db, bundle);
        defer {
            vm.deinit();
            allocator.destroy(vm);
        }
        const st = try replay.replayAllBlocks(replay.WorkerEvm, io, allocator, &db, vm, bundle, &.{}, .{}, null, 5);
        if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
        return .{
            .label = label,
            .jit = false,
            .threshold = 0,
            .capacity = 0,
            .cost_weighted = false,
            .cold_ms = @as(f64, @floatFromInt(st.elapsed_ns)) / 1e6,
            .realistic_warm_ms = @as(f64, @floatFromInt(st.realistic_warm_ns)) / 1e6,
            .compiles = 0,
            .evictions = 0,
            .rejects = 0,
            .native_frames = 0,
            .interpreted_frames = 0,
        };
    }
}

fn medianU32(buf: []u32) u32 {
    std.mem.sort(u32, buf, {}, std.sort.asc(u32));
    return buf[buf.len / 2];
}

/// Linear regression `compile_ns ≈ a + b * code_len` across all eligible contracts.
const CompileModel = struct {
    intercept_ns: f64,
    slope_ns_per_byte: f64,
    r2: f64,
};

fn fitCompileModel(contracts: []const ContractTruth) CompileModel {
    var n: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    for (contracts) |c| {
        if (!c.profile.eligible) continue;
        const x: f64 = @floatFromInt(c.profile.code_len);
        const y: f64 = @floatFromInt(c.profile.compile_ns_median);
        n += 1;
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
    }
    if (n < 2) return .{ .intercept_ns = 3000.0, .slope_ns_per_byte = 25.0, .r2 = 0.0 };
    const denom = n * sxx - sx * sx;
    const slope = if (denom > 0) (n * sxy - sx * sy) / denom else 25.0;
    const intercept = (sy - slope * sx) / n;
    const mean_y = sy / n;
    var ss_tot: f64 = 0;
    var ss_res: f64 = 0;
    for (contracts) |c| {
        if (!c.profile.eligible) continue;
        const x: f64 = @floatFromInt(c.profile.code_len);
        const y: f64 = @floatFromInt(c.profile.compile_ns_median);
        const pred = intercept + slope * x;
        ss_tot += (y - mean_y) * (y - mean_y);
        ss_res += (y - pred) * (y - pred);
    }
    const r2 = if (ss_tot > 0) 1.0 - (ss_res / ss_tot) else 0.0;
    return .{
        .intercept_ns = @max(intercept, 0.0),
        .slope_ns_per_byte = @max(slope, 1.0),
        .r2 = r2,
    };
}

/// Simulate a heuristic policy exactly over the aligned per-frame trace.
fn simulatePolicy(
    allocator: std.mem.Allocator,
    frames: []const AlignedFrame,
    contracts: []const ContractTruth,
    split_block: u16,
    model: CompileModel,
    spec: PolicySpec,
) !SimResult {
    const n_c = contracts.len;
    var res = SimResult{ .name = spec.name };

    // Per-contract simulation state
    const State = struct {
        hits: u32 = 0,
        cum_gas: u64 = 0,
        cum_interp_ns: u64 = 0,
        compiled: bool = false,
        ever_compiled: bool = false,
        compile_count: u32 = 0,
        post_calls: u32 = 0,
        compile_ns_spent: u64 = 0,
        post_interp_ns: u64 = 0,
        post_jit_ns: u64 = 0,
        // Second-half tracking
        sh_compile_ns: u64 = 0,
        sh_post_interp_ns: u64 = 0,
        sh_post_jit_ns: u64 = 0,
        // Async ready clock (simulated execution ns at which background compile finishes)
        async_queued: bool = false,
        async_ready_at_ns: u64 = 0,
        // LRU / recency timestamp for bounded cache simulation
        last_used: u64 = 0,
    };
    const st = try allocator.alloc(State, n_c);
    defer allocator.free(st);
    @memset(st, .{});

    var resident: usize = 0;
    var sim_clock_ns: u64 = 0;
    var step: u64 = 0;

    for (frames) |f| {
        step += 1;
        const cid = f.contract_id;
        const ct = &contracts[cid];
        const s = &st[cid];
        const in_sh = f.block_idx >= split_block;

        if (!ct.profile.eligible) {
            res.interp_frames += 1;
            sim_clock_ns += f.interp_self_ns;
            continue;
        }

        // Check if async background compile completed before this call
        if (s.async_queued and !s.compiled and sim_clock_ns >= s.async_ready_at_ns) {
            s.compiled = true;
            s.ever_compiled = true;
        }

        // Handle oracle policies directly
        if (spec.kind == .oracle_sync or spec.kind == .oracle_async) {
            const should_compile = if (spec.kind == .oracle_sync)
                ct.truth_class == .should_jit
            else
                ct.jit_ns_total < ct.interp_ns_total;
            if (should_compile) {
                if (!s.compiled) {
                    s.compiled = true;
                    s.ever_compiled = true;
                    s.compile_count += 1;
                    res.total_compiles += 1;
                    const cns: u64 = if (spec.kind == .oracle_sync) ct.profile.compile_ns_median else 0;
                    s.compile_ns_spent += cns;
                    if (in_sh) s.sh_compile_ns += cns;
                    sim_clock_ns += cns;
                }
                s.post_calls += 1;
                s.post_interp_ns += f.interp_self_ns;
                s.post_jit_ns += f.jit_self_ns;
                if (in_sh) {
                    s.sh_post_interp_ns += f.interp_self_ns;
                    s.sh_post_jit_ns += f.jit_self_ns;
                }
                res.native_frames += 1;
                sim_clock_ns += f.jit_self_ns;
            } else {
                res.interp_frames += 1;
                sim_clock_ns += f.interp_self_ns;
            }
            continue;
        }

        if (s.compiled) {
            s.hits +|= 1;
            s.last_used = step;
            s.post_calls += 1;
            s.post_interp_ns += f.interp_self_ns;
            s.post_jit_ns += f.jit_self_ns;
            if (in_sh) {
                s.sh_post_interp_ns += f.interp_self_ns;
                s.sh_post_jit_ns += f.jit_self_ns;
            }
            res.native_frames += 1;
            sim_clock_ns += f.jit_self_ns;
            continue;
        }

        // Not yet compiled: update hotness counters & check trigger
        s.hits +|= 1;
        const pre_gas = s.cum_gas;
        const pre_interp_ns = s.cum_interp_ns;

        var static_ok = true;
        if (spec.min_code_bytes > 0 and ct.profile.code_len < spec.min_code_bytes) static_ok = false;
        if (spec.skip_proxies and ct.profile.isLikelyProxy()) static_ok = false;
        if (spec.min_alu_pct > 0 and ct.profile.total_live_ops > 0) {
            const alu_pct = (@as(u64, ct.profile.alu_ops + ct.profile.mem_ops) * 100) / ct.profile.total_live_ops;
            if (alu_pct < spec.min_alu_pct) static_ok = false;
        }
        if (spec.min_calls > 0 and s.hits < spec.min_calls) static_ok = false;
        if (spec.min_avg_gas > 0 and s.hits > 1) {
            const avg_g = pre_gas / (s.hits - 1);
            if (avg_g < spec.min_avg_gas) static_ok = false;
        } else if (spec.min_avg_gas > 0) {
            static_ok = false;
        }

        const trigger: bool = if (!static_ok) false else switch (spec.kind) {
            .call_count, .async_call_count => s.hits >= spec.threshold,
            .cost_weighted => blk: {
                const pen: u32 = if (spec.bytes_per_hit > 0) ct.profile.code_len / spec.bytes_per_hit else 0;
                break :blk s.hits >= (spec.threshold +| pen);
            },
            .gas_budget, .async_gas_budget => blk: {
                const need = spec.min_gas + spec.gas_per_byte * @as(u64, ct.profile.code_len);
                break :blk pre_gas >= need;
            },
            .static_gas_budget => blk: {
                if (spec.require_loop_or_gas > 0 and ct.profile.num_loops == 0 and pre_gas < spec.require_loop_or_gas) {
                    break :blk false;
                }
                const need = spec.min_gas + spec.gas_per_byte * @as(u64, ct.profile.code_len);
                break :blk pre_gas >= need;
            },
            .interp_time_budget => blk: {
                const est_c: f64 = model.intercept_ns + model.slope_ns_per_byte * @as(f64, @floatFromInt(ct.profile.code_len));
                const need_ns: u64 = @intFromFloat(@max(est_c * (@as(f64, @floatFromInt(spec.time_mult_x10)) / 10.0), 1.0));
                break :blk pre_interp_ns >= need_ns;
            },
            else => false,
        };

        const is_async = spec.kind == .async_call_count or spec.kind == .async_gas_budget;

        if (trigger and is_async) {
            if (!s.async_queued) {
                s.async_queued = true;
                s.async_ready_at_ns = sim_clock_ns + ct.profile.compile_ns_median;
                s.compile_count += 1;
                res.total_compiles += 1;
            }
            // Current call still runs in interpreter while background thread compiles
            s.cum_gas += f.self_gas;
            s.cum_interp_ns += f.interp_self_ns;
            res.interp_frames += 1;
            sim_clock_ns += f.interp_self_ns;
            continue;
        }

        if (trigger) {
            // Frequency-gated eviction if bounded cache is full (mirrors JitCache.selectVictim)
            var admitted = true;
            if (resident >= spec.capacity) {
                var victim_idx: ?usize = null;
                var victim_hits: u32 = std.math.maxInt(u32);
                var victim_lu: u64 = std.math.maxInt(u64);
                for (st, 0..) |*cand, idx| {
                    if (!cand.compiled) continue;
                    if (spec.threshold == 1) {
                        if (cand.last_used < victim_lu) {
                            victim_lu = cand.last_used;
                            victim_idx = idx;
                        }
                    } else if (cand.hits < victim_hits or (cand.hits == victim_hits and cand.last_used < victim_lu)) {
                        victim_hits = cand.hits;
                        victim_lu = cand.last_used;
                        victim_idx = idx;
                    }
                }
                if (victim_idx) |vi| {
                    if (spec.threshold == 1 or s.hits > st[vi].hits) {
                        st[vi].compiled = false;
                        st[vi].hits >>= 1;
                        resident -= 1;
                        res.evictions += 1;
                    } else {
                        admitted = false;
                    }
                } else {
                    admitted = false;
                }
            }

            if (admitted) {
                s.compiled = true;
                s.ever_compiled = true;
                s.compile_count += 1;
                s.last_used = step;
                resident += 1;
                res.total_compiles += 1;
                const cns = ct.profile.compile_ns_median;
                s.compile_ns_spent += cns;
                if (in_sh) s.sh_compile_ns += cns;
                sim_clock_ns += cns;

                s.post_calls += 1;
                s.post_interp_ns += f.interp_self_ns;
                s.post_jit_ns += f.jit_self_ns;
                if (in_sh) {
                    s.sh_post_interp_ns += f.interp_self_ns;
                    s.sh_post_jit_ns += f.jit_self_ns;
                }
                res.native_frames += 1;
                sim_clock_ns += f.jit_self_ns;
                continue;
            }
        }

        // Stayed in interpreter on this call
        s.cum_gas += f.self_gas;
        s.cum_interp_ns += f.interp_self_ns;
        res.interp_frames += 1;
        sim_clock_ns += f.interp_self_ns;
    }

    // Aggregate exact confusion matrix & regret across all contracts
    for (contracts, 0..) |ct, cid| {
        const s = &st[cid];
        if (!ct.profile.eligible) {
            res.ineligible_cnt += 1;
            continue;
        }
        const oracle_gain: i64 = @as(i64, @intCast(ct.interp_ns_total)) -
            @as(i64, @intCast(ct.jit_ns_total)) -
            @as(i64, @intCast(ct.profile.compile_ns_median));
        const is_oracle_pos = oracle_gain > 0;
        if (is_oracle_pos) res.oracle_ceiling_ns += @intCast(oracle_gain);

        const realized_gain: i64 = @as(i64, @intCast(s.post_interp_ns)) -
            @as(i64, @intCast(s.post_jit_ns)) -
            @as(i64, @intCast(s.compile_ns_spent));
        const sh_gain: i64 = @as(i64, @intCast(s.sh_post_interp_ns)) -
            @as(i64, @intCast(s.sh_post_jit_ns)) -
            @as(i64, @intCast(s.sh_compile_ns));

        res.net_gain_ns += realized_gain;
        res.second_half_net_gain_ns += sh_gain;
        res.second_half_compile_ns += s.sh_compile_ns;
        res.compile_ns_total += s.compile_ns_spent;

        if (s.ever_compiled) {
            res.compiled_contracts += 1;
            if (realized_gain > 0) {
                res.tp += 1;
                res.compile_ns_tp += s.compile_ns_spent;
                if (is_oracle_pos) {
                    res.tp_oracle_gain_ns += @intCast(oracle_gain);
                    if (oracle_gain > realized_gain) {
                        res.late_regret_ns += @intCast(oracle_gain - realized_gain);
                    }
                }
            } else {
                res.fp += 1;
                res.compile_ns_fp += s.compile_ns_spent;
                res.fp_regret_ns += @intCast(-realized_gain);
                if (s.post_calls <= 1) res.fp_zero_post += 1;
                if (s.post_jit_ns >= s.post_interp_ns) {
                    res.fp_antijit += 1;
                } else {
                    res.fp_unamort += 1;
                }
                if (is_oracle_pos) {
                    // Compiled so late it became an FP even though Oracle could have profited!
                    res.late_regret_ns += @intCast(oracle_gain);
                }
            }
        } else {
            if (is_oracle_pos) {
                res.fn_cnt += 1;
                res.fn_regret_ns += @intCast(oracle_gain);
            } else {
                res.tn += 1;
            }
        }
    }
    return res;
}

fn runLivePassC(
    io: std.Io,
    allocator: std.mem.Allocator,
    bundle: *const replay.Bundle,
    pre: *const replay.TruePrestate,
    contracts: []const ContractTruth,
    aligned_frames: []const AlignedFrame,
    label: []const u8,
    jit_cfg: replay.JitRuntimeConfig,
) !LivePassCRow {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    try replay.populateFromTruePrestate(&db, bundle, pre);

    const vm = try initVm(AuditJitEvm, allocator, &db, bundle);
    defer {
        vm.deinit();
        allocator.destroy(vm);
    }
    try replay.configureJitEx(AuditJitEvm, vm, jit_cfg);

    var rec = AuditRecorder.init(allocator);
    defer rec.deinit();
    // Pre-intern contracts in the EXACT same ID order as Pass A so cid matches 1-for-1
    for (contracts) |c| {
        try rec.contracts.append(allocator, .{
            .hash = c.hash,
            .code_len = c.profile.code_len,
            .first_block = c.first_block,
            .first_addr = c.first_addr,
        });
        try rec.contract_map.put(allocator, c.hash, c.cid);
    }
    vm.jit_audit = &rec;

    const st = try replay.replayAllBlocks(replay.JitWorkerEvm, io, allocator, &db, vm, bundle, &.{}, jit_cfg, null, 5);
    if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
    try rec.checkError();

    const n_c = contracts.len;
    const c_compiled = try allocator.alloc(bool, n_c);
    defer allocator.free(c_compiled);
    @memset(c_compiled, false);
    const c_comp_ns = try allocator.alloc(u64, n_c);
    defer allocator.free(c_comp_ns);
    @memset(c_comp_ns, 0);
    const c_jit_ns = try allocator.alloc(u64, n_c);
    defer allocator.free(c_jit_ns);
    @memset(c_jit_ns, 0);
    const c_interp_cf_ns = try allocator.alloc(u64, n_c);
    defer allocator.free(c_interp_cf_ns);
    @memset(c_interp_cf_ns, 0);

    var self_exec_ns: u64 = 0;
    var native_frames: u64 = 0;
    var interp_frames: u64 = 0;

    for (rec.events.items, 0..) |ev, idx| {
        self_exec_ns += ev.self_exec_ns;
        const cid = ev.contract_id;
        if (ev.flags.did_compile) {
            c_compiled[cid] = true;
            c_comp_ns[cid] += ev.compile_ns;
        }
        if (ev.flags.ran_jit) {
            native_frames += 1;
            c_jit_ns[cid] += ev.self_exec_ns;
            if (idx < aligned_frames.len and aligned_frames[idx].contract_id == cid) {
                c_interp_cf_ns[cid] += aligned_frames[idx].interp_self_ns;
            }
        } else {
            interp_frames += 1;
        }
    }

    var row = LivePassCRow{
        .label = label,
        .threshold = jit_cfg.policy.call_threshold,
        .capacity = jit_cfg.policy.cache_capacity,
        .cost_weighted = jit_cfg.policy.bytes_per_hit > 0,
        .wall_ms = @as(f64, @floatFromInt(st.elapsed_ns)) / 1e6,
        .compiles = if (vm.jit_bridge.cache) |*c| c.compiles else 0,
        .evictions = if (vm.jit_bridge.cache) |*c| c.evictions else 0,
        .rejects = if (vm.jit_bridge.cache) |*c| c.admission_rejects else 0,
        .compile_ms = @as(f64, @floatFromInt(rec.total_compile_ns)) / 1e6,
        .native_frames = native_frames,
        .interp_frames = interp_frames,
        .self_exec_ms = @as(f64, @floatFromInt(self_exec_ns)) / 1e6,
        .realized_gain_ms = 0,
        .tp = 0,
        .fp = 0,
        .fp_unamort = 0,
        .fp_antijit = 0,
        .fn_cnt = 0,
        .tn = 0,
    };

    var total_gain_ns: i64 = 0;
    for (contracts, 0..) |ct, cid| {
        if (!ct.profile.eligible) continue;
        if (c_compiled[cid]) {
            const gain: i64 = @as(i64, @intCast(c_interp_cf_ns[cid])) -
                @as(i64, @intCast(c_jit_ns[cid])) -
                @as(i64, @intCast(c_comp_ns[cid]));
            total_gain_ns += gain;
            if (gain > 0) {
                row.tp += 1;
            } else {
                row.fp += 1;
                if (c_jit_ns[cid] >= c_interp_cf_ns[cid]) row.fp_antijit += 1 else row.fp_unamort += 1;
            }
        } else {
            if (ct.truth_class == .should_jit) row.fn_cnt += 1 else row.tn += 1;
        }
    }
    row.realized_gain_ms = @as(f64, @floatFromInt(total_gain_ns)) / 1e6;
    return row;
}

fn hexByteStr(bytes: []const u8, out: []u8) []const u8 {
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out[0 .. bytes.len * 2];
}

const WorkerCtx = struct {
    io: std.Io,
    opts: AuditOpts,
    bundle: *const replay.Bundle,
    err: ?anyerror = null,
};

fn workerEntry(ctx: *WorkerCtx) void {
    runAudit(ctx.io, ctx.opts, ctx.bundle) catch |err| {
        ctx.err = err;
    };
}

fn runAudit(io: std.Io, opts: AuditOpts, bundle: *const replay.Bundle) !void {
    const allocator = std.heap.smp_allocator;

    var out_buf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;

    // 1. Discover true pre-state on a completely separate VM
    var dummy_db = evm.Database.init(allocator);
    defer dummy_db.deinit();
    const true_pre = blk: {
        const disc_vm = try initVm(replay.EvmType, allocator, &dummy_db, bundle);
        defer {
            disc_vm.deinit();
            allocator.destroy(disc_vm);
        }
        break :blk try replay.discoverTruePrestate(allocator, bundle, disc_vm);
    };
    defer allocator.free(true_pre.code_hashes);
    defer allocator.free(true_pre.accounts);
    defer allocator.free(true_pre.slots);

    try out.print(
        \\=== Guillotine JIT Heuristic False-Hit / False-Negative / Oracle Audit ===
        \\Host:    {s}-{s}
        \\Bundle:  {s}
        \\Blocks:  {d}..{d} ({d} blocks, {d} txs, {d:.3} GGas)
        \\Reps:    {d} (median per-frame self timing)
        \\
    , .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        opts.bundle_path,
        bundle.start_block,
        bundle.end_block,
        bundle.blocks.len,
        bundle.total_txs,
        @as(f64, @floatFromInt(bundle.total_gas_used)) / 1e9,
        opts.reps,
    });
    try out.flush();

    // 2. Uninstrumented wall-clock reference runs (ground truth end-to-end times)
    var uninst_rows: std.ArrayList(UninstRow) = .empty;
    defer uninst_rows.deinit(allocator);
    if (!opts.skip_uninstrumented) {
        const cfgs = [_]struct { label: []const u8, jit: bool, cfg: replay.JitRuntimeConfig }{
            .{ .label = "Interpreter (Tier 0+1, JIT OFF)", .jit = false, .cfg = .{} },
            .{ .label = "JIT old default (thr=2, cap=24576)", .jit = true, .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 2, .cache_capacity = 24576, .min_code_bytes = 0 } } },
            .{ .label = "JIT old default-cap (thr=2, cap=64)", .jit = true, .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 2, .cache_capacity = 64, .min_code_bytes = 0 } } },
            .{ .label = "JIT thr=64 (cap=24576)", .jit = true, .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 64, .cache_capacity = 24576, .min_code_bytes = 0 } } },
            .{ .label = "JIT thr=256 (cap=24576)", .jit = true, .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 256, .cache_capacity = 24576, .min_code_bytes = 0 } } },
            .{ .label = "JIT cost-weighted (thr=2,bph=128,min=64)", .jit = true, .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 2, .cache_capacity = 24576, .bytes_per_hit = 128, .min_code_bytes = 64 } } },
            .{ .label = "JIT self_gas (500k+512/B, min=256, cap=256)", .jit = true, .cfg = .{ .policy = .{ .admission = .self_gas, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .gas_min = 500_000, .gas_per_byte = 512, .compile_floor_bytes = 512 } } },
            .{ .label = "JIT ski_rental (3.0x, min=256, cap=256) [DEFAULT]", .jit = true, .cfg = .{ .policy = .{ .admission = .ski_rental_ticks, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .ski_mult_x10 = 30, .compile_floor_bytes = 512 } } },
            .{ .label = "JIT ski_rental (4.0x, min=256, cap=256)", .jit = true, .cfg = .{ .policy = .{ .admission = .ski_rental_ticks, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .ski_mult_x10 = 40, .compile_floor_bytes = 512 } } },
            .{ .label = "JIT ski_rental (5.0x, min=256, cap=256)", .jit = true, .cfg = .{ .policy = .{ .admission = .ski_rental_ticks, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .ski_mult_x10 = 50, .compile_floor_bytes = 512 } } },
        };
        try out.writeAll("\n--- 1. Uninstrumented Wall-Clock Baselines (Cold Pass + 2nd-Half Realistic Warm) ---\n");
        try out.writeAll("| Configuration | Cold (ms) | vs Interp | 2nd-Half (ms) | vs Interp | Compiles | Evict | Native Frames |\n");
        try out.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
        var base_cold: f64 = 0;
        var base_warm: f64 = 0;
        for (cfgs, 0..) |c_item, idx| {
            const row = try runUninstrumentedConfig(io, allocator, bundle, &true_pre, c_item.label, c_item.jit, c_item.cfg);
            try uninst_rows.append(allocator, row);
            if (idx == 0) {
                base_cold = row.cold_ms;
                base_warm = row.realistic_warm_ms;
            }
            const rc = if (row.cold_ms > 0) base_cold / row.cold_ms else 0;
            const rw = if (row.realistic_warm_ms > 0) base_warm / row.realistic_warm_ms else 0;
            try out.print("| {s} | {d:.2} | {d:.3}x | {d:.2} | {d:.3}x | {d} | {d} | {d} |\n", .{
                row.label, row.cold_ms, rc, row.realistic_warm_ms, rw, row.compiles, row.evictions, row.native_frames,
            });
            try out.flush();
        }
    }

    // 3. Pass A: Instrumented Pure Interpreter (reps fresh cold passes)
    try out.writeAll("\nRunning Pass A (Pure Interpreter ground truth)...\n");
    try out.flush();

    var master_rec = AuditRecorder.init(allocator);
    defer master_rec.deinit();

    var pass_a_wall_ns: u64 = 0;
    var pass_a_precompile_ns: u64 = 0;
    var pass_a_unhashed_ns: u64 = 0;
    var pass_a_precompile_calls: u64 = 0;
    var pass_a_unhashed_frames: u64 = 0;

    // Keep post-replay DB from Pass A rep 0 so we have ALL deployed bytecodes (including mid-window CREATEs).
    var code_db = evm.Database.init(allocator);
    defer code_db.deinit();

    var pass_a_ns_reps = try allocator.alloc([]u32, opts.reps);
    defer {
        for (pass_a_ns_reps) |s| if (s.len > 0) allocator.free(s);
        allocator.free(pass_a_ns_reps);
    }
    @memset(pass_a_ns_reps, &.{});

    var base_events: []FrameEvent = &.{};
    defer if (base_events.len > 0) allocator.free(base_events);

    for (0..opts.reps) |r| {
        master_rec.resetRun();
        var tmp_db = evm.Database.init(allocator);
        defer tmp_db.deinit();
        const active_db = if (r == 0) &code_db else &tmp_db;
        try replay.populateFromTruePrestate(active_db, bundle, &true_pre);

        const vm = try initVm(AuditInterpEvm, allocator, active_db, bundle);
        defer {
            vm.deinit();
            allocator.destroy(vm);
        }
        vm.jit_audit = &master_rec;

        const st = try replay.replayAllBlocks(replay.WorkerEvm, io, allocator, active_db, vm, bundle, &.{}, .{}, null, 5);
        if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
        try master_rec.checkError();

        if (r == 0) {
            base_events = try allocator.dupe(FrameEvent, master_rec.events.items);
            pass_a_wall_ns = st.elapsed_ns;
            pass_a_precompile_ns = master_rec.precompile_ns;
            pass_a_unhashed_ns = master_rec.unhashed_self_ns;
            pass_a_precompile_calls = master_rec.precompile_calls;
            pass_a_unhashed_frames = master_rec.unhashed_frames;
        } else {
            if (master_rec.events.items.len != base_events.len) return error.FrameCountMismatchPassA;
        }
        const times = try allocator.alloc(u32, base_events.len);
        for (master_rec.events.items, 0..) |ev, i| times[i] = ev.self_exec_ns;
        pass_a_ns_reps[r] = times;
    }

    const n_contracts = master_rec.contracts.items.len;
    const n_frames = base_events.len;
    try out.print("Pass A complete: {d} executed contracts, {d} deployed frames, {d} unhashed frames, {d} precompiles (clock overhead ~{d} ns)\n", .{
        n_contracts, n_frames, pass_a_unhashed_frames, pass_a_precompile_calls, master_rec.clock_overhead_ns,
    });
    try out.flush();

    // 4. Static bytecode profile & compile timing for every executed contract
    try out.writeAll("Profiling static bytecode features and native compile times for all executed contracts...\n");
    try out.flush();

    const contracts = try allocator.alloc(ContractTruth, n_contracts);
    defer allocator.free(contracts);

    var prof_scratch = std.heap.ArenaAllocator.init(allocator);
    defer prof_scratch.deinit();
    var prof_pool = evm.jit.jit_mem.ExecPool.init(allocator);
    defer prof_pool.deinit();

    for (master_rec.contracts.items, 0..) |ck, cid| {
        const code = code_db.code_storage.get(ck.hash) orelse &.{};
        const prof = try audit.profileContractWithPool(allocator, code, AuditJitEvm.JitBridge.options, 3, &prof_scratch, &prof_pool);
        contracts[cid] = .{
            .cid = @intCast(cid),
            .hash = ck.hash,
            .first_addr = ck.first_addr,
            .first_block = ck.first_block,
            .profile = prof,
        };
    }

    // 5. Pass B: Instrumented All-JIT (pre-compiled cache, reps passes)
    try out.writeAll("Running Pass B (All-JIT pre-compiled ground truth)...\n");
    try out.flush();

    var pass_b_ns_reps = try allocator.alloc([]u32, opts.reps);
    defer {
        for (pass_b_ns_reps) |s| if (s.len > 0) allocator.free(s);
        allocator.free(pass_b_ns_reps);
    }
    @memset(pass_b_ns_reps, &.{});

    const jit_vm = try initVm(AuditJitEvm, allocator, &dummy_db, bundle);
    defer {
        jit_vm.deinit();
        allocator.destroy(jit_vm);
    }
    const big_cap = @max(24576, n_contracts + 64);
    try replay.configureJit(AuditJitEvm, jit_vm, 1, big_cap, false);

    // Pre-compile all eligible contracts before Pass B timing
    const jit_cache = &jit_vm.jit_bridge.cache.?;
    var precompiled_ok: usize = 0;
    for (contracts) |c| {
        if (!c.profile.eligible) continue;
        const code = code_db.code_storage.get(c.hash) orelse continue;
        if (try jit_cache.lookup(&c.hash, code)) |_| {
            precompiled_ok += 1;
        }
    }
    try out.print("Pre-compiled {d}/{d} contracts for Pass B.\n", .{ precompiled_ok, n_contracts });
    try out.flush();

    var pass_b_wall_ns: u64 = 0;
    for (0..opts.reps) |r| {
        master_rec.resetRun();
        var db = evm.Database.init(allocator);
        defer db.deinit();
        try replay.populateFromTruePrestate(&db, bundle, &true_pre);
        jit_vm.database = &db;
        jit_vm.jit_audit = &master_rec;

        const st = try replay.replayAllBlocks(replay.JitWorkerEvm, io, allocator, &db, jit_vm, bundle, &.{}, .{ .policy = .{ .admission = .call_count, .call_threshold = 1, .cache_capacity = big_cap, .min_code_bytes = 0 } }, null, 5);
        if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
        try master_rec.checkError();
        if (master_rec.events.items.len != n_frames) return error.FrameCountMismatchPassB;
        if (r == 0) pass_b_wall_ns = st.elapsed_ns;

        const times = try allocator.alloc(u32, n_frames);
        for (master_rec.events.items, 0..) |ev, i| {
            if (ev.contract_id != base_events[i].contract_id or ev.self_gas != base_events[i].self_gas) {
                return error.FrameAlignmentMismatch;
            }
            times[i] = ev.self_exec_ns;
        }
        pass_b_ns_reps[r] = times;
        jit_vm.database = &dummy_db;
    }

    // 6. Construct exact aligned per-frame trace using per-frame medians
    const aligned = try allocator.alloc(AlignedFrame, n_frames);
    defer allocator.free(aligned);
    const scratch_med = try allocator.alloc(u32, opts.reps);
    defer allocator.free(scratch_med);

    const split_block: u16 = @intCast(bundle.blocks.len / 2);
    var total_interp_self_ns: u64 = 0;
    var total_jit_self_ns: u64 = 0;
    var total_self_gas: u64 = 0;

    for (base_events, 0..) |ev, i| {
        for (0..opts.reps) |r| scratch_med[r] = pass_a_ns_reps[r][i];
        const i_med = medianU32(scratch_med);
        for (0..opts.reps) |r| scratch_med[r] = pass_b_ns_reps[r][i];
        const j_med = medianU32(scratch_med);

        aligned[i] = .{
            .contract_id = ev.contract_id,
            .block_idx = ev.block_idx,
            .depth = ev.depth,
            .self_gas = ev.self_gas,
            .gas_forwarded = ev.gas_forwarded,
            .interp_self_ns = i_med,
            .jit_self_ns = j_med,
        };
        total_interp_self_ns += i_med;
        total_jit_self_ns += j_med;
        total_self_gas += ev.self_gas;

        const ct = &contracts[ev.contract_id];
        ct.calls += 1;
        ct.self_gas_total += ev.self_gas;
        ct.interp_ns_total += i_med;
        ct.jit_ns_total += j_med;
        if (ev.block_idx >= split_block) {
            ct.calls_second_half += 1;
            ct.self_gas_second_half += ev.self_gas;
            ct.interp_ns_second_half += i_med;
            ct.jit_ns_second_half += j_med;
        }
        if (ct.profile.eligible and ct.breakeven_call == 0) {
            const cum_saved: i64 = @as(i64, @intCast(ct.interp_ns_total)) - @as(i64, @intCast(ct.jit_ns_total));
            if (cum_saved >= @as(i64, @intCast(ct.profile.compile_ns_median))) {
                ct.breakeven_call = ct.calls;
                ct.breakeven_gas = ct.self_gas_total;
            }
        }
    }

    // Classify every contract into ground-truth taxonomy
    var n_inelig: u32 = 0;
    var n_should: u32 = 0;
    var n_unamort: u32 = 0;
    var n_antijit: u32 = 0;
    var should_interp_ns: u64 = 0;
    var should_jit_ns: u64 = 0;
    var should_comp_ns: u64 = 0;
    var should_calls: u64 = 0;
    var should_gas: u64 = 0;
    var unamort_interp_ns: u64 = 0;
    var unamort_jit_ns: u64 = 0;
    var unamort_comp_ns: u64 = 0;
    var unamort_calls: u64 = 0;
    var antijit_interp_ns: u64 = 0;
    var antijit_jit_ns: u64 = 0;
    var antijit_comp_ns: u64 = 0;
    var antijit_calls: u64 = 0;

    for (contracts) |*ct| {
        if (!ct.profile.eligible) {
            ct.truth_class = .ineligible;
            n_inelig += 1;
        } else if (ct.jit_ns_total >= ct.interp_ns_total) {
            ct.truth_class = .anti_jit;
            n_antijit += 1;
            antijit_interp_ns += ct.interp_ns_total;
            antijit_jit_ns += ct.jit_ns_total;
            antijit_comp_ns += ct.profile.compile_ns_median;
            antijit_calls += ct.calls;
        } else {
            const exec_save = ct.interp_ns_total - ct.jit_ns_total;
            if (exec_save > ct.profile.compile_ns_median) {
                ct.truth_class = .should_jit;
                n_should += 1;
                should_interp_ns += ct.interp_ns_total;
                should_jit_ns += ct.jit_ns_total;
                should_comp_ns += ct.profile.compile_ns_median;
                should_calls += ct.calls;
                should_gas += ct.self_gas_total;
            } else {
                ct.truth_class = .unamortized;
                n_unamort += 1;
                unamort_interp_ns += ct.interp_ns_total;
                unamort_jit_ns += ct.jit_ns_total;
                unamort_comp_ns += ct.profile.compile_ns_median;
                unamort_calls += ct.calls;
            }
        }
    }

    const comp_model = fitCompileModel(contracts);
    const est_clock_total_ms = @as(f64, @floatFromInt(n_frames * master_rec.clock_overhead_ns)) / 1e6;

    try out.print(
        \\
        \\--- 2. Execution Time Waterfall & Compile Cost Model ---
        \\Pass A (Interp) wall:      {d:.2} ms  (deployed self exec: {d:.2} ms, precompiles: {d:.2} ms, unhashed: {d:.2} ms, est clock ovh: {d:.2} ms)
        \\Pass B (All-JIT) wall:     {d:.2} ms  (deployed self exec: {d:.2} ms, total compile cost for all eligible: {d:.2} ms)
        \\Compile model (linear):    compile_ns ≈ {d:.0} + {d:.2} * code_len   (R^2 = {d:.3})
        \\
    , .{
        @as(f64, @floatFromInt(pass_a_wall_ns)) / 1e6,
        @as(f64, @floatFromInt(total_interp_self_ns)) / 1e6,
        @as(f64, @floatFromInt(pass_a_precompile_ns)) / 1e6,
        @as(f64, @floatFromInt(pass_a_unhashed_ns)) / 1e6,
        est_clock_total_ms,
        @as(f64, @floatFromInt(pass_b_wall_ns)) / 1e6,
        @as(f64, @floatFromInt(total_jit_self_ns)) / 1e6,
        @as(f64, @floatFromInt(should_comp_ns + unamort_comp_ns + antijit_comp_ns)) / 1e6,
        comp_model.intercept_ns,
        comp_model.slope_ns_per_byte,
        comp_model.r2,
    });

    try out.writeAll("\n--- 3. Ground-Truth Contract Taxonomy (Clairvoyant Oracle) ---\n");
    try out.writeAll("| Class | Contracts | % | Calls | Interp (ms) | JIT (ms) | Compile (ms) | Net Oracle Gain (ms) |\n");
    try out.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    const nf: f64 = @floatFromInt(n_contracts);
    try out.print("| SHOULD_JIT (Oracle Positive) | {d} | {d:.1}% | {d} | {d:.2} | {d:.2} | {d:.2} | +{d:.2} |\n", .{
        n_should,
        100.0 * @as(f64, @floatFromInt(n_should)) / nf,
        should_calls,
        @as(f64, @floatFromInt(should_interp_ns)) / 1e6,
        @as(f64, @floatFromInt(should_jit_ns)) / 1e6,
        @as(f64, @floatFromInt(should_comp_ns)) / 1e6,
        @as(f64, @floatFromInt(should_interp_ns - should_jit_ns - should_comp_ns)) / 1e6,
    });
    try out.print("| UNAMORTIZED (JIT faster, doesn't pay back compile) | {d} | {d:.1}% | {d} | {d:.2} | {d:.2} | {d:.2} | -{d:.2} |\n", .{
        n_unamort,
        100.0 * @as(f64, @floatFromInt(n_unamort)) / nf,
        unamort_calls,
        @as(f64, @floatFromInt(unamort_interp_ns)) / 1e6,
        @as(f64, @floatFromInt(unamort_jit_ns)) / 1e6,
        @as(f64, @floatFromInt(unamort_comp_ns)) / 1e6,
        @as(f64, @floatFromInt(unamort_comp_ns - (unamort_interp_ns - unamort_jit_ns))) / 1e6,
    });
    try out.print("| ANTI_JIT (JIT slower than Tier 0/1 per call!) | {d} | {d:.1}% | {d} | {d:.2} | {d:.2} | {d:.2} | -{d:.2} |\n", .{
        n_antijit,
        100.0 * @as(f64, @floatFromInt(n_antijit)) / nf,
        antijit_calls,
        @as(f64, @floatFromInt(antijit_interp_ns)) / 1e6,
        @as(f64, @floatFromInt(antijit_jit_ns)) / 1e6,
        @as(f64, @floatFromInt(antijit_comp_ns)) / 1e6,
        @as(f64, @floatFromInt((antijit_jit_ns - antijit_interp_ns) + antijit_comp_ns)) / 1e6,
    });
    try out.print("| INELIGIBLE (compiler returned null) | {d} | {d:.1}% | - | - | - | 0.00 | 0.00 |\n", .{
        n_inelig,
        100.0 * @as(f64, @floatFromInt(n_inelig)) / nf,
    });
    try out.flush();

    // 7. Heuristic Sweep (exact counterfactual evaluation over aligned trace)
    const policies = [_]PolicySpec{
        .{ .name = "Oracle (Sync Optimal)", .kind = .oracle_sync },
        .{ .name = "Oracle (Async 0-compile ceiling)", .kind = .oracle_async },
        .{ .name = "CallCount thr=1 (cap=24576)", .kind = .call_count, .threshold = 1 },
        .{ .name = "CallCount thr=2 [CURRENT DEFAULT]", .kind = .call_count, .threshold = 2 },
        .{ .name = "CallCount thr=2 (cap=64 DEFAULT CAP)", .kind = .call_count, .threshold = 2, .capacity = 64 },
        .{ .name = "CallCount thr=4", .kind = .call_count, .threshold = 4 },
        .{ .name = "CallCount thr=8", .kind = .call_count, .threshold = 8 },
        .{ .name = "CallCount thr=16", .kind = .call_count, .threshold = 16 },
        .{ .name = "CallCount thr=32", .kind = .call_count, .threshold = 32 },
        .{ .name = "CallCount thr=64", .kind = .call_count, .threshold = 64 },
        .{ .name = "CallCount thr=64 (cap=64)", .kind = .call_count, .threshold = 64, .capacity = 64 },
        .{ .name = "CallCount thr=128", .kind = .call_count, .threshold = 128 },
        .{ .name = "CallCount thr=256", .kind = .call_count, .threshold = 256 },
        .{ .name = "CallCount thr=512", .kind = .call_count, .threshold = 512 },
        .{ .name = "CallCount thr=1024", .kind = .call_count, .threshold = 1024 },
        .{ .name = "CostWeighted (thr=2,bph=128,min=64)", .kind = .cost_weighted, .threshold = 2, .bytes_per_hit = 128, .min_code_bytes = 64 },
        .{ .name = "CostWeighted (thr=8,bph=64,min=128)", .kind = .cost_weighted, .threshold = 8, .bytes_per_hit = 64, .min_code_bytes = 128 },
        .{ .name = "GasBudget (min=20k, 32 gas/B)", .kind = .gas_budget, .min_gas = 20_000, .gas_per_byte = 32 },
        .{ .name = "GasBudget (min=50k, 64 gas/B)", .kind = .gas_budget, .min_gas = 50_000, .gas_per_byte = 64 },
        .{ .name = "GasBudget (min=100k, 128 gas/B)", .kind = .gas_budget, .min_gas = 100_000, .gas_per_byte = 128 },
        .{ .name = "GasBudget (min=200k, 256 gas/B)", .kind = .gas_budget, .min_gas = 200_000, .gas_per_byte = 256 },
        .{ .name = "GasBudget (min=500k, 512 gas/B)", .kind = .gas_budget, .min_gas = 500_000, .gas_per_byte = 512 },
        .{ .name = "GasBudget (min=1M, 1024 gas/B)", .kind = .gas_budget, .min_gas = 1_000_000, .gas_per_byte = 1024 },
        .{ .name = "GasBudget (min=2M, 2048 gas/B)", .kind = .gas_budget, .min_gas = 2_000_000, .gas_per_byte = 2048 },
        .{ .name = "DenseGas (min=500k,512/B,avg>=10k)", .kind = .gas_budget, .min_gas = 500_000, .gas_per_byte = 512, .min_avg_gas = 10_000, .min_calls = 4, .min_code_bytes = 128 },
        .{ .name = "DenseGas (min=1M,1024/B,avg>=10k)", .kind = .gas_budget, .min_gas = 1_000_000, .gas_per_byte = 1024, .min_avg_gas = 10_000, .min_calls = 4, .min_code_bytes = 128 },
        .{ .name = "DenseGas (min=1M,1024/B,avg>=15k)", .kind = .gas_budget, .min_gas = 1_000_000, .gas_per_byte = 1024, .min_avg_gas = 15_000, .min_calls = 4, .min_code_bytes = 128 },
        .{ .name = "DenseGas (min=500k,1024/B,avg>=8k)", .kind = .gas_budget, .min_gas = 500_000, .gas_per_byte = 1024, .min_avg_gas = 8_000, .min_calls = 4, .min_code_bytes = 128 },
        .{ .name = "Static+Gas (noProxy, min=100k, 128 g/B)", .kind = .static_gas_budget, .min_gas = 100_000, .gas_per_byte = 128, .skip_proxies = true, .min_code_bytes = 128 },
        .{ .name = "Static+Gas (noProxy, min=200k, 256 g/B)", .kind = .static_gas_budget, .min_gas = 200_000, .gas_per_byte = 256, .skip_proxies = true, .min_code_bytes = 128 },
        .{ .name = "SkiRental Time (1.0x est_compile)", .kind = .interp_time_budget, .time_mult_x10 = 10, .skip_proxies = true, .min_code_bytes = 64 },
        .{ .name = "SkiRental Time (2.0x est_compile)", .kind = .interp_time_budget, .time_mult_x10 = 20, .skip_proxies = true, .min_code_bytes = 64 },
        .{ .name = "SkiRental Time (4.0x est_compile)", .kind = .interp_time_budget, .time_mult_x10 = 40, .skip_proxies = true, .min_code_bytes = 64 },
        .{ .name = "SkiRental Time (8.0x est_compile)", .kind = .interp_time_budget, .time_mult_x10 = 80, .skip_proxies = true, .min_code_bytes = 64 },
        .{ .name = "Async Background (thr=2)", .kind = .async_call_count, .threshold = 2 },
        .{ .name = "Async Background (thr=16)", .kind = .async_call_count, .threshold = 16 },
        .{ .name = "Async Background (Gas 100k+128/B)", .kind = .async_gas_budget, .min_gas = 100_000, .gas_per_byte = 128 },
    };

    var sim_results = try allocator.alloc(SimResult, policies.len);
    defer allocator.free(sim_results);

    try out.writeAll("\n--- 4. Exact Counterfactual Heuristic Sweep (Confusion Matrix, Waste & Oracle Regret) ---\n");
    try out.writeAll("| Policy | Comp | TP | FP (Unam/Anti) | FN | FalseHit% | Prec% | Recall% | TW-Rec% | Comp(ms) | Waste% | FP-Reg(ms) | FN-Reg(ms) | Late(ms) | ColdNet(ms) | 2ndH-Net(ms) |\n");
    try out.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");

    for (policies, 0..) |spec, idx| {
        const s = try simulatePolicy(allocator, aligned, contracts, split_block, comp_model, spec);
        sim_results[idx] = s;
        const comp_f: f64 = @floatFromInt(s.compiled_contracts);
        const fp_rate = if (s.compiled_contracts > 0) 100.0 * @as(f64, @floatFromInt(s.fp)) / comp_f else 0;
        const prec = if (s.compiled_contracts > 0) 100.0 * @as(f64, @floatFromInt(s.tp)) / comp_f else 0;
        const pos_tot = s.tp + s.fn_cnt;
        const rec_pct = if (pos_tot > 0) 100.0 * @as(f64, @floatFromInt(s.tp)) / @as(f64, @floatFromInt(pos_tot)) else 0;
        const tw_rec = if (s.oracle_ceiling_ns > 0) 100.0 * @as(f64, @floatFromInt(s.tp_oracle_gain_ns)) / @as(f64, @floatFromInt(s.oracle_ceiling_ns)) else 0;
        const waste = if (s.compile_ns_total > 0) 100.0 * @as(f64, @floatFromInt(s.compile_ns_fp)) / @as(f64, @floatFromInt(s.compile_ns_total)) else 0;
        try out.print("| {s} | {d} | {d} | {d} ({d}/{d}) | {d} | {d:.1}% | {d:.1}% | {d:.1}% | {d:.1}% | {d:.1} | {d:.1}% | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.1} |\n", .{
            s.name,
            s.compiled_contracts,
            s.tp,
            s.fp,
            s.fp_unamort,
            s.fp_antijit,
            s.fn_cnt,
            fp_rate,
            prec,
            rec_pct,
            tw_rec,
            @as(f64, @floatFromInt(s.compile_ns_total)) / 1e6,
            waste,
            @as(f64, @floatFromInt(s.fp_regret_ns)) / 1e6,
            @as(f64, @floatFromInt(s.fn_regret_ns)) / 1e6,
            @as(f64, @floatFromInt(s.late_regret_ns)) / 1e6,
            @as(f64, @floatFromInt(s.net_gain_ns)) / 1e6,
            @as(f64, @floatFromInt(s.second_half_net_gain_ns)) / 1e6,
        });
    }
    try out.flush();

    // 8. Live Pass C Cross-Check (real online execution vs counterfactual model)
    var live_rows: std.ArrayList(LivePassCRow) = .empty;
    defer live_rows.deinit(allocator);
    if (!opts.skip_live_pass_c) {
        const live_cfgs = [_]struct { label: []const u8, cfg: replay.JitRuntimeConfig }{
            .{ .label = "Live thr=2 (cap=24576)", .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 2, .cache_capacity = 24576, .min_code_bytes = 0 } } },
            .{ .label = "Live thr=256 (cap=24576)", .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 256, .cache_capacity = 24576, .min_code_bytes = 0 } } },
            .{ .label = "Live cost-weighted", .cfg = .{ .policy = .{ .admission = .call_count, .call_threshold = 2, .cache_capacity = 24576, .bytes_per_hit = 128, .min_code_bytes = 64 } } },
            .{ .label = "Live self_gas (500k+512/B)", .cfg = .{ .policy = .{ .admission = .self_gas, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .gas_min = 500_000, .gas_per_byte = 512, .compile_floor_bytes = 512 } } },
            .{ .label = "Live ski_rental (3.0x) [DEFAULT]", .cfg = .{ .policy = .{ .admission = .ski_rental_ticks, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .ski_mult_x10 = 30, .compile_floor_bytes = 512 } } },
            .{ .label = "Live ski_rental (4.0x)", .cfg = .{ .policy = .{ .admission = .ski_rental_ticks, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .ski_mult_x10 = 40, .compile_floor_bytes = 512 } } },
            .{ .label = "Live ski_rental (5.0x)", .cfg = .{ .policy = .{ .admission = .ski_rental_ticks, .call_threshold = 2, .cache_capacity = 256, .min_code_bytes = 256, .ski_mult_x10 = 50, .compile_floor_bytes = 512 } } },
        };
        try out.writeAll("\n--- 5. Live Online Pass C Cross-Check (Real JitCache + Real Live Compile Timings) ---\n");
        try out.writeAll("| Live Config | Wall(ms) | Compiles | Comp(ms) | TP | FP (Unam/Anti) | FalseHit% | FN | RealizedGain(ms) |\n");
        try out.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
        for (live_cfgs) |lc| {
            const lr = try runLivePassC(io, allocator, bundle, &true_pre, contracts, aligned, lc.label, lc.cfg);
            try live_rows.append(allocator, lr);
            const tot_c = lr.tp + lr.fp;
            const fhr = if (tot_c > 0) 100.0 * @as(f64, @floatFromInt(lr.fp)) / @as(f64, @floatFromInt(tot_c)) else 0;
            try out.print("| {s} | {d:.2} | {d} | {d:.2} | {d} | {d} ({d}/{d}) | {d:.1}% | {d} | {d:.2} |\n", .{
                lr.label, lr.wall_ms, lr.compiles, lr.compile_ms, lr.tp, lr.fp, lr.fp_unamort, lr.fp_antijit, fhr, lr.fn_cnt, lr.realized_gain_ms,
            });
            try out.flush();
        }
    }

    // 9. Print Top-15 Oracle Winners, Top-15 Anti-JIT Regressions, Top-15 Worst thr=2 False Positives
    const IdxScore = struct { cid: u32, score: i64 };
    const rank_buf = try allocator.alloc(IdxScore, n_contracts);
    defer allocator.free(rank_buf);

    try out.writeAll("\n--- 6. Top-15 Oracle Winners (Highest Net Savings from JIT) ---\n");
    try out.writeAll("| Address | CodeB | Calls | SelfGas | Comp(us) | Interp(us) | JIT(us) | Speedup | NetGain(us) | BE-Call | Loops | ALU% | Host% |\n");
    try out.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (contracts, 0..) |c, i| {
        const gain: i64 = if (c.profile.eligible)
            @as(i64, @intCast(c.interp_ns_total)) - @as(i64, @intCast(c.jit_ns_total)) - @as(i64, @intCast(c.profile.compile_ns_median))
        else
            std.math.minInt(i64);
        rank_buf[i] = .{ .cid = @intCast(i), .score = gain };
    }
    std.mem.sort(IdxScore, rank_buf, {}, struct {
        fn cmp(_: void, a: IdxScore, b: IdxScore) bool {
            return a.score > b.score;
        }
    }.cmp);
    for (rank_buf[0..@min(15, n_contracts)]) |item| {
        if (item.score <= 0) break;
        const c = contracts[item.cid];
        var abuf: [40]u8 = undefined;
        const ahex = hexByteStr(&c.first_addr, &abuf);
        const spd = if (c.jit_ns_total > 0) @as(f64, @floatFromInt(c.interp_ns_total)) / @as(f64, @floatFromInt(c.jit_ns_total)) else 0;
        const ops_f: f64 = @floatFromInt(@max(c.profile.total_live_ops, 1));
        try out.print("| 0x{s} | {d} | {d} | {d} | {d:.1} | {d:.1} | {d:.1} | {d:.2}x | +{d:.1} | {d} | {d} | {d:.0}% | {d:.0}% |\n", .{
            ahex[0..10],
            c.profile.code_len,
            c.calls,
            c.self_gas_total,
            @as(f64, @floatFromInt(c.profile.compile_ns_median)) / 1e3,
            @as(f64, @floatFromInt(c.interp_ns_total)) / 1e3,
            @as(f64, @floatFromInt(c.jit_ns_total)) / 1e3,
            spd,
            @as(f64, @floatFromInt(item.score)) / 1e3,
            c.breakeven_call,
            c.profile.num_loops,
            100.0 * @as(f64, @floatFromInt(c.profile.alu_ops)) / ops_f,
            100.0 * @as(f64, @floatFromInt(c.profile.hostOps())) / ops_f,
        });
    }

    try out.writeAll("\n--- 7. Top-15 Worst Anti-JIT Execution Regressions (JIT Slower Than Tier 0/1 Even Without Compile Time!) ---\n");
    try out.writeAll("| Address | CodeB | Calls | SelfGas | Comp(us) | Interp(us) | JIT(us) | Ratio | ExecLoss(us) | Loops | CallsOp | StorOp |\n");
    try out.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (contracts, 0..) |c, i| {
        const loss: i64 = if (c.profile.eligible)
            @as(i64, @intCast(c.jit_ns_total)) - @as(i64, @intCast(c.interp_ns_total))
        else
            std.math.minInt(i64);
        rank_buf[i] = .{ .cid = @intCast(i), .score = loss };
    }
    std.mem.sort(IdxScore, rank_buf, {}, struct {
        fn cmp(_: void, a: IdxScore, b: IdxScore) bool {
            return a.score > b.score;
        }
    }.cmp);
    for (rank_buf[0..@min(15, n_contracts)]) |item| {
        if (item.score <= 0) break;
        const c = contracts[item.cid];
        var abuf: [40]u8 = undefined;
        const ahex = hexByteStr(&c.first_addr, &abuf);
        const spd = if (c.jit_ns_total > 0) @as(f64, @floatFromInt(c.interp_ns_total)) / @as(f64, @floatFromInt(c.jit_ns_total)) else 0;
        try out.print("| 0x{s} | {d} | {d} | {d} | {d:.1} | {d:.1} | {d:.1} | {d:.2}x | -{d:.1} | {d} | {d} | {d} |\n", .{
            ahex[0..10],
            c.profile.code_len,
            c.calls,
            c.self_gas_total,
            @as(f64, @floatFromInt(c.profile.compile_ns_median)) / 1e3,
            @as(f64, @floatFromInt(c.interp_ns_total)) / 1e3,
            @as(f64, @floatFromInt(c.jit_ns_total)) / 1e3,
            spd,
            @as(f64, @floatFromInt(item.score)) / 1e3,
            c.profile.num_loops,
            c.profile.call_ops,
            c.profile.storage_ops,
        });
    }
    try out.flush();

    // 10. Optional machine-readable JSON output for deeper slicing & interactive HTML report
    if (opts.json_out) |path| {
        try writeJsonReport(
            io,
            allocator,
            path,
            opts,
            bundle,
            uninst_rows.items,
            live_rows.items,
            sim_results,
            contracts,
            comp_model,
            pass_a_wall_ns,
            pass_b_wall_ns,
            total_interp_self_ns,
            total_jit_self_ns,
            pass_a_precompile_ns,
            pass_a_unhashed_ns,
            master_rec.clock_overhead_ns,
            n_frames,
        );
        try out.print("\nWrote JSON audit report to {s}\n", .{path});
        try out.flush();
    }
}

fn writeJsonReport(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    opts: AuditOpts,
    bundle: *const replay.Bundle,
    uninst_rows: []const UninstRow,
    live_rows: []const LivePassCRow,
    sim_results: []const SimResult,
    contracts: []const ContractTruth,
    comp_model: CompileModel,
    pass_a_wall_ns: u64,
    pass_b_wall_ns: u64,
    total_interp_self_ns: u64,
    total_jit_self_ns: u64,
    precompile_ns: u64,
    unhashed_ns: u64,
    clock_overhead_ns: u64,
    n_frames: usize,
) !void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.print(
        "{{\"arch\":\"{s}\",\"os\":\"{s}\",\"bundle\":\"{s}\",\"start_block\":{d},\"end_block\":{d},\"blocks\":{d},\"transactions\":{d},\"total_gas\":{d},\"reps\":{d},\"executed_contracts\":{d},\"deployed_frames\":{d},\"clock_overhead_ns\":{d},\"pass_a_wall_ms\":{d:.3},\"pass_b_wall_ms\":{d:.3},\"interp_self_ms\":{d:.3},\"jit_self_ms\":{d:.3},\"precompile_ms\":{d:.3},\"unhashed_ms\":{d:.3},\"compile_model\":{{\"intercept_ns\":{d:.2},\"slope_ns_per_byte\":{d:.4},\"r2\":{d:.4}}},",
        .{
            @tagName(builtin.cpu.arch),
            @tagName(builtin.os.tag),
            opts.bundle_path,
            bundle.start_block,
            bundle.end_block,
            bundle.blocks.len,
            bundle.total_txs,
            bundle.total_gas_used,
            opts.reps,
            contracts.len,
            n_frames,
            clock_overhead_ns,
            @as(f64, @floatFromInt(pass_a_wall_ns)) / 1e6,
            @as(f64, @floatFromInt(pass_b_wall_ns)) / 1e6,
            @as(f64, @floatFromInt(total_interp_self_ns)) / 1e6,
            @as(f64, @floatFromInt(total_jit_self_ns)) / 1e6,
            @as(f64, @floatFromInt(precompile_ns)) / 1e6,
            @as(f64, @floatFromInt(unhashed_ns)) / 1e6,
            comp_model.intercept_ns,
            comp_model.slope_ns_per_byte,
            comp_model.r2,
        },
    );

    try w.writeAll("\"uninstrumented\":[");
    for (uninst_rows, 0..) |r, i| {
        if (i > 0) try w.writeByte(',');
        try w.print(
            "{{\"label\":\"{s}\",\"jit\":{},\"threshold\":{d},\"capacity\":{d},\"cost_weighted\":{},\"cold_ms\":{d:.3},\"realistic_warm_ms\":{d:.3},\"compiles\":{d},\"evictions\":{d},\"rejects\":{d},\"native_frames\":{d},\"interpreted_frames\":{d}}}",
            .{ r.label, r.jit, r.threshold, r.capacity, r.cost_weighted, r.cold_ms, r.realistic_warm_ms, r.compiles, r.evictions, r.rejects, r.native_frames, r.interpreted_frames },
        );
    }
    try w.writeAll("],\"live_pass_c\":[");
    for (live_rows, 0..) |r, i| {
        if (i > 0) try w.writeByte(',');
        try w.print(
            "{{\"label\":\"{s}\",\"threshold\":{d},\"capacity\":{d},\"cost_weighted\":{},\"wall_ms\":{d:.3},\"compiles\":{d},\"evictions\":{d},\"rejects\":{d},\"compile_ms\":{d:.3},\"native_frames\":{d},\"interp_frames\":{d},\"self_exec_ms\":{d:.3},\"realized_gain_ms\":{d:.3},\"tp\":{d},\"fp\":{d},\"fp_unamort\":{d},\"fp_antijit\":{d},\"fn\":{d},\"tn\":{d}}}",
            .{ r.label, r.threshold, r.capacity, r.cost_weighted, r.wall_ms, r.compiles, r.evictions, r.rejects, r.compile_ms, r.native_frames, r.interp_frames, r.self_exec_ms, r.realized_gain_ms, r.tp, r.fp, r.fp_unamort, r.fp_antijit, r.fn_cnt, r.tn },
        );
    }
    try w.writeAll("],\"policies\":[");
    for (sim_results, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try w.print(
            "{{\"name\":\"{s}\",\"compiled\":{d},\"total_compiles\":{d},\"evictions\":{d},\"tp\":{d},\"fp\":{d},\"fp_unamort\":{d},\"fp_antijit\":{d},\"fp_zero_post\":{d},\"fn\":{d},\"tn\":{d},\"ineligible\":{d},\"compile_ms\":{d:.3},\"compile_fp_ms\":{d:.3},\"compile_tp_ms\":{d:.3},\"native_frames\":{d},\"interp_frames\":{d},\"net_gain_ms\":{d:.3},\"fp_regret_ms\":{d:.3},\"fn_regret_ms\":{d:.3},\"late_regret_ms\":{d:.3},\"oracle_ceiling_ms\":{d:.3},\"tp_oracle_gain_ms\":{d:.3},\"second_half_net_gain_ms\":{d:.3},\"second_half_compile_ms\":{d:.3}}}",
            .{
                s.name,
                s.compiled_contracts,
                s.total_compiles,
                s.evictions,
                s.tp,
                s.fp,
                s.fp_unamort,
                s.fp_antijit,
                s.fp_zero_post,
                s.fn_cnt,
                s.tn,
                s.ineligible_cnt,
                @as(f64, @floatFromInt(s.compile_ns_total)) / 1e6,
                @as(f64, @floatFromInt(s.compile_ns_fp)) / 1e6,
                @as(f64, @floatFromInt(s.compile_ns_tp)) / 1e6,
                s.native_frames,
                s.interp_frames,
                @as(f64, @floatFromInt(s.net_gain_ns)) / 1e6,
                @as(f64, @floatFromInt(s.fp_regret_ns)) / 1e6,
                @as(f64, @floatFromInt(s.fn_regret_ns)) / 1e6,
                @as(f64, @floatFromInt(s.late_regret_ns)) / 1e6,
                @as(f64, @floatFromInt(s.oracle_ceiling_ns)) / 1e6,
                @as(f64, @floatFromInt(s.tp_oracle_gain_ns)) / 1e6,
                @as(f64, @floatFromInt(s.second_half_net_gain_ns)) / 1e6,
                @as(f64, @floatFromInt(s.second_half_compile_ns)) / 1e6,
            },
        );
    }
    try w.writeAll("],\"contracts\":[");
    for (contracts, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        var hbuf: [64]u8 = undefined;
        var abuf: [40]u8 = undefined;
        const hhex = hexByteStr(&c.hash, &hbuf);
        const ahex = hexByteStr(&c.first_addr, &abuf);
        try w.print(
            "{{\"cid\":{d},\"hash\":\"0x{s}\",\"addr\":\"0x{s}\",\"first_block\":{d},\"class\":\"{s}\",\"eligible\":{},\"code_len\":{d},\"live_bytes\":{d},\"blocks\":{d},\"jdests\":{d},\"loops\":{d},\"live_ops\":{d},\"alu_ops\":{d},\"stack_ops\":{d},\"mem_ops\":{d},\"keccak_ops\":{d},\"storage_ops\":{d},\"call_ops\":{d},\"log_ops\":{d},\"env_ops\":{d},\"other_host_ops\":{d},",
            .{
                c.cid,
                hhex[0..16],
                ahex,
                c.first_block,
                @tagName(c.truth_class),
                c.profile.eligible,
                c.profile.code_len,
                c.profile.live_bytes,
                c.profile.num_blocks,
                c.profile.num_jumpdests,
                c.profile.num_loops,
                c.profile.total_live_ops,
                c.profile.alu_ops,
                c.profile.stack_ops,
                c.profile.mem_ops,
                c.profile.keccak_ops,
                c.profile.storage_ops,
                c.profile.call_ops,
                c.profile.log_ops,
                c.profile.env_ops,
                c.profile.other_host_ops,
            },
        );
        try w.print(
            "\"proxy\":{},\"native_len\":{d},\"mapped_len\":{d},\"compile_ns_first\":{d},\"compile_ns\":{d},\"calls\":{d},\"calls_sh\":{d},\"self_gas\":{d},\"self_gas_sh\":{d},\"interp_ns\":{d},\"jit_ns\":{d},\"interp_ns_sh\":{d},\"jit_ns_sh\":{d},\"be_call\":{d},\"be_gas\":{d}}}",
            .{
                c.profile.isLikelyProxy(),
                c.profile.native_len,
                c.profile.mapped_len,
                c.profile.compile_ns_first,
                c.profile.compile_ns_median,
                c.calls,
                c.calls_second_half,
                c.self_gas_total,
                c.self_gas_second_half,
                c.interp_ns_total,
                c.jit_ns_total,
                c.interp_ns_second_half,
                c.jit_ns_second_half,
                c.breakeven_call,
                c.breakeven_gas,
            },
        );
    }
    try w.writeAll("]}\n");

    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, aw.written());
}

fn runMain(io: std.Io, minimal_args: std.process.Args) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try minimal_args.toSlice(arena);
    const opts = try parseArgs(argv);

    const cli = replay.CliOpts{
        .bundle_path = opts.bundle_path,
    };
    const bundle = try replay.loadBundle(arena, io, cli);

    var ctx = WorkerCtx{
        .io = io,
        .opts = opts,
        .bundle = &bundle,
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 * 1024 }, workerEntry, .{&ctx});
    thread.join();
    if (ctx.err) |err| return err;
}

pub fn main(init: std.process.Init) void {
    runMain(init.io, init.minimal.args) catch |err| {
        var buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buf);
        stderr.interface.print("guillotine-jit-audit: {s}\n", .{@errorName(err)}) catch std.process.exit(2);
        stderr.interface.flush() catch std.process.exit(2);
        std.process.exit(1);
    };
}
