//! The GPU engine against the sequential CPU reference: directed cases, generated batches, and proof that
//! a wrong result does not pass. Receipts and the whole state must be equal.
//!
//!     GE_LINK=.scratch/ref/libguillotine_ref.dylib GE_OPT=Debug tools/gpu-evm/dev.sh test tests/differential.zig \
//!         shaders/exec_interp.metal shaders/settle.metal
const std = @import("std");
const gpu = @import("gpu");
const scenes = @import("differential_scene.zig");
const orders = @import("differential_cases.zig");
const money = @import("differential_money.zig");

const Allocator = std.mem.Allocator;
const fuzz = gpu.fuzz;
const types = gpu.types;
const testing = std.testing;
const forks = std.enums.values(types.Fork);

/// The engine under test and the judge for one fork.
const Bench = struct {
    engine: fuzz.subject.Gpu,
    judge: gpu.ref.Reference,
    stats: fuzz.check.Stats = .{},

    fn init(config: fuzz.subject.Config) !Bench {
        var engine: fuzz.subject.Gpu = try .init(testing.allocator, config);
        errdefer engine.deinit();
        return .{ .engine = engine, .judge = try .init(testing.allocator, config.fork) };
    }

    fn deinit(self: *Bench) void {
        self.engine.deinit();
        self.judge.deinit();
    }

    /// Null when the engine agrees with the judge.
    fn check(self: *Bench, arena: Allocator, plan: fuzz.case.Plan) !?fuzz.check.Failure {
        return fuzz.check.check(arena, plan, self.engine.subject(), &self.judge, &self.stats);
    }
};

fn say(name: []const u8, config: fuzz.subject.Config, failure: fuzz.check.Failure) void {
    std.debug.print("\n{s} ({t}, {t}, {t})\n{f}\n", .{ name, config.engine, config.fork, config.limits, failure });
}

/// Whether the engine found as many conflicts as the rules allow.
fn statistics(bench: *const Bench, want: scenes.Want) bool {
    const last = bench.engine.last orelse return want == .any or want == .refused;
    return switch (want) {
        .any => true,
        .parallel => last.rounds == 1 and last.conflicts == 0,
        .conflict => last.conflicts > 0,
        .refused => bench.engine.totals.refused > 0,
    };
}

/// Cancun has no delegations: a call of 0xef0100 is an invalid opcode there.
fn wanted(case: scenes.Case, fork: types.Fork) scenes.Want {
    return if (case.want == .refused and fork == .cancun) .any else case.want;
}

fn directed(config: fuzz.subject.Config, cases: []const scenes.Case) !void {
    var bench: Bench = try .init(config);
    defer bench.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var bad: u32 = 0;
    for (cases) |case| {
        defer _ = arena.reset(.retain_capacity);
        var scene: scenes.Scene = .{ .arena = arena.allocator(), .fork = config.fork };
        try case.build(&scene);
        bench.engine.totals = .{};
        if (try bench.check(arena.allocator(), try scene.plan())) |failure| {
            bad += 1;
            say(case.name, config, failure);
        } else if (config.limits == .normal and !statistics(&bench, wanted(case, config.fork))) {
            bad += 1;
            const totals = bench.engine.totals;
            std.debug.print("\n{s} ({t}): expected {t}, {f}", .{ case.name, config.fork, case.want, totals });
        }
    }
    try testing.expectEqual(@as(u32, 0), bad);
}

test "directed cases on every fork" {
    for (forks) |fork| {
        try directed(.{ .fork = fork }, &orders.all);
        try directed(.{ .fork = fork }, &money.all);
    }
}

test "directed cases with very small lanes" {
    try directed(.{ .limits = .tight, .seed = 7 }, &orders.all);
    try directed(.{ .limits = .tight, .seed = 7 }, &money.all);
}

/// Replay one case with `fuzz --seed N --count 1 --fork F --profile P --limits L`.
fn generated(config: fuzz.subject.Config, first: u64, count: u64) !void {
    var bench: Bench = try .init(config);
    defer bench.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (std.enums.values(fuzz.batch.Profile)) |profile| {
        for (first..first + count) |seed| {
            defer _ = arena.reset(.retain_capacity);
            const options: fuzz.batch.Options = .{ .fork = config.fork, .profile = profile };
            const case = try fuzz.batch.generate(arena.allocator(), seed, options);
            const failure = try bench.check(arena.allocator(), try case.plan(arena.allocator())) orelse continue;
            say(@tagName(profile), config, failure);
            std.debug.print("seed {d}\n", .{seed});
            return error.TestDifference;
        }
    }
    const status = &bench.stats.statuses;
    try testing.expect(status[@backingInt(types.Status.success)] > 0 and status[@backingInt(types.Status.revert)] > 0);
    try testing.expect(bench.engine.totals.conflicts > 0);
}

