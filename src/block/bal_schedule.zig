//! Normalized per-transaction EIP-7928 dependencies. Borrowed declarations must
//! include protocol accesses (fees/nonces) as well as contract accesses.
//! Edges always point from a lower transaction index to a higher one.
const std = @import("std");
const mv = @import("mv_memory.zig");

pub const Transaction = struct {
    reads: []const mv.Key = &.{},
    writes: []const mv.Key = &.{},
};

pub fn conflict(first: Transaction, second: Transaction) bool {
    for (first.writes) |key| {
        for (second.reads) |other| if (overlap(key, other)) return true;
        for (second.writes) |other| if (overlap(key, other)) return true;
    }
    for (first.reads) |key| {
        for (second.writes) |other| if (overlap(key, other)) return true;
    }
    return false;
}

fn overlap(key: mv.Key, other: mv.Key) bool {
    if (std.meta.eql(key, other)) return true;
    // A wipe changes every slot, including slots absent from the pre-state.
    if (key == .cleared and other == .storage) return std.mem.eql(u8, &key.cleared, &other.storage.addr);
    if (other == .cleared and key == .storage) return overlap(other, key);
    if (key == .storage_keys and other == .storage) {
        return std.mem.eql(u8, &key.storage_keys.addr, &other.storage.addr);
    }
    if (other == .storage_keys and key == .storage) return overlap(other, key);
    return false;
}

/// Compute earliest conflict-free wave numbers without allocating. The caller
/// owns the output; invalid lengths are rejected before touching it.
pub fn waves(txs: []const Transaction, output: []u32) !void {
    if (txs.len != output.len or txs.len > std.math.maxInt(u32)) return error.InvalidBal;
    for (txs, 0..) |tx, index| {
        var wave: u32 = 0;
        for (txs[0..index], output[0..index]) |previous, level| {
            if (conflict(previous, tx)) wave = @max(wave, level + 1);
        }
        output[index] = wave;
    }
}

pub fn allows(tx: Transaction, key: mv.Key, writing: bool) bool {
    for (tx.writes) |declared| if (std.meta.eql(declared, key)) return true;
    if (!writing) {
        for (tx.reads) |declared| if (std.meta.eql(declared, key)) return true;
    }
    return false;
}

test "BAL DAG handles fan-in, read sharing, storage wipes and malformed lengths" {
    const slot: mv.Key = .{ .storage = .{ .addr = @splat(1), .slot = 1 } };
    const account: mv.Key = .{ .account = @splat(2) };
    const txs = [_]Transaction{
        .{ .writes = &.{slot} },
        .{ .writes = &.{account} },
        .{ .reads = &.{ slot, account } },
        .{ .reads = &.{slot} },
        .{ .writes = &.{.{ .cleared = @splat(1) }} },
    };
    var levels: [5]u32 = undefined;
    try waves(&txs, &levels);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 1, 1, 2 }, &levels);
    try std.testing.expectError(error.InvalidBal, waves(&txs, levels[0..4]));
    try std.testing.expect(!allows(txs[2], slot, true));
    try std.testing.expect(allows(txs[2], slot, false));
}

/// Recheck all final reads and writes before committing any base state.
pub fn verify(txs: []const Transaction, rows: anytype) !void {
    for (txs, rows) |tx, *row| {
        if (row.db.scanned_accounts) return error.BalViolation;
        var reads = row.db.reads.keyIterator();
        while (reads.next()) |key| {
            if (!allows(tx, key.*, false)) return error.BalViolation;
        }
        for (row.db.overlay.writes.items) |write| {
            if (!allows(tx, write.key, true)) return error.BalViolation;
        }
    }
}

