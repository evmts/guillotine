//! Multi-config ReleaseFast benchmark suite for Tempo (`4217`, T0).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across Tempo workloads (TIP-20 payment, Fee AMM settlement, type `0x76` batch,
//! P256 passkey and sponsored WebAuthn transactions, contract compute) and enforces
//! 0-tolerance gas, fee, balance, pool and storage parity across every configuration.

const std = @import("std");
const chains = @import("chains");
const workloads = @import("workloads.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const tempo = chains.tempo;
const TempoHost = chains.TempoHost;
const EvmProfile = chains.EvmProfile;
const Database = workloads.Database;
const Workload = workloads.Workload;
const Digest = workloads.Digest;

const SampleStats = struct {
    median_ns: f64,
    p95_ns: f64,
    mgas_per_sec: f64,
    digest: Digest,
};

fn computeStats(samples: []u64, digest: Digest) SampleStats {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const n = samples.len;
    const median: f64 = if (n % 2 == 1)
        @floatFromInt(samples[n / 2])
    else
        @as(f64, @floatFromInt(samples[n / 2 - 1] + samples[n / 2])) / 2.0;
    const p95: f64 = @floatFromInt(samples[@min(n - 1, (n * 95 + 99) / 100 - 1)]);
    const mgas = if (median > 0) (@as(f64, @floatFromInt(digest.gas_used)) * 1_000.0) / median else 0;
    return .{ .median_ns = median, .p95_ns = p95, .mgas_per_sec = mgas, .digest = digest };
}

fn benchWorkloadForProfile(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime profile: EvmProfile,
    workload: Workload,
    fixture: *const workloads.Fixture,
) !SampleStats {
    var db = Database.init(allocator);
    defer db.deinit();
    try workloads.seed(&db, workload, fixture);
    var host = try TempoHost(.mainnet, .T0, profile).init(allocator, &db, workloads.block());
    defer host.deinit();

    // Warmup >= 20 calls so balanced JIT (thr=16) compiles before measurement.
    const warmup: usize = 24;
    const iters: usize = 80;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var digest: Digest = undefined;
    for (0..warmup + iters) |i| {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = try workloads.run(&host, workload, fixture);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);
        if (!res.receipt.success) return error.BenchmarkTxFailed;
        digest = try workloads.digest(&db, res, workload, fixture);
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return computeStats(samples, digest);
}

/// Pure fee path: gas-to-token conversion plus Fee AMM settlement, ns per op.
fn benchMicroFeeSettlement(io: std.Io) !f64 {
    const batches: usize = 60;
    const inner: usize = 2_000;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |k| {
            const used: u64 = 48_074 + @as(u64, @intCast(k));
            const settled = try tempo.fees.settle(100_000, used, 11_000_000_000, true);
            acc +%= settled.validator_credit +% settled.refund;
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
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

    var fixture: workloads.Fixture = undefined;
    try fixture.init();

    var matrix: [Workload.ALL.len][EvmProfile.ALL.len]SampleStats = undefined;
    for (Workload.ALL, 0..) |wl, w_idx| {
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try benchWorkloadForProfile(io, allocator, profile, wl, &fixture);
            matrix[w_idx][p_idx] = st;
            // 0-tolerance parity gate against the portable baseline.
            if (p_idx > 0 and !std.meta.eql(matrix[w_idx][0].digest, st.digest)) {
                std.log.err("PARITY MISMATCH on {s} profile {s}", .{ wl.name(), profile.slug() });
                return error.ParityMismatch;
            }
        }
    }
    const settle_ns = try benchMicroFeeSettlement(io);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;

    if (json_mode) {
        try w.writeAll("{\"chain\":\"tempo\",\"chain_id\":4217,\"spec\":\"t0\",\"parity_ok\":true,");
        try w.print("\"fee_settle_ns\":{d:.2},\"workloads\":[\n", .{settle_ns});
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
                    st.mgas_per_sec,
                });
            }
            const comma = if (w_idx + 1 < Workload.ALL.len) "," else "";
            try w.print("}}}}{s}\n", .{comma});
        }
        try w.writeAll("]}\n");
    } else {
        try w.writeAll("# Tempo (`4217`, `t0`) Multi-Config Guillotine Benchmark\n\n");
        try w.print("- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match ", .{
            Workload.ALL.len,
            Workload.ALL.len,
        });
        try w.writeAll("(gas, TIP-20 fee, validator credit, balances, pool, storage)\n");
        try w.print("- **Fee settlement (`feeAmount` + Fee AMM):** `{d:.2} ns/op`\n\n", .{settle_ns});
        try w.writeAll("| Workload | Gas | Fee (token units) | portable (ns) | optimized (ns) | keccak (ns) | ");
        try w.writeAll("jit-bal (ns) | jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
        try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
        for (Workload.ALL, 0..) |wl, w_idx| {
            const row = matrix[w_idx];
            var best_ns = row[0].median_ns;
            for (row) |st| best_ns = @min(best_ns, st.median_ns);
            const speedup = if (best_ns > 0) row[0].median_ns / best_ns else 1.0;
            try w.print("| `{s}` | {d} | {d} |", .{ wl.name(), row[0].digest.gas_used, row[0].digest.fee_spent });
            for (row) |st| try w.print(" {d:.0} |", .{st.median_ns});
            try w.print(" **{d:.2}x** |\n", .{speedup});
        }
    }
    try stdout.interface.flush();
}
