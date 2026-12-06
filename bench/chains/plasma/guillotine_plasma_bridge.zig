//! C-ABI bridge exposing Guillotine's Plasma (`9745`) hosts across multiple
//! `EvmProfile` configurations and all three fee lanes for in-process
//! head-to-head benchmarking and 0-tolerance wei/gas/storage parity
//! verification against `revm`.

const std = @import("std");
const chains = @import("chains");
const workload = @import("workload.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = workload.Address;
const Database = workload.Database;
const PlasmaHost = chains.PlasmaHost;

pub const PlasmaTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    lane: u8, // 0=standard, 1=sponsored_zero, 2=gas_token
    gas_limit: u64,
    value_lo: u64,
    to: [20]u8,
    code_ptr: ?[*]const u8,
    code_len: usize,
    input_ptr: ?[*]const u8,
    input_len: usize,
    warmup: u32,
    iters: u32,
};

pub const PlasmaBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    sender_xpl_lo: u64,
    paymaster_xpl_lo: u64,
    beneficiary_xpl_lo: u64,
    sender_usdt0_lo: u64,
    recipient_usdt0_lo: u64,
    paymaster_usdt0_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
};

fn runProfileBench(
    comptime profile: chains.EvmProfile,
    req: *const PlasmaTxInput,
    out: *PlasmaBenchOutcome,
) !void {
    const lane: workload.Lane = switch (req.lane) {
        0 => .standard,
        1 => .sponsored_zero,
        2 => .gas_token,
        else => return error.UnknownLane,
    };
    var db = Database.init(allocator);
    defer db.deinit();
    const code: []const u8 = if (req.code_len > 0) req.code_ptr.?[0..req.code_len] else &.{};
    try workload.seed(&db, lane, code);

    var host = try PlasmaHost(.mainnet, profile).init(allocator, &db, workload.block());
    defer host.deinit();
    host.sponsor = workload.SPONSOR;
    host.gas_token = workload.GAS_TOKEN;

    const tx = workload.host_common.Transaction{
        .kind = .eip1559,
        .sender = workload.SENDER,
        .to = Address{ .bytes = req.to },
        .nonce = 0,
        .gas_limit = req.gas_limit,
        .fee = .{ .dynamic = .{
            .max_fee_per_gas = workload.MAX_FEE,
            .max_priority_fee_per_gas = workload.PRIORITY_FEE,
        } },
        .value = req.value_lo,
        .input = if (req.input_len > 0) req.input_ptr.?[0..req.input_len] else &.{},
    };
    const iters: usize = @max(@as(usize, 1), req.iters);
    const warmup: usize = req.warmup;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var io_inst = std.Io.Threaded.init_single_threaded;
    const io = io_inst.io();

    var digest: workload.Digest = undefined;
    var idx: usize = 0;
    while (idx < warmup + iters) : (idx += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        digest = try workload.runOnce(&host, &db, lane, tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        try db.revert_to_snapshot(snap);
        if (idx >= warmup) samples[idx - warmup] = dt;
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const med: f64 = if (iters % 2 == 1)
        @floatFromInt(samples[iters / 2])
    else
        @as(f64, @floatFromInt(samples[iters / 2 - 1] + samples[iters / 2])) / 2.0;

    out.* = .{
        .success = @intFromBool(digest.success),
        .gas_used = digest.gas_used,
        .base_fee_paid_lo = @truncate(digest.base_fee_paid),
        .priority_fee_paid_lo = @truncate(digest.priority_fee_paid),
        .sender_xpl_lo = @truncate(digest.sender_xpl),
        .paymaster_xpl_lo = @truncate(digest.paymaster_xpl),
        .beneficiary_xpl_lo = @truncate(digest.beneficiary_xpl),
        .sender_usdt0_lo = @truncate(digest.sender_usdt0),
        .recipient_usdt0_lo = @truncate(digest.recipient_usdt0),
        .paymaster_usdt0_lo = @truncate(digest.paymaster_usdt0),
        .slot0_lo = @truncate(digest.slot0),
        .median_ns = med,
    };
}

/// Returns 0 on success, -1 for an unknown profile, -2 when execution failed.
export fn gplasma_bench_tx(req: *const PlasmaTxInput, out: *PlasmaBenchOutcome) i32 {
    const res = switch (req.profile_id) {
        0 => runProfileBench(.portable, req, out),
        1 => runProfileBench(.optimized, req, out),
        2 => runProfileBench(.keccak_cached, req, out),
        3 => runProfileBench(.jit_aggressive, req, out),
        else => return -1,
    };
    res catch |err| {
        std.log.err("gplasma_bench_tx failed: {s}", .{@errorName(err)});
        return -2;
    };
    return 0;
}
