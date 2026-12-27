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
    if (stats.comparisons == 0) return error.NoComparisons;
    std.debug.print("{t}: {d} cases, {d} transactions, {d} valid, {d} succeeded, {d} logs, {d} batch comparisons, {d} left out: ", .{
        fork, cases, stats.txs, stats.valid, stats.succeeded, stats.logs, stats.comparisons, stats.skipped,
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