test "generated batches on every fork" {
    for (forks) |fork| try generated(.{ .fork = fork }, 1000, 3);
}

test "generated batches with very small lanes" {
    try generated(.{ .limits = .tight, .seed = 1 }, 2000, 3);
}

/// The judge with one wrong detail in its answer.
const Liar = struct {
    judge: *gpu.ref.Reference,
    lie: gpu.diff.Field,

    pub fn load(self: *Liar, accounts: []const types.Account) !void {
        return self.judge.load(accounts);
    }

    pub fn execute(self: *Liar, arena: Allocator, txs: []const types.Transaction, block: types.Block) ![]types.Receipt {
        const receipts = try self.judge.execute(arena, txs, block);
        const receipt = &receipts[1];
        const logs = try arena.dupe(types.Log, receipt.logs);
        receipt.logs = logs;
        switch (self.lie) {
            .status => receipt.status = .revert,
            .gas_used => receipt.gas_used += 1,
            .gas_refund => receipt.gas_refund += 1,
            .output => receipt.output = &.{1},
            .created => receipt.created = scenes.sink,
            .log_count => receipt.logs = logs[1..],
            .log_address => logs[1].address[0] ^= 1,
            .log_topics => logs[0].topics = &.{ 1, 2, 3 },
            .log_data => logs[1].data = try flipped(arena, logs[1].data),
            else => {},
        }
        return receipts;
    }

    fn flipped(arena: Allocator, data: []const u8) ![]const u8 {
        const copy = try arena.dupe(u8, data);
        if (copy.len > 0) copy[copy.len - 1] ^= 1;
        return if (copy.len > 0) copy else &.{0};
    }

    pub fn dump(self: *Liar, arena: Allocator) ![]types.Account {
        const accounts = try self.judge.dump(arena);
        for (accounts, 0..) |*account, i| {
            if (account.storage.len < 2) continue;
            switch (self.lie) {
                .nonce => account.nonce += 1,
                .balance => account.balance += 1,
                .code => account.code = account.code[1..],
                .storage => account.storage = account.storage[1..],
                .account_missing => {
                    const rest = accounts[i + 1 ..];
                    return std.mem.concat(arena, types.Account, &.{ accounts[0..i], rest });
                },
                else => {},
            }
        }
        return accounts;
    }
};

test "every wrong detail is reported" {
    var bench: Bench = try .init(.{});
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scene: scenes.Scene = .{ .arena = arena, .fork = .osaka };
    try scene.users(3, scenes.rich);
    try scene.contract(0, 0, &.{ .{ .key = 0, .value = 5 }, .{ .key = 1, .value = 6 } });
    for (0..3) |n| try scene.call(@intCast(n), 0, 0, &.{ .{ .show = 0 }, .{ .show = 1 } });
    const plan = try scene.plan();
    try testing.expectEqual(null, try bench.check(arena, plan));
    for ([_]gpu.diff.Field{
        .status,     .gas_used, .gas_refund, .output,  .created, .log_count, .log_address,
        .log_topics, .log_data, .nonce,      .balance, .code,    .storage,
    }) |field| {
        var liar: Liar = .{ .judge = &bench.judge, .lie = field };
        const found = try fuzz.check.check(arena, plan, bench.engine.subject(), &liar, &bench.stats);
        const first = (found orelse return error.TestNoFailure).report.first() orelse return error.TestNoFailure;
        try testing.expectEqual(field, first.field);
        const in_receipt = @backingInt(field) < @backingInt(gpu.diff.Field.state_order);
        try testing.expectEqual(@as(?u32, if (in_receipt) 1 else null), first.tx);
    }
    var liar: Liar = .{ .judge = &bench.judge, .lie = .account_missing };
    const found = try fuzz.check.check(arena, plan, bench.engine.subject(), &liar, &bench.stats);
    try testing.expectEqual(gpu.diff.Field.account_extra, found.?.report.first().?.field);
}
