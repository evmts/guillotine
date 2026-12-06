//! Multi-config ReleaseFast benchmark suite for Plasma (`9745`).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across Plasma workloads in all three fee lanes and enforces 0-tolerance gas,
//! XPL (sender, paymaster, beneficiary), USDT0, and storage parity across every
//! configuration.

const std = @import("std");
const chains = @import("chains");
const workload = @import("workload.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const plasma = chains.plasma;
const PlasmaHost = chains.PlasmaHost;
const EvmProfile = chains.EvmProfile;
const Database = workload.Database;
const Digest = workload.Digest;

const Workload = enum {
    xpl_transfer,
    usdt0_transfer_sponsored,
    usdt0_transfer_xpl_gas,
    usdt0_transfer_usdt0_gas,
    compute_loop,
    keccak_mapping_64,
    amm_quote_64,
    amm_quote_usdt0_gas,

    pub const ALL = [_]Workload{
        .xpl_transfer,
        .usdt0_transfer_sponsored,
        .usdt0_transfer_xpl_gas,
        .usdt0_transfer_usdt0_gas,
        .compute_loop,
        .keccak_mapping_64,
        .amm_quote_64,
        .amm_quote_usdt0_gas,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .xpl_transfer => "xpl_transfer_base_fee_burn",
            .usdt0_transfer_sponsored => "usdt0_transfer_sponsored_zero_fee",
            .usdt0_transfer_xpl_gas => "usdt0_transfer_xpl_gas",
            .usdt0_transfer_usdt0_gas => "usdt0_transfer_usdt0_gas_token",
            .compute_loop => "compute_loop_200",
            .keccak_mapping_64 => "keccak_mapping_slot_64",
            .amm_quote_64 => "amm_constant_product_64",
            .amm_quote_usdt0_gas => "amm_constant_product_64_usdt0_gas_token",
        };
    }

    pub fn lane(self: Workload) workload.Lane {
        return switch (self) {
            .usdt0_transfer_sponsored => .sponsored_zero,
            .usdt0_transfer_usdt0_gas, .amm_quote_usdt0_gas => .gas_token,
            else => .standard,
        };
    }

    fn code(self: Workload) []const u8 {
        return switch (self) {
            .compute_loop => &workload.COMPUTE_LOOP_CODE,
            .keccak_mapping_64 => &workload.KECCAK_MAPPING_CODE,
            .amm_quote_64, .amm_quote_usdt0_gas => &workload.AMM_QUOTE_CODE,
            else => &.{},
        };
    }

    fn target(self: Workload) workload.Address {
        return switch (self) {
            .xpl_transfer => workload.RECIPIENT,
            .usdt0_transfer_sponsored, .usdt0_transfer_xpl_gas, .usdt0_transfer_usdt0_gas => workload.USDT0,
            else => workload.CONTRACT,
        };
    }
};

const SampleStats = struct {
    median_ns: f64,
    mean_ns: f64,
    p95_ns: f64,
    gas_used: u64,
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
    var sum: u128 = 0;
    for (samples) |s| sum += s;
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n));
    const p95_idx = @min(n - 1, (n * 95 + 99) / 100 - 1);
    const p95: f64 = @floatFromInt(samples[p95_idx]);
    const mgas = if (median > 0) (@as(f64, @floatFromInt(digest.gas_used)) * 1_000.0) / median else 0;
    return .{
        .median_ns = median,
        .mean_ns = mean,
        .p95_ns = p95,
        .gas_used = digest.gas_used,
        .mgas_per_sec = mgas,
        .digest = digest,
    };
}

