//! Publication of one Block-STM incarnation into the multi-version memory.
const std = @import("std");
const mv = @import("mv_memory.zig");
const read_set = @import("read_set.zig");
const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;

/// Derive address range metadata once, after the last snapshot has closed.
fn prepare(db: *SpeculativeDb) !void {
    var designators = db.designators.iterator();
    while (designators.next()) |d| try db.write(.{ .designator = d.key_ptr.* }, .{ .designator = d.value_ptr.* });
    try db.overlay.indexSlots(db.allocator, db.arena.allocator(), db.tx_idx);
    if (db.coinbase_reward != 0) try db.write(.{ .reward = db.tx_idx }, .{ .reward = db.coinbase_reward });
}

pub fn publish(db: *SpeculativeDb, idx: u32, incarnation: u32, previous: ?*const SpeculativeDb, affected: []u64) !void {
    if (idx != db.tx_idx) return error.InvalidTransactionIndex;
    db.incarnation = incarnation;
    try prepare(db);
    read_set.markQuiet(db);
    try db.overlay.publish(db.memory, db.version(), affected);
    const prior = previous orelse return;
    for (prior.overlay.writes.items, 0..) |w, i| {
        if (!prior.overlay.exposed(i)) continue;
        // A reader of the withdrawn or replaced value saw an estimate since.
        db.memory.affects(w.key, w.hash, affected);
        if (!db.overlay.publishes(w.key, w.hash)) db.memory.invalidate(w.key, w.hash, prior.version(), true);
    }
}

pub fn abandon(db: *SpeculativeDb) void {
    db.overlay.clear();
    db.designators.clearRetainingCapacity();
    db.transient.clearRetainingCapacity();
    db.snapshots.clearRetainingCapacity();
    db.views.clearRetainingCapacity();
    db.transient_start = 0;
    db.coinbase_reward = 0;
}

pub fn markEstimate(db: *const SpeculativeDb) void {
    for (db.overlay.writes.items, 0..) |w, i| {
        if (db.overlay.exposed(i)) db.memory.invalidate(w.key, w.hash, db.version(), false);
    }
}

test "Block-STM publication hides quiet writes, reports affected readers and withdraws dropped keys" {
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    const addr: [20]u8 = @splat(0x31);
    const eoa: [20]u8 = @splat(0x32);
    var base = Database.init(a);
    defer base.deinit();
    try base.set_storage(addr, 1, 5);
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    try memory.reset(128);

    // Row 70 reads two slots, row 3 enumerates accounts for a state root.
    var reader = SpeculativeDb.start(a, &memory, &base, 70, @splat(0));
    defer reader.deinit();
    try std.testing.expectEqual(5, try reader.get_storage(addr, 1));
    try std.testing.expectEqual(0, try reader.get_storage(addr, 2));
    var scanner = SpeculativeDb.start(a, &memory, &base, 3, @splat(0));
    defer scanner.deinit();
    _ = try scanner.get_state_root();

    // A reentrancy lock: slot 1 goes 5 -> 6 -> 5. Slot 2 really changes.
    var first = SpeculativeDb.start(a, &memory, &base, 1, @splat(0));
    defer first.deinit();
    try std.testing.expectEqual(5, try first.get_storage(addr, 1));
    try first.set_storage(addr, 1, 6);
    try first.set_storage(addr, 1, 5);
    try std.testing.expectEqual(0, try first.get_storage(addr, 2));
    try first.set_storage(addr, 2, 9);
    var affected: [2]u64 = @splat(0);
    try first.publish(1, 0, null, &affected);
    const lock = mv.Key{ .storage = .{ .addr = addr, .slot = 1 } };
    try std.testing.expectEqual(mv.Read.base, memory.read(lock, 70));
    try std.testing.expectEqual(9, memory.read(.{ .storage = .{ .addr = addr, .slot = 2 } }, 70).value.value.storage);
    try std.testing.expect(affected[1] & (1 << (70 - 64)) != 0);
    try std.testing.expectEqual(0, affected[0] & (1 << 3));
    try std.testing.expectEqual(.invalid, try reader.validate());

    // The next incarnation writes an account instead: slot 2 is withdrawn and
    // both the slot reader and the account scanner are affected.
    var second = SpeculativeDb.start(a, &memory, &base, 1, @splat(0));
    defer second.deinit();
    try second.set_balance(eoa, 7);
    affected = @splat(0);
    try second.publish(1, 1, &first, &affected);
    try std.testing.expect(affected[1] & (1 << (70 - 64)) != 0);
    try std.testing.expect(affected[0] & (1 << 3) != 0);
    try std.testing.expectEqual(.valid, try reader.validate());
    try std.testing.expectEqual(.invalid, try scanner.validate());

    // The quiet write is still installed: serial execution stores the slot.
    try first.commit(&base);
    try std.testing.expectEqual(5, try base.get_storage(addr, 1));
    try std.testing.expectEqual(9, try base.get_storage(addr, 2));
}
