//! Serial installation of validated Block-STM incarnations into the base database.
const std = @import("std");
const invariant = @import("../internal/invariant.zig");
const Database = @import("../storage/database.zig").Database;
const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
const mv = @import("mv_memory.zig");
const Allocator = std.mem.Allocator;
const Error = SpeculativeDb.Error;
const Addr = [20]u8;
const Hash = [32]u8;

/// A transaction begins with empty transient storage. Preserve the last
/// transaction's surviving slots for hosts that inspect the database directly.
pub fn commitTransient(self: *const SpeculativeDb, base: *Database) !void {
    invariant.assert(self.transient_start <= self.transient.items.len, "settle.commitTransient: start > len");
    const entries = self.transient.items[self.transient_start..];
    const count = std.math.cast(u32, entries.len) orelse return error.OutOfMemory;
    const map = if (base.overlay_active) &base.overlay_transient else &base.transient_storage;
    try map.ensureTotalCapacity(count);
    if (base.snapshot_depth() != 0) {
        try base.undo_log.tags.ensureUnusedCapacity(base.allocator, count);
        try base.undo_log.slots.ensureUnusedCapacity(base.allocator, count);
    }
    base.clear_transient_storage();
    for (entries) |entry| try base.set_transient_storage(entry.key.addr, entry.key.slot, entry.value);
}

/// Database snapshots preserve known designators even on CALL rollback.
/// A failed host commit must also restore this auxiliary content index.
pub fn collectNewTargets(
    self: *const SpeculativeDb,
    allocator: Allocator,
    base: *const Database,
    targets: *std.ArrayList(Hash),
) !void {
    var hashes = self.designators.keyIterator();
    while (hashes.next()) |hash| {
        if (!base.delegation_targets.contains(hash.*)) try targets.append(allocator, hash.*);
    }
}

pub fn commit(self: *const SpeculativeDb, base: *Database) !void {
    var targets: std.ArrayList(Hash) = .empty;
    defer targets.deinit(self.allocator);
    try collectNewTargets(self, self.allocator, base, &targets);
    errdefer for (targets.items) |hash| {
        _ = base.delegation_targets.remove(hash);
    };
    const depth = base.snapshot_depth();
    _ = try base.create_snapshot();
    errdefer base.revert_to_depth(depth);
    try apply(self, base);
    base.commit_to_depth(depth);
    invariant.assert(base.snapshot_depth() == depth, "settle.commit: snapshot depth mismatch");
}

/// Install the writes of a validated incarnation. The caller holds a snapshot
/// that undoes a partial installation. Only the last write to an account or a
/// slot is installed, in log order: an earlier write to the same key is
/// replaced before anything can read it, and a storage wipe keeps its place
/// among the writes that survive. A quiet write is installed too: serial
/// execution stores the entry even when its value does not change.
pub fn apply(self: *const SpeculativeDb, base: *Database) !void {
    for (self.overlay.writes.items) |w| switch (w.key) {
        .account => |addr| {
            if (w.stale) continue;
            if (w.value.account) |acc| try base.set_account(addr, acc) else try base.delete_account(addr);
        },
        .storage => |slot| {
            if (w.stale) continue;
            try base.set_storage(slot.addr, slot.slot, w.value.storage);
        },
        .code => {
            _ = try base.set_code(w.value.code);
        },
        .cleared => |addr| try base.clear_account_storage(addr),
        .designator => |hash| try base.delegation_targets.put(hash, w.value.designator),
        .reward, .storage_keys => {},
    };
    if (self.coinbase_reward != 0) {
        const balance = try std.math.add(u256, try base.get_balance(self.coinbase), self.coinbase_reward);
        try base.set_balance(self.coinbase, balance);
    }
}

/// Root materialization needs every key. A collision check can stop at the
/// first nonzero witness because get_storage records its version and wipe.
fn visitSlot(db: *SpeculativeDb, addr: Addr, slot: u256, collect: ?*std.ArrayList(u256)) Error!bool {
    if (collect) |slots| {
        try slots.append(db.allocator, slot);
        return false;
    }
    return try db.get_storage(addr, slot) != 0;
}

