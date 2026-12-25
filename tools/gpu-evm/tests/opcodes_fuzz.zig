//! Generated batches: the interpreter runs them on one lane in order and the CPU executor judges
//! receipts and state.
//!
//!   GE_SEED=n    first seed (default 1)
//!   GE_CASES=n   cases per fork (default 60)
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");
const Serial = @import("opcodes_serial.zig").Serial;

const lasting = std.heap.smp_allocator;

fn number(name: [*:0]const u8, default: u64) !u64 {
    const text = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(u64, std.mem.span(text), 0);
}

/// Lane classes and budgets that the cases go through.
const budgets = [_]u32{ 1 << 20, 300, 5000, 1 << 20, 60_000 };

fn runCase(arena: std.mem.Allocator, fork: gpu.types.Fork, seed: u64, stats: *gpu.fuzz.check.Stats) !bool {
    var serial: Serial = .{ .host = try c.hostOf(fork), .echoes = @intCast(seed * 7 % 32) };
    serial.caps.budget = budgets[seed % budgets.len];
    if (std.c.getenv("GE_TRACE") != null) std.debug.print("{t} seed {d}\n", .{ fork, seed });
    const case = try gpu.fuzz.batch.generate(arena, seed, .{ .fork = fork });
    const plan = try case.plan(arena);
    const reference = try c.referenceOf(fork);
    const failure = gpu.fuzz.check.check(arena, plan, serial.subject(), reference, stats) catch |err| {
        std.debug.print("\n{t} seed {d}: {t} {s}\n", .{ fork, seed, err, reference.failure });
        return false;
    };
    const found = failure orelse return true;
    std.debug.print("\n{t} seed {d} budget {d} echoes {d}: {f}\n", .{ fork, seed, serial.caps.budget, serial.echoes, found });
    return false;
}

test "generated batches agree with the CPU" {
    const first = try number("GE_SEED", 1);
    const count = try number("GE_CASES", 60);
    var arena_state = std.heap.ArenaAllocator.init(lasting);
    defer arena_state.deinit();
    var stats: gpu.fuzz.check.Stats = .{};
    var failures: usize = 0;
    for (c.all_forks) |fork| for (first..first + count) |seed| {
        _ = arena_state.reset(.retain_capacity);
        if (!try runCase(arena_state.allocator(), fork, seed, &stats)) failures += 1;
        if (failures >= 5) return error.TestFailed;
    };
    if (failures != 0) return error.TestFailed;
    try std.testing.expect(stats.txs > count);
}
