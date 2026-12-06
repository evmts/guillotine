//! Multi-config ReleaseFast benchmark suite for Arc (Circle) (`5042`, Zero8).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across Arc workloads (native 18-decimal USDC transfers, the 6-decimal ERC-20
//! interface at `0x3600...0000` running the Mainnet genesis bytecode, and generic
//! compute) and enforces 0-tolerance gas, fee, balance, storage, return-data and log
//! parity across every configuration.

const std = @import("std");
const chains = @import("chains");
const workloads = @import("workloads.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const arc = chains.arc;
const usdc = arc.usdc;
const EvmProfile = chains.EvmProfile;
const Workload = workloads.Workload;
const RunResult = workloads.RunResult;

const WARMUP: usize = 24; // >= 16 so balanced JIT admission compiles before measurement
const ITERS: usize = 80;

/// Checks that pin each workload to the Arc rule it exists to exercise.
fn checkSemantics(workload: Workload, result: RunResult) !void {
    const d = result.digest;
    if (d.success == workload.expectsFailure()) return error.BenchmarkOutcomeUnexpected;
    // The beneficiary receives base fee and priority fee; nothing is burned.
    const effective_price: u256 = workloads.BASE_FEE + workloads.PRIORITY_FEE;
    if (d.fee_paid != @as(u256, d.gas_used) * effective_price) return error.FeeNotFullyPaid;
    // `transferFrom` runs after a committed `approve`, whose fee the beneficiary also holds.
    const prior_fees = d.validator_balance - d.fee_paid;
    if ((prior_fees != 0) != (workload == .usdc_erc20_transfer_from)) return error.BeneficiaryCreditMismatch;
    if (d.total_supply != arc.genesis.TOTAL_SUPPLY) return error.TotalSupplyChanged;

    const one = usdc.ONE_USDC_NATIVE;
    switch (workload) {
        .native_usdc_transfer => {
            if (d.gas_used != 21_000 or d.watch_balance != 2 * one) return error.NativeTransferMismatch;
        },
        // 2.288228 USDC in 6 decimals moves exactly 2.288228e18 native wei.
        .usdc_erc20_transfer => {
            if (d.watch_balance != one + try usdc.toNative(2_288_228)) return error.Erc20ScalingMismatch;
            if (d.log_count != 2) return error.Erc20LogCountMismatch;
        },
        .usdc_erc20_transfer_new_account => {
            if (d.watch_balance != one) return error.Erc20ScalingMismatch;
        },
        .usdc_erc20_approve => if (d.probe_value != 5_000_000) return error.AllowanceMismatch,
        .usdc_erc20_transfer_from => {
            if (d.probe_value != 2_500_000) return error.AllowanceMismatch;
            if (d.watch_balance != one + try usdc.toNative(2_500_000)) return error.Erc20ScalingMismatch;
        },
        .usdc_erc20_balance_of => if (d.log_count != 0) return error.ViewEmittedLogs,
        .usdc_erc20_transfer_insufficient => if (d.watch_balance != 0) return error.RevertLeakedState,
        .compute_clz_loop, .amm_quote => if (d.probe_value == 0) return error.ChecksumMissing,
        // 64 XORs of the same hash cancel: the stored checksum is zero by construction.
        .keccak_mapping => if (d.probe_value != 0) return error.ChecksumMismatch,
        .p256_verify => {},
    }
}

fn benchMicroBaseFee(io: std.Io) f64 {
    const batches: usize = 60;
    const inner: usize = 2_000;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u64 = 0;
        for (0..inner) |i| {
            const values = arc.eip1559.computeGasValues(
                .{ .gas_used = 12_000_000 + i, .gas_limit = 30_000_000, .base_fee = 20_000_000_000 + acc % 1_000 },
                14_000_000,
                arc.FeeParams.LIVE,
            );
            acc +%= values.next_base_fee;
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
}

/// End-of-block accounting over the genesis ProtocolConfig bytecode and SystemAccounting.
fn benchFinishBlock(io: std.Io, allocator: std.mem.Allocator) !f64 {
    const evm = @import("evm");
    var db = evm.Database.init(allocator);
    defer db.deinit();
    try chains.hosts.arc.installMainnetGenesis(&db);
    var host = try chains.ArcHost(.mainnet, .ZERO8, .optimized).init(allocator, &db, .{
        .chain_id = 5_042,
        .number = workloads.BLOCK_NUMBER,
        .timestamp = workloads.BLOCK_TIMESTAMP,
        .gas_limit = workloads.BLOCK_GAS_LIMIT,
        .coinbase = workloads.VALIDATOR,
        .base_fee = workloads.BASE_FEE,
    });
    defer host.deinit();

    var samples: [ITERS]u64 = undefined;
    var i: usize = 0;
    while (i < WARMUP + ITERS) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        const values = try host.finishBlock(48_950);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        try db.revert_to_snapshot(snap);
        if (values.next_base_fee != arc.eip1559.LIVE_MIN_BASE_FEE) return error.FinishBlockMismatch;
        if (i >= WARMUP) samples[i - WARMUP] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @floatFromInt(samples[ITERS / 2]);
}

fn mgasPerSec(result: RunResult) f64 {
    if (result.median_ns <= 0) return 0;
    return @as(f64, @floatFromInt(result.digest.gas_used)) * 1_000.0 / result.median_ns;
}

const Matrix = [Workload.ALL.len][EvmProfile.ALL.len]RunResult;

fn writeJson(w: *std.Io.Writer, matrix: *const Matrix, base_fee_ns: f64, finish_ns: f64) !void {
    try w.writeAll("{\"chain\":\"arc\",\"chain_id\":5042,\"spec\":\"zero8\",\"parity_ok\":true,");
    try w.print("\"base_fee_compute_ns\":{d:.2},\"finish_block_ns\":{d:.1},\"workloads\":[\n", .{
        base_fee_ns,
        finish_ns,
    });
    for (Workload.ALL, 0..) |wl, w_idx| {
        try w.print("  {{\"name\":\"{s}\",\"gas_used\":{d},\"profiles\":{{", .{
            wl.name(),
            matrix[w_idx][0].digest.gas_used,
        });
        for (EvmProfile.ALL, 0..) |prof, p_idx| {
            const st = matrix[w_idx][p_idx];
            const sep = if (p_idx == 0) "" else ",";
            try w.print("{s}\"{s}\":{{\"median_ns\":{d:.1},\"p95_ns\":{d:.1},\"mgas_s\":{d:.1}}}", .{
                sep,
                prof.slug(),
                st.median_ns,
                st.p95_ns,
                mgasPerSec(st),
            });
        }
        const comma = if (w_idx + 1 < Workload.ALL.len) "," else "";
        try w.print("}}}}{s}\n", .{comma});
    }
    try w.writeAll("]}\n");
}

fn writeMarkdown(w: *std.Io.Writer, matrix: *const Matrix, base_fee_ns: f64, finish_ns: f64) !void {
    try w.writeAll("# Arc (Circle) (`5042`, `zero8`) Multi-Config Guillotine Benchmark\n\n");
    try w.print(
        "- **0-tolerance parity:** `{d}/{d}` workloads × `7/7` profiles exact match " ++
            "(gas, fee, balances, storage, return data, logs)\n",
        .{ Workload.ALL.len, Workload.ALL.len },
    );
    try w.print("- **Arc base fee `computeGasValues` (EMA + clamp):** `{d:.2} ns/op`\n", .{base_fee_ns});
    try w.print("- **`finishBlock` (ProtocolConfig + SystemAccounting, optimized):** `{d:.0} ns/op`\n\n", .{finish_ns});
    try w.writeAll("| Workload | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | " ++
        "jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (Workload.ALL, 0..) |wl, w_idx| {
        const row = matrix[w_idx];
        const base_ns = row[0].median_ns;
        var best_ns = base_ns;
        for (row) |st| best_ns = @min(best_ns, st.median_ns);
        const speedup = if (best_ns > 0) base_ns / best_ns else 1.0;
        try w.print(
            "| `{s}` | {d} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | **{d:.2}x** |\n",
            .{
                wl.name(),        row[0].digest.gas_used,
                row[0].median_ns, row[1].median_ns,
                row[2].median_ns, row[3].median_ns,
                row[4].median_ns, row[5].median_ns,
                row[6].median_ns, speedup,
            },
        );
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var json_mode = false;
    var args_it = try init.minimal.args.iterateAllocator(allocator);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) json_mode = true;
    }

    var matrix: Matrix = undefined;
    for (Workload.ALL, 0..) |wl, w_idx| {
        var scratch = workloads.Scratch{};
        const spec = try workloads.specFor(wl, &scratch);
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try workloads.run(profile, allocator, io, spec, WARMUP, ITERS);
            matrix[w_idx][p_idx] = st;
            if (p_idx == 0) {
                checkSemantics(wl, st) catch |err| {
                    std.log.err("SEMANTIC CHECK FAILED on {s}: {s}", .{ wl.name(), @errorName(err) });
                    return err;
                };
            }
            // 0-tolerance parity gate against the portable baseline.
            if (p_idx > 0 and !std.meta.eql(matrix[w_idx][0].digest, st.digest)) {
                std.log.err("PARITY MISMATCH on {s} profile {s}", .{ wl.name(), profile.slug() });
                return error.ParityMismatch;
            }
        }
    }

    const base_fee_ns = benchMicroBaseFee(io);
    const finish_ns = try benchFinishBlock(io, allocator);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    if (json_mode) {
        try writeJson(w, &matrix, base_fee_ns, finish_ns);
    } else {
        try writeMarkdown(w, &matrix, base_fee_ns, finish_ns);
    }
    try stdout.interface.flush();
}
