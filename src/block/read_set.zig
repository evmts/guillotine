//! Read-set validation and no-op write detection for one Block-STM incarnation.
//! A read stays valid when the value now visible equals the value observed,
//! even when another incarnation of the writer published it again.
const std = @import("std");
const mv = @import("mv_memory.zig");
const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
const Account = @import("../storage/database.zig").Account;

/// `pending` names a lower transaction that is executing again. Its publication
/// triggers another validation of every transaction that read its keys.
pub const Verdict = union(enum) { valid, invalid, pending: u32 };

pub fn validate(db: *SpeculativeDb) !Verdict {
    if (db.scanned_accounts and
        !try db.memory.accountsUnchanged(db.allocator, db.tx_idx, &db.root_accounts)) return .invalid;
    var verdict: Verdict = .valid;
    var reads = db.reads.iterator();
    while (reads.next()) |r| switch (check(db, r.key_ptr.*, r.value_ptr.*)) {
        .valid => {},
        .pending => |writer| verdict = .{ .pending = writer },
        .invalid => return .invalid,
    };
    if (db.tx_idx / 64 < db.memory.stride) {
        if (db.coinbase_reward_since < db.tx_idx) {
            const start = db.coinbase_reward_since;
            var word_idx: usize = start / 64;
            const end_word: usize = (db.tx_idx - 1) / 64;
            while (word_idx <= end_word) : (word_idx += 1) {
                var bits = db.memory.reward_writers[word_idx].load(.seq_cst);
                if (word_idx == start / 64) {
                    bits &= (~@as(u64, 0)) << @intCast(start % 64);
                }
                if (word_idx == end_word and (db.tx_idx % 64) != 0) {
                    bits &= (@as(u64, 1) << @intCast(db.tx_idx % 64)) - 1;
                }
                while (bits != 0) {
                    const bit: u6 = @intCast(@ctz(bits));
                    bits &= bits - 1;
                    const i: u32 = @intCast(word_idx * 64 + bit);
                    const key: mv.Key = .{ .reward = i };
                    if (db.reads.contains(key)) continue;
                    switch (db.memory.read(key, db.tx_idx)) {
                        .base => {},
                        .estimate => |version| verdict = .{ .pending = version.tx_idx },
                        .value => |item| if (item.value.reward != 0) return .invalid,
                    }
                }
            }
        }
        if (db.scanned_storage_addrs.count() > 0 and db.tx_idx > 0) {
            const end_word: usize = (db.tx_idx - 1) / 64;
            var addr_it = db.scanned_storage_addrs.keyIterator();
            while (addr_it.next()) |addr_ptr| {
                var word_idx: usize = 0;
                while (word_idx <= end_word) : (word_idx += 1) {
                    var bits = db.memory.storage_key_writers[word_idx].load(.seq_cst);
                    if (word_idx == end_word and (db.tx_idx % 64) != 0) {
                        bits &= (@as(u64, 1) << @intCast(db.tx_idx % 64)) - 1;
                    }
                    while (bits != 0) {
                        const bit: u6 = @intCast(@ctz(bits));
                        bits &= bits - 1;
                        const i: u32 = @intCast(word_idx * 64 + bit);
                        const key: mv.Key = .{ .storage_keys = .{ .addr = addr_ptr.*, .tx_idx = i } };
                        if (db.reads.contains(key)) continue;
                        switch (db.memory.read(key, db.tx_idx)) {
                            .base => {},
                            .estimate => |version| verdict = .{ .pending = version.tx_idx },
                            .value => return .invalid,
                        }
                    }
                }
            }
        }
    }
    return verdict;
}

fn check(db: *SpeculativeDb, key: mv.Key, seen: SpeculativeDb.Observed) Verdict {
    const now: ?mv.Value = switch (db.memory.readHashed(key, seen.hash, db.tx_idx)) {
        .estimate => |version| return .{ .pending = version.tx_idx },
        .base => if (seen.origin == null) return .valid else null,
        .value => |item| value: {
            if (seen.origin) |origin| if (std.meta.eql(origin, item.version)) return .valid;
            break :value item.value;
        },
    };
    return if (same(db, key, seen.value, now)) .valid else .invalid;
}

/// Compare two visible values of `key`. Null is the block's pre-state.
/// Keys whose meaning depends on the writer's index compare unequal.
fn same(db: *const SpeculativeDb, key: mv.Key, before: ?mv.Value, after: ?mv.Value) bool {
    switch (key) {
        .account => |addr| {
            // An account write to the beneficiary absorbs the tips below it, so
            // the writer's index decides which tips a reader still adds.
            if (std.mem.eql(u8, &addr, &db.coinbase)) return false;
            const old: ?Account = if (before) |v| v.account else db.baseAccount(addr);
            const new: ?Account = if (after) |v| v.account else db.baseAccount(addr);
            return std.meta.eql(old, new);
        },
        .storage => |slot| {
            if (!unwiped(db, slot.addr)) return false;
            const old = if (before) |v| v.storage else db.baseStorage(slot.addr, slot.slot);
            const new = if (after) |v| v.storage else db.baseStorage(slot.addr, slot.slot);
            return old == new;
        },
        .reward => return (if (before) |v| v.reward else 0) == (if (after) |v| v.reward else 0),
        .designator => {
            const old = (before orelse return false).designator;
            const new = (after orelse return false).designator;
            return std.mem.eql(u8, &old, &new);
        },
        .code, .cleared, .storage_keys => return false,
    }
}

/// A slot read orders its writer against the last storage wipe of the account.
/// Only a read that saw no wipe is independent of the writer's index.
fn unwiped(db: *const SpeculativeDb, addr: [20]u8) bool {
    const wipe = db.reads.get(.{ .cleared = addr }) orelse return false;
    return wipe.origin == null;
}