fn scanSlots(db: *SpeculativeDb, addr: Addr, collect: ?*std.ArrayList(u256)) Error!bool {
    var local = db.overlay.slotIterator(addr);
    while (local.next()) |slot| if (try visitSlot(db, addr, slot, collect)) return true;
    if (collect == null and db.overlay.wipe(addr) != null) return false;

    var base = db.base.storage.accountIterator(addr);
    while (base.next()) |slot| if (try visitSlot(db, addr, slot.key, collect)) return true;
    if (db.base.overlay_active) {
        var overlay = db.base.overlay_storage.accountIterator(addr);
        while (overlay.next()) |slot| if (try visitSlot(db, addr, slot.key, collect)) return true;
    }
    if (db.tx_idx == 0) return false;
    const range = try db.scanned_storage_addrs.getOrPut(db.allocator, addr);
    if (!range.found_existing) {
        // Subscribe before sampling, even when no writer exists yet.
        db.memory.note(mv.storageScanHash(addr), db.tx_idx);
        range.value_ptr.* = db.memory.storageWriters(addr);
    }
    var head = range.value_ptr.*;
    while (head) |writer| : (head = writer.previous) {
        if (writer.tx_idx >= db.tx_idx) continue;
        const key: mv.Key = .{ .storage_keys = .{ .addr = addr, .tx_idx = writer.tx_idx } };
        const value = (try db.observe(key)).value orelse continue;
        for (value.storage_keys) |slot| if (try visitSlot(db, addr, slot, collect)) return true;
    }
    return false;
}

pub fn hasStorage(db: *SpeculativeDb, addr: Addr) Error!bool {
    if (try db.get_account(addr)) |account| {
        if (!std.mem.eql(u8, &account.storage_root, &@as(Hash, @splat(0))) and
            !std.mem.eql(u8, &account.storage_root, &@import("voltaire").EMPTY_TRIE_ROOT)) return true;
    }
    return scanSlots(db, addr, null) catch |err| {
        db.note(err);
        return err;
    };
}

/// Materialize the visible view only for hosts explicitly requesting a trie root.
pub fn stateRoot(db: *SpeculativeDb) Error!Hash {
    return stateRootInner(db) catch |err| {
        db.note(err);
        return err;
    };
}

fn stateRootInner(db: *SpeculativeDb) Error!Hash {
    var state = Database.init(db.allocator);
    defer state.deinit();
    var accounts: std.ArrayList(Addr) = .empty;
    defer accounts.deinit(db.allocator);
    // Every lower account publication from here on revalidates this reader.
    db.memory.note(mv.account_scan, db.tx_idx);
    try db.memory.collectAccounts(db.allocator, &accounts);
    var base = db.base.accounts.keyIterator();
    while (base.next()) |addr| try accounts.append(db.allocator, addr.*);
    if (db.base.overlay_active) {
        if (db.base.overlay_single_active) {
            try accounts.append(db.allocator, db.base.overlay_single_addr);
        }
        var overlay = db.base.overlay_accounts.keyIterator();
        while (overlay.next()) |addr| try accounts.append(db.allocator, addr.*);
    }
    for (db.overlay.writes.items) |w| if (w.key == .account) {
        try accounts.append(db.allocator, w.key.account);
    };
    try accounts.append(db.allocator, db.coinbase);
    var slots: std.ArrayList(u256) = .empty;
    defer slots.deinit(db.allocator);
    for (accounts.items) |addr| {
        // Observe the underlying account even when locally shadowed by `db.overlay`
        // so inserting `addr` into `root_accounts` can never hide a lower tx's
        // publication of `addr` after an inner CALL reverts the local write.
        _ = try db.observe(.{ .account = addr });
        if (!db.scanned_accounts) try db.root_accounts.put(db.allocator, addr, {});
        if (state.account_exists(addr)) continue;
        const account = (try db.get_account(addr)) orelse continue;
        try state.set_account(addr, account);
        slots.clearRetainingCapacity();
        _ = try scanSlots(db, addr, &slots);
        for (slots.items) |slot| try state.set_storage(addr, slot, try db.get_storage(addr, slot));
    }
    db.scanned_accounts = true;
    return state.get_state_root();
}

