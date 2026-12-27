//! Random batches on the engine and on the sequential CPU reference, with engine options that push the
//! rare paths: tiny lanes, small step budgets, tables that must grow, epochs that wrap, batches that
//! run while the one before them is not judged yet. Link the reference library (LINK or GE_LINK).
const std = @import("std");
const gpu = @import("gpu");
const engine = gpu.engine;
const check = gpu.fuzz.check;

const Allocator = std.mem.Allocator;

test {
    _ = @import("engine_fees.zig");
}

/// Small first classes, so that ordinary transactions have to climb.
fn narrow(lanes: u32, budget: u32) [engine.lanes.count]engine.lanes.Class {
    var classes = engine.lanes.default;
    classes[0] = .{
        .lanes = lanes,
        .budget = budget,
        .stack = 8,
        .memory = 64,
        .accts = 3,
        .slots = 2,
        .journal = 6,
        .frames = 2,
        .logs = 16,
        .code = 64,
    };
    classes[1] = .{
        .lanes = lanes,
        .budget = budget,
        .stack = 64,
        .memory = 1024,
        .accts = 8,
        .slots = 8,
        .journal = 24,
        .frames = 4,
        .logs = 64,
        .code = 512,
    };
    classes[2].lanes = 64;
    classes[2].budget = budget * 4;
    return classes;
}

const Subject = struct {
    engine: engine.Engine,
    /// Batches of the case so far.
    rounds: u64 = 0,
    conflicts: u64 = 0,
    retries: u64 = 0,
    launches: u64 = 0,
    parts: u64 = 0,
    batches: u64 = 0,
    compiled: u64 = 0,
    interpreted: u64 = 0,

    fn of(context: *anyopaque) *Subject {
        return @ptrCast(@alignCast(context));
    }

    fn load(context: *anyopaque, accounts: []const gpu.types.Account) anyerror!void {
        return of(context).engine.load(accounts);
    }

    fn dump(context: *anyopaque, arena: Allocator) anyerror![]const gpu.types.Account {
        return of(context).engine.dump(arena);
    }

    fn execute(
        context: *anyopaque,
        arena: Allocator,
        txs: []const gpu.types.Transaction,
        block: gpu.types.Block,
    ) anyerror!check.Answer {
        const self = of(context);
        const outcome = try self.engine.execute(try self.engine.encode(txs), block);
        switch (outcome) {
            .refused => |r| return .{ .refused = .{ .tx = r.tx, .status = r.status, .detail = r.detail } },
            .committed => |stats| {
                self.batches += 1;
                self.rounds += stats.rounds;
                self.conflicts += stats.conflicts;
                self.retries += stats.retries;
                self.launches += stats.launches;
                self.parts += stats.parts;
                self.compiled += stats.compiled;
                self.interpreted += stats.interpreted;
                return .{ .receipts = try self.engine.receipts(arena, outcome) };
            },
        }
    }

    /// Prints what the last command buffer left.
    fn describe(self: *Subject) void {
        for (self.engine.core.flights) |slot| {
            const flight = slot orelse continue;
            const p = &flight.progress;
            std.debug.print("  {any}\n  {any}\n", .{ flight.count().*, flight.ctl().* });
            std.debug.print("  part {any} round {d} at {d} groups {d} fresh {d} live {d}\n", .{
                p.part,
                p.round,
                p.at,
                p.groups_used,
                p.fresh,
                p.live,
            });
            for (p.plan.list()) |run| std.debug.print("  run {any}\n", .{run});
            for (flight.receipts.slice(gpu.abi.Receipt)[0..@min(flight.input.count, 100)], 0..) |r, i| {
                std.debug.print("  {d}: status {d} detail {d} group {x}\n", .{ i, r.status, r.detail, r.group });
            }
        }
    }

    fn view(self: *Subject) check.Subject {
        return .{ .context = self, .load = &load, .execute = &execute, .dump = &dump };
    }
};

const Setup = struct {
    name: []const u8,
    options: engine.Options,
    seeds: struct { first: u64, count: u64 },
};

fn compare(setup: Setup) !void {
    const gpa = std.testing.allocator;
    var subject: Subject = .{ .engine = try .init(gpa, setup.options) };
    defer subject.engine.deinit();
    var reference: gpu.ref.Reference = try .init(gpa, setup.options.fork);
    defer reference.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var stats: check.Stats = .{};
    for (setup.seeds.first..setup.seeds.first + setup.seeds.count) |seed| {
        _ = arena.reset(.retain_capacity);
        const case = try gpu.fuzz.batch.generate(arena.allocator(), seed, .{ .fork = setup.options.fork });
        const plan = try case.plan(arena.allocator());
        const failure = check.check(arena.allocator(), plan, subject.view(), &reference, &stats) catch |err| {
            std.debug.print("{s}: seed {d}: {t}: {s}\n", .{ setup.name, seed, err, subject.engine.diagnostics() });
            subject.describe();
            return err;
        };
        if (failure) |f| {
            std.debug.print("{s}: seed {d}: {f}\n", .{ setup.name, seed, f });
            return error.Different;
        }
    }
    std.debug.print("{s}: {d} batches, {d} txs ({d} compiled, {d} interpreted), {d} rounds, {d} parts, {d} conflicts, {d} retries, {d} launches\n", .{
        setup.name,
        subject.batches,
        stats.txs,
        subject.compiled,
        subject.interpreted,
        subject.rounds,
        subject.parts,
        subject.conflicts,
        subject.retries,
        subject.launches,
    });
    if (setup.options.tier == .compiled) try std.testing.expect(subject.compiled > 0);
}

const sizes: engine.Options = .{ .accounts = 1024, .slots = 1024, .max_txs = 512, .data_bytes = 1 << 18 };

test "default options" {
    try compare(.{ .name = "default", .options = sizes, .seeds = .{ .first = 1, .count = 120 } });
}

test "tiny lanes climb through the classes" {
    var options = sizes;
    options.classes = narrow(32, 1 << 14);
    try compare(.{ .name = "tiny lanes", .options = options, .seeds = .{ .first = 1000, .count = 60 } });
}

test "a small step budget suspends lanes" {
    var options = sizes;
    options.classes = narrow(64, 256);
    for (&options.classes) |*class| class.budget = 256;
    options.classes[0] = engine.lanes.default[0];
    options.classes[0].lanes = 64;
    options.classes[0].budget = 200;
    try compare(.{ .name = "small budget", .options = options, .seeds = .{ .first = 2000, .count = 60 } });
}

test "tiny tables grow, epochs wrap" {
    var options = sizes;
    options.accounts = 1;
    options.slots = 1;
    options.epoch = 4000;
    options.seed = 77;
    try compare(.{ .name = "tiny tables", .options = options, .seeds = .{ .first = 3000, .count = 60 } });
}

test "other forks" {
    var options = sizes;
    options.fork = .cancun;
    try compare(.{ .name = "cancun", .options = options, .seeds = .{ .first = 4000, .count = 40 } });
    options.fork = .prague;
    try compare(.{ .name = "prague", .options = options, .seeds = .{ .first = 5000, .count = 40 } });
}

test "compiled tier on normal and tiny lanes" {
    var normal = sizes;
    normal.tier = .compiled;
    try compare(.{ .name = "compiled", .options = normal, .seeds = .{ .first = 6000, .count = 12 } });
    var tight = normal;
    tight.classes = narrow(32, 200);
    try compare(.{ .name = "compiled tight", .options = tight, .seeds = .{ .first = 6100, .count = 8 } });
}