/// Mark the final writes that store exactly the value this incarnation read.
/// Validation of that read proves the write changes nothing.
pub fn markQuiet(db: *SpeculativeDb) void {
    for (db.overlay.writes.items) |*w| {
        if (w.stale or (w.key != .account and w.key != .storage)) continue;
        const seen = db.reads.getAdapted(w.key, mv.Hashed{ .hash_value = w.hash }) orelse continue;
        w.quiet = switch (w.key) {
            .account => |addr| !std.mem.eql(u8, &addr, &db.coinbase) and
                db.overlay.wipe(addr) == null and
                std.meta.eql(w.value.account, if (seen.value) |v| v.account else db.baseAccount(addr)),
            .storage => |slot| unwiped(db, slot.addr) and
                db.overlay.wipe(slot.addr) == null and
                w.value.storage == (if (seen.value) |v| v.storage else db.baseStorage(slot.addr, slot.slot)),
            else => false,
        };
    }
}

test "Block-STM validation compares values, waits on estimates and orders wipes and tips by version" {
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    const addr: [20]u8 = @splat(0x21);
    const cb: [20]u8 = @splat(0x99);
    var base = Database.init(a);
    defer base.deinit();
    try base.set_storage(addr, 1, 5);
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    const slot = mv.Key{ .storage = .{ .addr = addr, .slot = 1 } };
    const first = mv.Version{ .tx_idx = 0, .incarnation = 0 };
    const again = mv.Version{ .tx_idx = 0, .incarnation = 1 };
    try memory.put(slot, first, .{ .storage = 8 });
    try memory.put(.{ .reward = 0 }, first, .{ .reward = 3 });

    var reader = SpeculativeDb.start(a, &memory, &base, 2, cb);
    defer reader.deinit();
    try std.testing.expectEqual(8, try reader.get_storage(addr, 1));
    try std.testing.expectEqual(3, try reader.get_balance(cb));
    try std.testing.expectEqual(Verdict.valid, try validate(&reader));

    // The writer runs again: its values are estimates until it publishes.
    memory.estimate(slot, first);
    try std.testing.expectEqual(Verdict{ .pending = 0 }, try validate(&reader));
    try memory.put(slot, again, .{ .storage = 8 });
    try std.testing.expectEqual(Verdict.valid, try validate(&reader));
    memory.remove(.{ .reward = 0 }, first);
    try std.testing.expectEqual(Verdict.invalid, try validate(&reader));
    try memory.put(.{ .reward = 0 }, again, .{ .reward = 3 });
    try std.testing.expectEqual(Verdict.valid, try validate(&reader));

    // Withdrawing the write exposes the base value, which differs.
    memory.remove(slot, again);
    try std.testing.expectEqual(Verdict.invalid, try validate(&reader));
    try memory.put(slot, .{ .tx_idx = 1, .incarnation = 0 }, .{ .storage = 8 });
    try std.testing.expectEqual(Verdict.valid, try validate(&reader));

    // A wipe below the reader makes the slot's meaning depend on writer order.
    try memory.put(.{ .cleared = addr }, .{ .tx_idx = 1, .incarnation = 0 }, .{ .cleared = {} });
    try std.testing.expectEqual(Verdict.invalid, try validate(&reader));

    // An account write to the beneficiary absorbs lower tips: never by value.
    var tipped = SpeculativeDb.start(a, &memory, &base, 3, cb);
    defer tipped.deinit();
    const account = mv.Key{ .account = cb };
    try memory.put(account, first, .{ .account = Account.zero() });
    _ = try tipped.get_account(cb);
    memory.remove(account, first);
    try memory.put(account, .{ .tx_idx = 1, .incarnation = 0 }, .{ .account = Account.zero() });
    try std.testing.expectEqual(Verdict.invalid, try validate(&tipped));
}

test "Block-STM alarm stops an incarnation whose read a lower publication replaced" {
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    const addr: [20]u8 = @splat(0x22);
    var base = Database.init(a);
    defer base.deinit();
    var memory = mv.MVMemory.init(a);
    defer memory.deinit();
    const slot = mv.Key{ .storage = .{ .addr = addr, .slot = 1 } };
    const writer = mv.Version{ .tx_idx = 1, .incarnation = 0 };
    var alarm: std.atomic.Value(u64) = .init(0);

    var stale = SpeculativeDb.start(a, &memory, &base, 5, @splat(0));
    defer stale.deinit();
    stale.alarm = &alarm;
    try std.testing.expectEqual(0, try stale.get_storage(addr, 1));
    try memory.put(slot, writer, .{ .storage = 4 });
    try std.testing.expectEqual(0, try stale.get_storage(addr, 2));
    alarm.store(1 << 5, .seq_cst);
    try std.testing.expectError(error.DatabaseCorrupted, stale.get_storage(addr, 3));
    try std.testing.expectEqual(error.Stale, stale.failure.?);
    try std.testing.expectEqual(0, alarm.load(.seq_cst));
    // A failed incarnation reads nothing more, cached or not.
    try std.testing.expectError(error.DatabaseCorrupted, stale.get_storage(addr, 4));

    var blocked = SpeculativeDb.start(a, &memory, &base, 5, @splat(0));
    defer blocked.deinit();
    blocked.alarm = &alarm;
    try std.testing.expectEqual(4, try blocked.get_storage(addr, 1));
    memory.estimate(slot, writer);
    alarm.store(1 << 5, .seq_cst);
    try std.testing.expectError(error.DatabaseCorrupted, blocked.get_storage(addr, 2));
    try std.testing.expectEqual(error.Dependency, blocked.failure.?);
    try std.testing.expectEqual(1, blocked.dependency.?);
}