test "Block-STM install applies the last write per key in log order across a storage wipe" {
    const a = std.testing.allocator;
    const addr: [20]u8 = @splat(0x41);
    var base = Database.init(a);
    defer base.deinit();
    try base.set_storage(addr, 3, 30);
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    var tx = SpeculativeDb.start(a, &memory, &base, 0, @splat(0));
    defer tx.deinit();
    try tx.set_balance(addr, 1);
    try tx.set_storage(addr, 1, 11);
    try tx.set_storage(addr, 2, 21);
    try tx.clear_account_storage(addr);
    try tx.set_storage(addr, 2, 22);
    try tx.set_storage(addr, 2, 23);
    try tx.set_balance(addr, 2);
    const depth = base.snapshot_depth();
    _ = try base.create_snapshot();
    try apply(&tx, &base);
    try std.testing.expectEqual(0, try base.get_storage(addr, 1));
    try std.testing.expectEqual(23, try base.get_storage(addr, 2));
    try std.testing.expectEqual(0, try base.get_storage(addr, 3));
    try std.testing.expectEqual(2, try base.get_balance(addr));
    base.revert_to_depth(depth);
    try std.testing.expectEqual(30, try base.get_storage(addr, 3));
    try std.testing.expectEqual(0, try base.get_balance(addr));
}

test "Block-STM stateRoot catches phantom lower publication of locally written and reverted account" {
    const a = std.testing.allocator;
    const addr: Addr = @splat(0x73);
    var base = Database.init(a);
    defer base.deinit();
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    try memory.reset(8);

    // Higher tx 3 blindly writes `addr` inside a snapshot, computes stateRoot, then reverts.
    var reader = SpeculativeDb.start(a, &memory, &base, 3, @splat(0));
    defer reader.deinit();
    const snap = try reader.create_snapshot();
    try reader.set_account(addr, .{
        .balance = 1,
        .nonce = 0,
        .code_hash = @splat(0),
        .storage_root = @import("voltaire").EMPTY_TRIE_ROOT,
    });
    _ = try reader.get_state_root();
    try reader.revert_to_snapshot(snap);
    try std.testing.expectEqual(SpeculativeDb.Verdict.valid, try reader.validate());

    // Lower tx 1 later publishes `addr`; validation MUST invalidate tx 3 (no phantom bypass).
    var writer = SpeculativeDb.start(a, &memory, &base, 1, @splat(0));
    defer writer.deinit();
    try writer.set_balance(addr, 999);
    var affected = [_]u64{0};
    try writer.publish(1, 0, null, &affected);
    try std.testing.expect((affected[0] & (@as(u64, 1) << 3)) != 0);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
}

test "Block-STM address range invalidates higher hasStorage reader on late slot write" {
    const a = std.testing.allocator;
    const addr: Addr = @splat(0x74);
    var base = Database.init(a);
    defer base.deinit();
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    try memory.reset(128);

    var reader = SpeculativeDb.start(a, &memory, &base, 72, @splat(0));
    defer reader.deinit();
    try std.testing.expect(!try reader.has_storage(addr));
    try std.testing.expectEqual(SpeculativeDb.Verdict.valid, try reader.validate());

    var writer = SpeculativeDb.start(a, &memory, &base, 66, @splat(0));
    defer writer.deinit();
    try writer.set_storage(addr, 42, 7);
    var affected = [_]u64{ 0, 0 };
    try writer.publish(66, 0, null, &affected);
    try std.testing.expect((affected[72 / 64] & (@as(u64, 1) << @intCast(72 % 64))) != 0);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
}