test "BAL multi-worker execution has zero aborts and matches unguided and serial state" {
    const executor = @import("parallel_executor.zig").ParallelExecutor;
    const Database = @import("../storage/database.zig").Database;
    const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
    const Context = struct {
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };
        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }
        pub fn execute(_: *@This(), _: *Worker, db: anytype, index: u32) !executor.Receipt {
            const addr: [20]u8 = @splat(@intCast(index % 4));
            const value = try db.get_balance(addr);
            try db.set_balance(addr, value + index + 1);
            return .{ .success = true, .gas_used = @intCast(value) };
        }
    };
    const allocator = std.testing.allocator;
    var serial = Database.init(allocator);
    defer serial.deinit();
    var guided = Database.init(allocator);
    defer guided.deinit();
    var unguided = Database.init(allocator);
    defer unguided.deinit();
    const pool = try executor.WorkerPool.init(allocator, std.testing.io, 4);
    defer pool.deinit();
    var ctx: Context = .{};
    var worker: Context.Worker = .{};
    var expected: [64]executor.Receipt = undefined;
    var actual: [64]executor.Receipt = undefined;
    var plain: [64]executor.Receipt = undefined;
    var keys: [64][1]mv.Key = undefined;
    var declared: [64]Transaction = undefined;
    for (&keys, &declared, &expected, 0..) |*key, *tx, *receipt, index| {
        key.* = .{.{ .account = @splat(@intCast(index % 4)) }};
        tx.* = .{ .writes = key };
        receipt.* = try ctx.execute(&worker, &serial, @intCast(index));
    }
    const stats = try executor.runWithBal(pool, &guided, @splat(99), &actual, &ctx, &declared);
    _ = try executor.runWithPool(pool, &unguided, @splat(99), &plain, &ctx);
    try std.testing.expectEqual(0, stats.reexecutions);
    try std.testing.expectEqual(0, stats.work.aborted);
    try std.testing.expectEqualDeep(expected, actual);
    try std.testing.expectEqualDeep(expected, plain);
    try std.testing.expectEqual(try serial.get_state_root(), try guided.get_state_root());
    try std.testing.expectEqual(try serial.get_state_root(), try unguided.get_state_root());
    const before = try guided.get_state_root();
    declared[0] = .{};
    try std.testing.expectError(error.BalViolation, executor.runWithBal(pool, &guided, @splat(99), &actual, &ctx, &declared));
    try std.testing.expectEqual(before, try guided.get_state_root());
}

test "BAL eliminates a forced stale-read abort with the same final state" {
    const executor = @import("parallel_executor.zig").ParallelExecutor;
    const Database = @import("../storage/database.zig").Database;
    const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
    const Context = struct {
        force: bool,
        observed: std.atomic.Value(bool) = .init(false),
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };
        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }
        pub fn execute(self: *@This(), _: *Worker, db: *SpeculativeDb, index: u32) !executor.Receipt {
            const addr: [20]u8 = @splat(4);
            const value = try db.get_balance(addr);
            if (self.force) {
                if (index == 1) self.observed.store(true, .release);
                // Bound the rendezvous; a stuck scheduler fails instead of hanging.
                var ready = false;
                for (0..10_000) |_| {
                    ready = if (index == 0) self.observed.load(.acquire) else db.memory.read(.{ .account = addr }, 1) == .value;
                    if (ready) break;
                    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
                }
                if (!ready) return error.RendezvousTimeout;
            }
            try db.set_balance(addr, value + 1);
            return .{ .success = true, .gas_used = @intCast(value) };
        }
    };
    const allocator = std.testing.allocator;
    const pool = try executor.WorkerPool.init(allocator, std.testing.io, 2);
    defer pool.deinit();
    var plain = Database.init(allocator);
    defer plain.deinit();
    var guided = Database.init(allocator);
    defer guided.deinit();
    var ctx: Context = .{ .force = true };
    var expected: [2]executor.Receipt = undefined;
    var actual: [2]executor.Receipt = undefined;
    const speculative = try executor.runWithPool(pool, &plain, @splat(99), &expected, &ctx);
    try std.testing.expect(speculative.reexecutions > 0);
    ctx.force = false;
    const tx: Transaction = .{ .writes = &.{.{ .account = @splat(4) }} };
    const scheduled = try executor.runWithBal(pool, &guided, @splat(99), &actual, &ctx, &.{ tx, tx });
    try std.testing.expectEqual(0, scheduled.reexecutions);
    try std.testing.expectEqual(0, scheduled.work.aborted);
    try std.testing.expectEqualDeep(expected, actual);
    try std.testing.expectEqual(2, try guided.get_balance(@splat(4)));
    try std.testing.expectEqual(try plain.get_state_root(), try guided.get_state_root());
}
