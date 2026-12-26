//! Executors in the role of the engine under test.
const std = @import("std");
const types = @import("types.zig");
const check = @import("fuzz_check.zig");
const engines = @import("engine.zig");
const ref = @import("ref.zig");

const Allocator = std.mem.Allocator;
const Class = engines.lanes.Class;
const now = @import("engine_pool.zig").now;

/// What a program can test: the two tiers of the GPU engine, or the CPU judge itself, which proves the
/// checks and the fixtures.
pub const Name = enum { interpreter, compiled, reference };

/// Lane classes of the engine.
pub const Limits = enum {
    /// The limits of the engine with fewer lanes, because the batches are small.
    normal,
    /// Very small first classes, so that groups are suspended and move to larger classes all the time.
    tight,
    /// The limits of the engine with the least number of lanes, for batches of one.
    single,
};

pub const Config = struct {
    engine: Name = .interpreter,
    fork: types.Fork = .osaka,
    limits: Limits = .normal,
    /// Table sizes at the start.
    accounts: u32 = 1024,
    slots: u32 = 2048,
    max_txs: u32 = 1024,
    data_bytes: u32 = 256 << 10,
    /// Hash seed of the tables.
    seed: u32 = 0,
};

/// Sums of the statistics that the engine reported.
pub const Totals = struct {
    batches: u64 = 0,
    refused: u64 = 0,
    rounds: u64 = 0,
    conflicts: u64 = 0,
    retries: u64 = 0,
    launches: u64 = 0,
    /// Batches that were split because of the coinbase.
    split: u64 = 0,
    interpreted: u64 = 0,
    compiled: u64 = 0,
    gpu_ns: u64 = 0,
    /// Wall time of the host: starting the engine, loading states, running batches, reading states.
    init_ns: u64 = 0,
    load_ns: u64 = 0,
    run_ns: u64 = 0,
    dump_ns: u64 = 0,

    /// A compiled campaign may retry on the interpreter, but cannot claim coverage from retries alone.
    pub fn requireCoverage(self: Totals, requested: Name) error{NoCompiledTransactions}!void {
        if (requested == .compiled and self.compiled == 0) return error.NoCompiledTransactions;
    }

    pub fn add(self: *Totals, other: Totals) void {
        inline for (comptime std.meta.fieldNames(Totals)) |name| @field(self, name) += @field(other, name);
    }

    /// Two lines: what the device did, and where the wall time of the threads went.
    pub fn format(self: Totals, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("device: {d} batches, {d} refused, {d} rounds, {d} conflicts, {d} retries, ", .{
            self.batches, self.refused, self.rounds, self.conflicts, self.retries,
        });
        try w.print("{d} command buffers, {d} split, {d} interpreted, {d} compiled\n", .{
            self.launches, self.split, self.interpreted, self.compiled,
        });
        const ms = 1_000_000;
        try w.print("time: device {d} ms, init {d} ms, load {d} ms, run {d} ms, dump {d} ms\n", .{
            self.gpu_ns / ms, self.init_ns / ms, self.load_ns / ms, self.run_ns / ms, self.dump_ns / ms,
        });
    }
};

/// The GPU engine and what it reported.
pub const Gpu = struct {
    engine: engines.Engine,
    /// Statistics of the last batch. Null when it was refused.
    last: ?engines.Stats = null,
    totals: Totals = .{},

    pub fn init(gpa: Allocator, config: Config) !Gpu {
        const start = now();
        var engine: engines.Engine = try .init(gpa, .{
            .fork = config.fork,
            .accounts = config.accounts,
            .slots = config.slots,
            .max_txs = config.max_txs,
            .data_bytes = config.data_bytes,
            .tier = if (config.engine == .compiled) .compiled else .interpreter,
            .promote_hot_contracts = false,
            .seed = config.seed,
            .threads = 1,
            .classes = classes(config.limits),
        });
        errdefer engine.deinit();
        return .{ .engine = engine, .totals = .{ .init_ns = now() - start } };
    }

    pub fn deinit(self: *Gpu) void {
        self.engine.deinit();
        self.* = undefined;
    }

    pub fn subject(self: *Gpu) check.Subject {
        return Calls(Gpu).of(self);
    }

    fn load(self: *Gpu, accounts: []const types.Account) !void {
        const start = now();
        defer self.totals.load_ns += now() - start;
        return self.engine.load(accounts);
    }

    fn dump(self: *Gpu, arena: Allocator) ![]const types.Account {
        const start = now();
        defer self.totals.dump_ns += now() - start;
        return self.engine.dump(arena);
    }

    fn execute(self: *Gpu, arena: Allocator, txs: []const types.Transaction, block: types.Block) !check.Answer {
        self.last = null;
        const start = now();
        defer self.totals.run_ns += now() - start;
        const outcome = try self.engine.execute(try self.engine.encode(txs), block);
        switch (outcome) {
            .refused => |r| {
                self.totals.refused += 1;
                return .{ .refused = .{ .tx = r.tx, .status = r.status, .detail = r.detail } };
            },
            .committed => |stats| {
                try self.note(&stats, txs.len);
                return .{ .receipts = try self.engine.receipts(arena, outcome) };
            },
        }
    }

    /// Adds the statistics. Every transaction must have run on the device.
    fn note(self: *Gpu, stats: *const engines.Stats, count: usize) !void {
        const ran = @as(u64, stats.interpreted) + stats.compiled;
        if (ran != count or (count > 0 and stats.gpu_ns == 0)) return error.NotOnTheGpu;
        self.last = stats.*;
        self.totals.add(.{
            .batches = 1,
            .rounds = stats.rounds,
            .conflicts = stats.conflicts,
            .retries = stats.retries,
            .launches = stats.launches,
            .split = @intFromBool(stats.parts > 1),
            .interpreted = stats.interpreted,
            .compiled = stats.compiled,
            .gpu_ns = stats.gpu_ns,
        });
    }
};

