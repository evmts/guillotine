//! Random batches: every executor has to report the receipts and the state of the judge after every batch.
//!
//! The first seed is printed when a case fails. GE_REF_SEED and GE_REF_CASES run other cases.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("ref_case.zig");

const types = gpu.types;

fn number(name: [*:0]const u8, default: u64) !u64 {
    const text = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(u64, std.mem.span(text), 0);
}

fn validate(first: u64, cases: u64, kinds: c.Kinds) !void {
    if (cases == 0) return error.EmptyCampaign;
    if (cases - 1 > std.math.maxInt(u64) - first) return error.SeedOverflow;
    if (kinds.count() < 2) return error.NeedTwoExecutors;
}

test "random reference campaigns need a pair and a nonempty representable range" {
    const pair: c.Kinds = .initMany(&.{ .serial, .revm });
    const last = std.math.maxInt(u64);
    try validate(last, 1, pair);
    try validate(last - 9, 10, pair);
    try std.testing.expectError(error.EmptyCampaign, validate(1, 0, pair));
    try std.testing.expectError(error.SeedOverflow, validate(last - 9, 11, pair));
    try std.testing.expectError(error.NeedTwoExecutors, validate(1, 1, .initMany(&.{.serial})));
}

fn sweep(fork: types.Fork) !void {
    const first = try number("GE_REF_SEED", 1);
    const cases = try number("GE_REF_CASES", 150);
    const kinds = try c.selection();
    try validate(first, cases, kinds);
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    var stats: Stats = .{};
    for (0..cases) |offset| {
        const seed = first + offset;
        _ = arena.reset(.retain_capacity);
        errdefer std.debug.print("replay with GE_REF_SEED={d} GE_REF_CASES=1, fork {t}\n", .{ seed, fork });
        const case = try gpu.fuzz.batch.generate(arena.allocator(), seed, .{ .fork = fork });
        try run(arena.allocator(), try case.plan(arena.allocator()), kinds, &stats);
    }
    if (stats.comparisons == 0 and stats.refused == 0) return error.NoComparisons;
    std.debug.print("{t}: {d} cases, {d} transactions, {d} valid, {d} succeeded, {d} logs, {d} batch comparisons, {d} fee refusals, {d} left out: ", .{
        fork, cases, stats.txs, stats.valid, stats.succeeded, stats.logs, stats.comparisons, stats.refused, stats.skipped,
    });
}

/// `skipped` counts executors that could not run a case: dependent shards, delegations on MinimalEvm.
const Stats = struct {
    txs: u64 = 0,
    valid: u64 = 0,
    succeeded: u64 = 0,
    logs: u64 = 0,
    skipped: u64 = 0,
    comparisons: u64 = 0,
    refused: u64 = 0,

    fn count(self: *Stats, receipts: []const types.Receipt) void {
        self.txs += receipts.len;
        for (receipts) |receipt| {
            self.valid += @intFromBool(receipt.status.class() != .invalid);
            self.succeeded += @intFromBool(receipt.status == .success);
            self.logs += receipt.logs.len;
        }
    }
};

fn run(arena: std.mem.Allocator, plan: gpu.fuzz.case.Plan, kinds: c.Kinds, stats: *Stats) !void {
    const judged = try arena.alloc(gpu.diff.Execution, plan.batches.len);
    // An executor can stop partway through a plan (dependent shards).
    // The next executor compares the prefix, then supplies the missing suffix.
    var initialized: usize = 0;
    for (c.all) |kind| {
        if (!kinds.contains(kind)) continue;
        const executor = try c.executor(kind, plan.fork);
        executor.load(plan.accounts) catch |err| {
            if (!c.unsupported(kind, executor)) return err;
            stats.skipped += 1;
            continue;
        };
        for (plan.batches, judged, 0..) |txs, *want, n| {
            errdefer std.debug.print("batch {d}\n", .{n});
            const receipts = executor.execute(arena, txs, plan.block) catch |err| switch (err) {
                // Independent groups are the exception in these batches.
                error.NotIndependent => {
                    const before = if (n == 0) plan.accounts else judged[n - 1].state;
                    try c.agreeState(kind, before, try executor.dump(arena), arena);
                    stats.skipped += 1;
                    break;
                },
                error.ReferenceFailed => {
                    if (kind == .serial and kinds.contains(.revm) and std.mem.eql(u8, executor.failure, "HostFailure")) {
                        return confirmFeeRefusal(arena, plan, n, stats);
                    }
                    std.debug.print("{t}: {s}\n", .{ kind, executor.failure });
                    return err;
                },
                else => return err,
            };
            const got: gpu.diff.Execution = .{ .receipts = receipts, .state = try executor.dump(arena) };
            if (n == initialized) {
                initialized += 1;
                want.* = got;
                stats.count(receipts);
            } else {
                try c.agree(kind, try c.comparable(arena, kind, want.*), try c.comparable(arena, kind, got));
                stats.comparisons += 1;
            }
        }
    }
}

