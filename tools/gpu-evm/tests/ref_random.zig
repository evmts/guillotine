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

fn sweep(fork: types.Fork) !void {
    const first = try number("GE_REF_SEED", 1);
    const cases = try number("GE_REF_CASES", 150);
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    var stats: Stats = .{};
    for (first..first + cases) |seed| {
        _ = arena.reset(.retain_capacity);
        errdefer std.debug.print("replay with GE_REF_SEED={d} GE_REF_CASES=1, fork {t}\n", .{ seed, fork });
        const case = try gpu.fuzz.batch.generate(arena.allocator(), seed, .{ .fork = fork });
        try run(arena.allocator(), try case.plan(arena.allocator()), &stats);
    }
    std.debug.print("{t}: {d} cases, {d} transactions, {d} valid, {d} succeeded, {d} logs, {d} left out: ", .{
        fork, cases, stats.txs, stats.valid, stats.succeeded, stats.logs, stats.skipped,
    });
}

/// `skipped` counts executors that could not run a case: dependent shards, delegations on MinimalEvm.
const Stats = struct {
    txs: u64 = 0,
    valid: u64 = 0,
    succeeded: u64 = 0,
    logs: u64 = 0,
    skipped: u64 = 0,

    fn count(self: *Stats, receipts: []const types.Receipt) void {
        self.txs += receipts.len;
        for (receipts) |receipt| {
            self.valid += @intFromBool(receipt.status.class() != .invalid);
            self.succeeded += @intFromBool(receipt.status == .success);
            self.logs += receipt.logs.len;
        }
    }
};

fn run(arena: std.mem.Allocator, plan: gpu.fuzz.case.Plan, stats: *Stats) !void {
    const judged = try arena.alloc(gpu.diff.Execution, plan.batches.len);
    var judge: ?gpu.ref.Kind = null;
    for (c.all) |kind| {
        if (!c.enabled(kind)) continue;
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
                else => return err,
            };
            const got: gpu.diff.Execution = .{ .receipts = receipts, .state = try executor.dump(arena) };
            if (judge == null or judge == kind) {
                judge = kind;
                want.* = got;
                stats.count(receipts);
            } else try c.agree(kind, try c.comparable(arena, kind, want.*), try c.comparable(arena, kind, got));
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