fn benchWorkloadForProfile(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime profile: EvmProfile,
    wl: Workload,
) !SampleStats {
    var db = Database.init(allocator);
    defer db.deinit();
    const lane = wl.lane();
    try workload.seed(&db, lane, wl.code());

    var host = try PlasmaHost(.mainnet, profile).init(allocator, &db, workload.block());
    defer host.deinit();
    host.sponsor = workload.SPONSOR;
    host.gas_token = workload.GAS_TOKEN;

    const calldata = workload.transferCalldata();
    const is_token = wl.target().equals(workload.USDT0);
    const tx = workload.host_common.Transaction{
        .kind = .eip1559,
        .sender = workload.SENDER,
        .to = wl.target(),
        .nonce = 0,
        .gas_limit = if (lane == .sponsored_zero) 100_000 else 1_000_000,
        .fee = .{ .dynamic = .{
            .max_fee_per_gas = workload.MAX_FEE,
            .max_priority_fee_per_gas = workload.PRIORITY_FEE,
        } },
        .value = if (wl == .xpl_transfer) 1_000_000_000 else 0,
        .input = if (is_token) &calldata else &.{},
    };

    // Warmup >= 20 calls so balanced JIT (thr=16) compiles before measurement.
    const warmup: usize = 24;
    const iters: usize = 80;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var digest: Digest = undefined;
    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        digest = try workload.runOnce(&host, &db, lane, tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        try db.revert_to_snapshot(snap);
        if (!digest.success) return error.BenchmarkTxFailed;
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return computeStats(samples, digest);
}

/// Lane invariants every profile must satisfy before parity is compared.
fn checkLaneInvariants(wl: Workload, d: Digest) !void {
    const charge = d.base_fee_paid + d.priority_fee_paid;
    switch (wl.lane()) {
        .standard => {
            if (d.paymaster_xpl != workload.INITIAL_XPL) return error.PaymasterChargedInStandardLane;
        },
        .sponsored_zero => {
            if (d.sender_xpl != 0) return error.SponsoredSenderCharged;
            if (d.paymaster_xpl != workload.INITIAL_XPL - charge) return error.SponsoredPaymasterMismatch;
        },
        .gas_token => {
            if (d.sender_xpl != workload.INITIAL_XPL) return error.GasTokenSenderChargedXpl;
            if (d.paymaster_xpl != workload.INITIAL_XPL - charge) return error.GasTokenPaymasterMismatch;
            const expected = try plasma.gas_token.tokenCost(charge, workload.GAS_TOKEN_RATE);
            if (d.paymaster_usdt0 != expected) return error.GasTokenChargeMismatch;
        },
    }
    if (d.beneficiary_xpl != d.priority_fee_paid) return error.BeneficiaryTipMismatch;
    const supply = d.sender_usdt0 + d.recipient_usdt0 + d.paymaster_usdt0;
    if (supply != workload.INITIAL_USDT0) return error.Usdt0NotConserved;
}

fn benchMicroBaseFee(io: std.Io) !f64 {
    var parent = plasma.eip1559.ParentHeader{
        .gas_limit = 36_000_000,
        .gas_used = 27_000_000,
        .base_fee = 35_000_000_000,
    };
    // Hide the header from the optimizer and chain each result into the next
    // input so the loop cannot be folded to a constant.
    std.mem.doNotOptimizeAway(&parent);
    const batches: usize = 60;
    const inner: usize = 2_000;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |_| {
            const next = try plasma.eip1559.calcBaseFee(parent);
            try plasma.eip1559.verifyBaseFee(parent, next);
            acc +%= next;
            parent.base_fee = 1_000_000_000 + (next % 1_000_000_000);
            parent.gas_used = 9_000_000 + @as(u64, @truncate(next % 27_000_000));
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
}

const Matrix = [Workload.ALL.len][EvmProfile.ALL.len]SampleStats;

fn writeJson(w: *std.Io.Writer, matrix: *const Matrix, base_fee_ns: f64) !void {
    try w.writeAll("{\"chain\":\"plasma\",\"chain_id\":9745,\"spec\":\"prague\",\"parity_ok\":true,");
    try w.print("\"eip1559_calc_verify_ns\":{d:.2},\"workloads\":[\n", .{base_fee_ns});
    for (Workload.ALL, 0..) |wl, w_idx| {
        try w.print("  {{\"name\":\"{s}\",\"gas_used\":{d},\"profiles\":{{", .{ wl.name(), matrix[w_idx][0].gas_used });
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
}

fn writeMarkdown(w: *std.Io.Writer, matrix: *const Matrix, base_fee_ns: f64) !void {
    try w.writeAll("# Plasma (`9745`, Reth `prague`) Multi-Config Guillotine Benchmark\n\n");
    try w.print(
        "- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match " ++
            "(gas, sender/paymaster/beneficiary XPL, USDT0 balances, storage)\n",
        .{ Workload.ALL.len, Workload.ALL.len },
    );
    try w.print("- **EIP-1559 `calcBaseFee + verifyBaseFee`:** `{d:.2} ns/op`\n\n", .{base_fee_ns});
    try w.writeAll("| Workload | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | " ++
        "jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (Workload.ALL, 0..) |wl, w_idx| {
        const row = matrix[w_idx];
        var best_ns = row[0].median_ns;
        for (row) |st| best_ns = @min(best_ns, st.median_ns);
        const speedup = if (best_ns > 0) row[0].median_ns / best_ns else 1.0;
        try w.print("| `{s}` | {d} |", .{ wl.name(), row[0].gas_used });
        for (row) |st| try w.print(" {d:.0} |", .{st.median_ns});
        try w.print(" **{d:.2}x** |\n", .{speedup});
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
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try benchWorkloadForProfile(io, allocator, profile, wl);
            matrix[w_idx][p_idx] = st;
            checkLaneInvariants(wl, st.digest) catch |err| {
                std.log.err("LANE INVARIANT {s} on {s} profile {s}", .{ @errorName(err), wl.name(), profile.slug() });
                return err;
            };
            // 0-tolerance parity gate against portable baseline.
            if (p_idx > 0 and !std.meta.eql(matrix[w_idx][0].digest, st.digest)) {
                std.log.err("PARITY MISMATCH on {s} profile {s}", .{ wl.name(), profile.slug() });
                return error.ParityMismatch;
            }
        }
    }

    const base_fee_ns = try benchMicroBaseFee(io);
    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    if (json_mode) try writeJson(w, &matrix, base_fee_ns) else try writeMarkdown(w, &matrix, base_fee_ns);
    try w.flush();
}
