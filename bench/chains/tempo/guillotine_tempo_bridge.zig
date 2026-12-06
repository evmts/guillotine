//! C-ABI bridge exposing Guillotine's Tempo (`4217`, T0) hosts across multiple
//! `EvmProfile` configurations for in-process head-to-head benchmarking and
//! 0-tolerance gas/fee/balance/pool/storage parity verification against `revm`.

const std = @import("std");
const chains = @import("chains");
const workloads = @import("workloads.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const TempoHost = chains.TempoHost;
const Database = workloads.Database;

pub const TempoBenchInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    workload_id: u8,
    warmup: u32,
    iters: u32,
};

pub const TempoBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    fee_spent_lo: u64,
    validator_credit_lo: u64,
    sender_balance_lo: u64,
    recipient_balance_lo: u64,
    fee_manager_balance_lo: u64,
    pool_user_lo: u64,
    pool_validator_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
};

/// The P256-signed transaction of `tempo_0x76_p256_passkey`, so a peer verifies the
/// same signature over the same signing hash.
pub const TempoP256Fixture = extern struct {
    hash: [32]u8,
    r: [32]u8,
    s: [32]u8,
    x: [32]u8,
    y: [32]u8,
    signer: [20]u8,
};

fn runProfileBench(
    comptime profile: chains.EvmProfile,
    req: *const TempoBenchInput,
    out: *TempoBenchOutcome,
) !void {
    const workload = workloads.Workload.fromId(req.workload_id) orelse return error.UnknownWorkload;
    var fixture: workloads.Fixture = undefined;
    try fixture.init();
    var db = Database.init(allocator);
    defer db.deinit();
    try workloads.seed(&db, workload, &fixture);
    var host = try TempoHost(.mainnet, .T0, profile).init(allocator, &db, workloads.block());
    defer host.deinit();

    const iters: usize = @max(@as(usize, 1), req.iters);
    const warmup: usize = req.warmup;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);
    var io_inst = std.Io.Threaded.init_single_threaded;
    const io = io_inst.io();

    var last: workloads.Digest = undefined;
    for (0..warmup + iters) |idx| {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = try workloads.run(&host, workload, &fixture);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);
        last = try workloads.digest(&db, res, workload, &fixture);
        try db.revert_to_snapshot(snap);
        if (idx >= warmup) samples[idx - warmup] = dt;
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const med: f64 = if (iters % 2 == 1)
        @floatFromInt(samples[iters / 2])
    else
        @as(f64, @floatFromInt(samples[iters / 2 - 1] + samples[iters / 2])) / 2.0;
    const pool = workloads.tempo.fees.Pool.decode(last.pool);
    out.* = .{
        .success = @intFromBool(last.success),
        .gas_used = last.gas_used,
        .fee_spent_lo = @truncate(last.fee_spent),
        .validator_credit_lo = @truncate(last.validator_credit),
        .sender_balance_lo = @truncate(last.sender_balance),
        .recipient_balance_lo = @truncate(last.recipient_balance),
        .fee_manager_balance_lo = @truncate(last.fee_manager_balance),
        .pool_user_lo = @truncate(pool.reserve_user_token),
        .pool_validator_lo = @truncate(pool.reserve_validator_token),
        .slot0_lo = @truncate(last.slot0),
        .median_ns = med,
    };
}

export fn gtempo_bench_tx(req: *const TempoBenchInput, out: *TempoBenchOutcome) i32 {
    const res = switch (req.profile_id) {
        0 => runProfileBench(.portable, req, out),
        1 => runProfileBench(.optimized, req, out),
        2 => runProfileBench(.keccak_cached, req, out),
        3 => runProfileBench(.jit_aggressive, req, out),
        else => return -1,
    };
    res catch return -2;
    return 0;
}

export fn gtempo_p256_fixture(out: *TempoP256Fixture) i32 {
    var fixture: workloads.Fixture = undefined;
    fixture.init() catch return -2;
    out.* = .{
        .hash = fixture.p256_hash,
        .r = fixture.p256.r,
        .s = fixture.p256.s,
        .x = fixture.p256.x,
        .y = fixture.p256.y,
        .signer = fixture.passkey.bytes,
    };
    return 0;
}