test "Block-STM fresh CREATE observes no unrelated writer ranges, even after a retry" {
    const a = std.testing.allocator;
    const addr: Addr = @splat(0xfa);
    var base = Database.init(a);
    defer base.deinit();
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    try memory.reset(128);

    var writer = SpeculativeDb.start(a, &memory, &base, 0, @splat(0));
    defer writer.deinit();
    var affected: [2]u64 = @splat(0);
    for (0..64) |i| {
        writer.reset(&memory, &base, @intCast(i), @splat(0));
        try writer.set_storage(@splat(0xaa), i, 7);
        try writer.publish(@intCast(i), 0, null, &affected);
    }
    var reader = SpeculativeDb.start(a, &memory, &base, 72, @splat(0));
    defer reader.deinit();
    try std.testing.expect(!try reader.has_storage(addr));
    try std.testing.expectEqual(1, reader.reads.count()); // Only the destination account.
    try std.testing.expectEqual(SpeculativeDb.Verdict.valid, try reader.validate());

    // A new writer for a previously absent destination cannot hide behind
    // a second scan in the same incarnation.
    writer.reset(&memory, &base, 65, @splat(0));
    try writer.set_storage(addr, 9, 11);
    try writer.publish(65, 0, null, &affected);
    _ = try reader.has_storage(addr);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
    reader.reset(&memory, &base, 72, @splat(0));
    try std.testing.expect(try reader.has_storage(addr));
    writer.markEstimate();
    try std.testing.expectEqual(@as(u32, 65), (try reader.validate()).pending);
    var retry = SpeculativeDb.start(a, &memory, &base, 65, @splat(0));
    defer retry.deinit();
    try retry.publish(65, 1, &writer, &affected);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
    reader.reset(&memory, &base, 72, @splat(0));
    try std.testing.expect(!try reader.has_storage(addr));

    // A withdrawn history can be republished under a new incarnation.
    writer.reset(&memory, &base, 65, @splat(0));
    try writer.set_storage(addr, 10, 12);
    try writer.publish(65, 2, &retry, &affected);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
    reader.reset(&memory, &base, 72, @splat(0));
    try std.testing.expect(try reader.has_storage(addr));
    retry.reset(&memory, &base, 66, @splat(0));
    try retry.clear_account_storage(addr);
    try retry.publish(66, 0, null, &affected);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
    reader.reset(&memory, &base, 72, @splat(0));
    try std.testing.expect(!try reader.has_storage(addr));

    try memory.reset(128);
    reader.reset(&memory, &base, 72, @splat(0));
    try std.testing.expect(!try reader.has_storage(addr));
    try std.testing.expectEqual(1, reader.reads.count());
}

test "Block-STM storage presence matches serial after randomized writes, wipes and rollback" {
    const a = std.testing.allocator;
    var base = Database.init(a);
    defer base.deinit();
    var serial = Database.init(a);
    defer serial.deinit();
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    try memory.reset(64);
    var random = std.Random.DefaultPrng.init(0x52a4_2026);
    const rnd = random.random();
    for (0..48) |i| {
        var tx = SpeculativeDb.start(a, &memory, &base, @intCast(i), @splat(0));
        defer tx.deinit();
        const mark = try tx.create_snapshot();
        const depth = serial.snapshot_depth();
        _ = try serial.create_snapshot();
        for (0..8) |_| {
            const addr: Addr = @splat(rnd.int(u2) + @as(u8, 1));
            const slot = rnd.int(u2);
            const value = rnd.int(u2);
            if (rnd.int(u2) == 0) {
                try tx.clear_account_storage(addr);
                try serial.clear_account_storage(addr);
            } else {
                try tx.set_storage(addr, slot, value);
                try serial.set_storage(addr, slot, value);
            }
            try std.testing.expectEqual(try serial.has_storage(addr), try tx.has_storage(addr));
        }
        if (rnd.boolean()) {
            try tx.revert_to_snapshot(mark);
            serial.revert_to_depth(depth);
        } else {
            try tx.commit_snapshot(mark);
            serial.commit_to_depth(depth);
        }
        for (1..5) |n| {
            const addr: Addr = @splat(@intCast(n));
            try std.testing.expectEqual(try serial.has_storage(addr), try tx.has_storage(addr));
        }
        try std.testing.expectEqual(SpeculativeDb.Verdict.valid, try tx.validate());
        var affected = [_]u64{0};
        try tx.publish(@intCast(i), 0, null, &affected);
    }
}
