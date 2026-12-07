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

fn collectSlots(db: *SpeculativeDb, allocator: Allocator, addr: Addr, slots: *std.ArrayList(u256)) Error!void {
    var base_it = db.base.storage.accountIterator(addr);
    while (base_it.next()) |slot| try slots.append(allocator, slot.key);
    if (db.base.overlay_active) {
        var ov_it = db.base.overlay_storage.accountIterator(addr);
        while (ov_it.next()) |slot| try slots.append(allocator, slot.key);
    }
    var i: u32 = 0;
    while (i < db.tx_idx) : (i += 1) {
        const key: mv.Key = .{ .storage_keys = .{ .addr = addr, .tx_idx = i } };
        if ((try db.observe(key)).value) |v| try slots.appendSlice(allocator, v.storage_keys);
    }
    for (db.overlay.writes.items) |w| {
        if (w.key == .storage and std.mem.eql(u8, &w.key.storage.addr, &addr))
            try slots.append(allocator, w.key.storage.slot);
    }
}

pub fn hasStorage(db: *SpeculativeDb, addr: Addr) Error!bool {
    if (try db.get_account(addr)) |account| {
        if (!std.mem.eql(u8, &account.storage_root, &@as(Hash, @splat(0))) and
            !std.mem.eql(u8, &account.storage_root, &@import("voltaire").EMPTY_TRIE_ROOT)) return true;
    }
    var slots: std.ArrayList(u256) = .empty;
    defer slots.deinit(db.allocator);
    try collectSlots(db, db.allocator, addr, &slots);
    for (slots.items) |slot| if (try db.get_storage(addr, slot) != 0) return true;
    return false;
}

/// Materialize the visible view only for hosts explicitly requesting a trie root.
pub fn stateRoot(db: *SpeculativeDb) Error!Hash {
    errdefer db.note(error.OutOfMemory);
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
        if (!db.scanned_accounts) try db.root_accounts.put(db.allocator, addr, {});
        if (state.account_exists(addr)) continue;
        const account = (try db.get_account(addr)) orelse continue;
        try state.set_account(addr, account);
        slots.clearRetainingCapacity();
        try collectSlots(db, db.allocator, addr, &slots);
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