fn classes(limits: Limits) [engines.lanes.count]Class {
    var out = engines.lanes.default;
    for (&out, 0..) |*class, i| {
        class.lanes = if (limits == .single) 32 else @min(class.lanes, @as(u32, 512) >> @intCast(@min(i, 4)));
    }
    if (limits != .tight) return out;
    out[0] = .{
        .lanes = 128,
        .budget = 40,
        .stack = 24,
        .memory = 96,
        .accts = 3,
        .slots = 2,
        .journal = 6,
        .frames = 1,
        .logs = 12,
        .code = 64,
    };
    out[1] = .{
        .lanes = 64,
        .budget = 300,
        .stack = 80,
        .memory = 512,
        .accts = 6,
        .slots = 6,
        .journal = 24,
        .frames = 3,
        .logs = 40,
        .code = 256,
    };
    out[2].budget = 3000;
    return out;
}

/// The CPU reference in the role of the engine. Like the engine it refuses a batch with a transaction
/// type that it does not run, before it changes the state.
pub const Judge = struct {
    reference: ref.Reference,

    pub fn subject(self: *Judge) check.Subject {
        return Calls(Judge).of(self);
    }

    pub fn deinit(self: *Judge) void {
        self.reference.deinit();
    }

    fn load(self: *Judge, accounts: []const types.Account) !void {
        return self.reference.load(accounts);
    }

    fn dump(self: *Judge, arena: Allocator) ![]const types.Account {
        return self.reference.dump(arena);
    }

    fn execute(self: *Judge, arena: Allocator, txs: []const types.Transaction, block: types.Block) !check.Answer {
        for (txs, 0..) |tx, i| {
            if (tx.kind != .blob and tx.kind != .set_code) continue;
            return .{ .refused = .{ .tx = @intCast(i), .status = .unsupported_tx, .detail = @backingInt(tx.kind) } };
        }
        return .{ .receipts = try self.reference.execute(arena, txs, block) };
    }
};

/// The functions of a `Subject` for an executor.
fn Calls(comptime T: type) type {
    return struct {
        fn of(self: *T) check.Subject {
            return .{ .context = self, .load = &load, .execute = &execute, .dump = &dump };
        }
        fn from(context: *anyopaque) *T {
            return @ptrCast(@alignCast(context));
        }
        fn load(context: *anyopaque, accounts: []const types.Account) anyerror!void {
            return from(context).load(accounts);
        }
        fn dump(context: *anyopaque, arena: Allocator) anyerror![]const types.Account {
            return from(context).dump(arena);
        }
        fn execute(
            context: *anyopaque,
            arena: Allocator,
            txs: []const types.Transaction,
            block: types.Block,
        ) anyerror!check.Answer {
            return from(context).execute(arena, txs, block);
        }
    };
}

/// An executor on the heap.
pub const Owned = struct {
    gpa: Allocator,
    executor: union(enum) { gpu: *Gpu, judge: *Judge },

    pub fn open(gpa: Allocator, config: Config) !Owned {
        if (config.engine == .reference) {
            const judge = try gpa.create(Judge);
            errdefer gpa.destroy(judge);
            judge.* = .{ .reference = try .init(gpa, config.fork) };
            return .{ .gpa = gpa, .executor = .{ .judge = judge } };
        }
        const gpu = try gpa.create(Gpu);
        errdefer gpa.destroy(gpu);
        gpu.* = try .init(gpa, config);
        return .{ .gpa = gpa, .executor = .{ .gpu = gpu } };
    }

    pub fn deinit(self: *Owned) void {
        switch (self.executor) {
            inline else => |executor| {
                executor.deinit();
                self.gpa.destroy(executor);
            },
        }
        self.* = undefined;
    }

    pub fn subject(self: *const Owned) check.Subject {
        return switch (self.executor) {
            inline else => |executor| executor.subject(),
        };
    }

    /// What the GPU engine reported so far.
    pub fn totals(self: *const Owned) Totals {
        return switch (self.executor) {
            .gpu => |gpu| gpu.totals,
            .judge => .{},
        };
    }
};