test "random batches on Cancun" {
    try sweep(.cancun);
}

test "random batches on Prague" {
    try sweep(.prague);
}

test "random batches on Osaka" {
    try sweep(.osaka);
}

/// Synthetic balances can make the miner tip unrepresentable. Never ignore
/// a generic HostFailure. Replay from the original state and require revm to
/// reject the same transaction specifically for an overflowing beneficiary.
/// A refused case stops there. No later transaction is counted as checked.
fn confirmFeeRefusal(arena: std.mem.Allocator, plan: gpu.fuzz.case.Plan, failed: usize, stats: *Stats) !void {
    const serial = try c.executor(.serial, plan.fork);
    const revm = try c.executor(.revm, plan.fork);
    try serial.load(plan.accounts);
    try revm.load(plan.accounts);
    var before = try revm.dump(arena);
    for (plan.batches[0 .. failed + 1], 0..) |txs, n| {
        for (txs, 0..) |_, i| {
            errdefer std.debug.print("fee replay batch {d}, tx {d}\n", .{ n, i });
            const receipts = serial.execute(arena, txs[i..][0..1], plan.block) catch |err| {
                if (n != failed or err != error.ReferenceFailed or !std.mem.eql(u8, serial.failure, "HostFailure")) return err;
                if (revm.execute(arena, txs[i..][0..1], plan.block)) |_| {
                    return error.UnconfirmedHostFailure;
                } else |other| {
                    if (other != error.ReferenceFailed or !std.mem.eql(u8, revm.failure, "BeneficiaryOverflow")) return other;
                }
                try c.agreeState(.revm, before, try revm.dump(arena), arena);
                stats.refused += 1;
                return;
            };
            const got = try revm.execute(arena, txs[i..][0..1], plan.block);
            before = try revm.dump(arena);
            try c.agree(.revm, try c.comparable(arena, .revm, .{
                .receipts = receipts,
                .state = try serial.dump(arena),
            }), try c.comparable(arena, .revm, .{ .receipts = got, .state = before }));
            if (n == failed) stats.count(receipts);
            stats.comparisons += 1;
        }
    }
    return error.HostFailureNotReproduced;
}

test "fee replay distinguishes an overflowing tip from an exact fill" {
    const kinds: c.Kinds = .initMany(&.{ .serial, .revm });
    const enabled = try c.selection();
    if (!enabled.contains(.serial) or !enabled.contains(.revm)) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const txs = [_]types.Transaction{ c.call(0, c.other, 21_000), c.call(1, c.other, 21_000) };
    for ([_]u256{ 125_999, 126_000, 126_001 }) |room| {
        const plan: gpu.fuzz.case.Plan = .{
            .block = c.block,
            .accounts = &.{
                .{ .address = c.sender, .balance = c.rich },
                .{ .address = c.coinbase, .balance = std.math.maxInt(u256) - room },
            },
            .batches = &.{&txs},
        };
        var stats: Stats = .{};
        try run(a, plan, kinds, &stats);
        try std.testing.expectEqual(1, stats.comparisons);
        const refused = room < 126_000;
        try std.testing.expectEqual(@as(u64, @intFromBool(refused)), stats.refused);
        try std.testing.expectEqual(@as(u64, if (refused) 1 else 2), stats.txs);
        if (!refused) {
            try std.testing.expectError(error.HostFailureNotReproduced, confirmFeeRefusal(a, plan, 0, &stats));
        }
    }
}
