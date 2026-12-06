//! Rollback tests for `Database` over its split undo log: exact reverse-order
//! restoration across interleaved kinds of writes, nested snapshots, discarded
//! layers and transient clears, and the stability of snapshot positions.

const std = @import("std");
const testing = std.testing;
const Database = @import("database.zig").Database;
const Account = @import("database_interface_account.zig").Account;

test "Database revert undoes interleaved account, slot, transient and code writes newest first" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const a = @as([20]u8, @splat(0xA1));
    const b = @as([20]u8, @splat(0xB2));
    var account = Account.zero();
    account.balance = 1;
    try db.set_account(a, account);
    try db.set_storage(a, 1, 10);
    try db.set_storage(a, 2, 20);

    const outer = try db.create_snapshot();
    account.balance = 2;
    try db.set_account(a, account);
    try db.set_storage(a, 1, 11);
    const outer_code = try db.set_code(&[_]u8{ 0x60, 0x01 });
    try db.set_transient_storage(a, 1, 5);

    // The same account, slot and transient slot are written several times with
    // other kinds in between: each undo must find its own payload.
    const inner = try db.create_snapshot();
    try db.set_storage(a, 1, 12);
    account.balance = 3;
    try db.set_account(a, account);
    try db.set_storage(a, 3, 33);
    try db.set_transient_storage(a, 1, 6);
    const inner_code = try db.set_code(&[_]u8{ 0x60, 0x02 });
    try db.set_storage(a, 1, 13);
    try db.set_account(b, Account.zero());
    account.balance = 4;
    try db.set_account(a, account);
    try db.set_transient_storage(a, 2, 7);
    try db.delete_account(a);
    try db.set_storage(a, 2, 21);

    try db.revert_to_snapshot(inner);
    try testing.expectEqual(@as(u256, 2), (try db.get_account(a)).?.balance);
    try testing.expect(!db.account_exists(b));
    try testing.expectEqual(@as(u256, 11), try db.get_storage(a, 1));
    try testing.expectEqual(@as(u256, 20), try db.get_storage(a, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 3));
    try testing.expect(!db.storage.contains(.{ .address = a, .key = 3 }));
    try testing.expectEqual(@as(u256, 5), try db.get_transient_storage(a, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 2));
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(inner_code));
    try testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01 }, try db.get_code(outer_code));
    try testing.expectEqual(@as(usize, 1), db.snapshot_depth());
    // Exactly the outer snapshot's four records remain, with their payloads.
    try testing.expectEqual(@as(usize, 4), db.undo_log.len());
    try testing.expectEqual(@as(usize, 1), db.undo_log.accounts.items.len);
    try testing.expectEqual(@as(usize, 2), db.undo_log.slots.items.len);
    try testing.expectEqual(@as(usize, 1), db.undo_log.code.items.len);

    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u256, 1), (try db.get_account(a)).?.balance);
    try testing.expectEqual(@as(u256, 10), try db.get_storage(a, 1));
    try testing.expectEqual(@as(u256, 20), try db.get_storage(a, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 1));
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(outer_code));
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
    try testing.expectEqual(@as(usize, 0), db.undo_log.accounts.items.len);
    try testing.expectEqual(@as(usize, 0), db.undo_log.slots.items.len);
    try testing.expectEqual(@as(usize, 0), db.undo_log.code.items.len);
}

test "Database inner commit keeps every kind of write undoable by the outer revert" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const a = @as([20]u8, @splat(0xA1));
    var account = Account.zero();
    account.nonce = 1;
    try db.set_account(a, account);
    try db.set_storage(a, 1, 10);

    const outer = try db.create_snapshot();
    try db.set_storage(a, 1, 11);
    const inner = try db.create_snapshot();
    account.nonce = 2;
    try db.set_account(a, account);
    try db.set_storage(a, 1, 12);
    try db.set_storage(a, 2, 22);
    try db.set_transient_storage(a, 1, 9);
    const code = try db.set_code(&[_]u8{ 0x5f, 0x5f });
    const committed_len = db.undo_log.len();
    try db.commit_snapshot(inner);

    // Committing the inner snapshot drops no record and changes no value.
    try testing.expectEqual(committed_len, db.undo_log.len());
    try testing.expectEqual(@as(u256, 12), try db.get_storage(a, 1));
    try db.set_storage(a, 1, 13);
    account.nonce = 3;
    try db.set_account(a, account);

    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u64, 1), (try db.get_account(a)).?.nonce);
    try testing.expectEqual(@as(u256, 10), try db.get_storage(a, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 1));
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(code));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "Database discarded overlay records stay paired with live base records" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const a = @as([20]u8, @splat(0xA1));
    const b = @as([20]u8, @splat(0xB2));
    var account = Account.zero();
    account.balance = 100;
    try db.set_account(a, account);
    try db.set_storage(a, 1, 10);

    const outer = try db.create_snapshot();
    try db.set_storage(a, 1, 11);
    account.balance = 101;
    try db.set_account(a, account);
    const base_code = try db.set_code(&[_]u8{ 0x60, 0xAA });

    // Overlay writes of every kind land between the base records.
    try db.begin_ephemeral_view();
    try db.set_storage(a, 1, 500);
    try db.set_storage(b, 7, 501);
    try db.set_account(b, Account.zero());
    try db.delete_account(a);
    try db.set_transient_storage(a, 1, 502);
    const overlay_code = try db.set_code(&[_]u8{ 0x60, 0xBB });
    try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 1));
    const before_discard = db.undo_log.len();
    db.discard_ephemeral_view();

    // Discarding keeps every position: the records are dead, not removed.
    try testing.expectEqual(before_discard, db.undo_log.len());
    for (3..before_discard) |index| try testing.expect(db.undo_log.isDead(index));
    for (0..3) |index| try testing.expect(!db.undo_log.isDead(index));
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(overlay_code));
    try testing.expectEqual(@as(u256, 11), try db.get_storage(a, 1));
    try testing.expectEqual(@as(u256, 101), (try db.get_account(a)).?.balance);

    // More base records above the dead ones.
    try db.set_storage(a, 1, 12);
    try db.set_storage(a, 2, 22);
    account.balance = 102;
    try db.set_account(a, account);

    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u256, 100), (try db.get_account(a)).?.balance);
    try testing.expectEqual(@as(u256, 10), try db.get_storage(a, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 2));
    try testing.expect(!db.account_exists(b));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(b, 7));
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(base_code));
    try testing.expectEqual(@as(usize, 0), db.overlay_storage.count());
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
    try testing.expectEqual(@as(usize, 0), db.undo_log.slots.items.len);
    try testing.expectEqual(@as(usize, 0), db.undo_log.accounts.items.len);
    try testing.expectEqual(@as(usize, 0), db.undo_log.code.items.len);
}

test "Database transient clear kills only transient records and later reverts skip them" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const a = @as([20]u8, @splat(0xA1));
    try db.set_storage(a, 1, 10);
    try db.set_transient_storage(a, 1, 1);

    const outer = try db.create_snapshot();
    try db.set_transient_storage(a, 1, 2);
    try db.set_storage(a, 1, 11);
    try db.set_transient_storage(a, 2, 3);
    try db.set_storage(a, 1, 12);
    db.clear_transient_storage();
    try testing.expect(db.undo_log.isDead(0));
    try testing.expect(!db.undo_log.isDead(1));
    try testing.expect(db.undo_log.isDead(2));
    try testing.expect(!db.undo_log.isDead(3));

    // A transient write after the clear is live and undone normally.
    try db.set_transient_storage(a, 1, 4);
    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u256, 10), try db.get_storage(a, 1));
    // The cleared values do not come back.
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 2));
}

test "Database snapshot positions are stable under inner commits, reverts and discards" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const a = @as([20]u8, @splat(0xA1));

    const first = try db.create_snapshot();
    try db.set_storage(a, 1, 1);
    const second = try db.create_snapshot();
    try db.set_storage(a, 2, 2);
    try db.set_account(a, Account.zero());
    const third = try db.create_snapshot();
    try db.set_storage(a, 3, 3);
    try testing.expect(first < second and second < third);
    try testing.expectEqual(@as(usize, 0), db.snapshots.items[0].undo_len);
    try testing.expectEqual(@as(usize, 1), db.snapshots.items[1].undo_len);
    try testing.expectEqual(@as(usize, 3), db.snapshots.items[2].undo_len);

    // An ephemeral view opened and discarded on top moves no position.
    try db.begin_ephemeral_view();
    try db.set_storage(a, 9, 9);
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(usize, 1), db.snapshots.items[1].undo_len);
    try testing.expectEqual(@as(usize, 3), db.snapshots.items[2].undo_len);

    // Committing the middle snapshot keeps the others where they were.
    try db.commit_snapshot(second);
    try testing.expectEqual(@as(usize, 2), db.snapshot_depth());
    try testing.expectEqual(first, db.snapshots.items[0].id);
    try testing.expectEqual(third, db.snapshots.items[1].id);
    try testing.expectEqual(@as(usize, 3), db.snapshots.items[1].undo_len);
    try testing.expectError(Database.Error.SnapshotNotFound, db.revert_to_snapshot(second));

    try db.revert_to_snapshot(third);
    try testing.expectEqual(@as(usize, 3), db.undo_log.len());
    try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 3));
    try testing.expectEqual(@as(u256, 2), try db.get_storage(a, 2));
    try testing.expectError(Database.Error.SnapshotNotFound, db.revert_to_snapshot(third));

    // A new snapshot gets a fresh ID and the current position.
    const fourth = try db.create_snapshot();
    try testing.expect(fourth > third);
    try testing.expectEqual(@as(usize, 3), db.snapshots.items[1].undo_len);

    try db.revert_to_snapshot(first);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 2));
    try testing.expect(!db.account_exists(a));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
}

test "Database inline transient storage deduplicates undo per snapshot, spills cleanly, and isolates overlays" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const a = @as([20]u8, @splat(0xB2));

    // 1) 8 inline slots stay in inline array (no HashMap spill) and deduplicate alternating writes per snapshot.
    const snap1 = try db.create_snapshot();
    for (0..8) |i| try db.set_transient_storage(a, i, i + 10);
    try testing.expect(!db.transient_spilled);
    try testing.expectEqual(@as(u8, 8), db.transient_inline_len);
    const undo_after_insert = db.undo_log.len();
    try testing.expectEqual(@as(usize, 8), undo_after_insert);

    // Alternating overwrites across all 8 slots in the same snapshot must push ZERO extra undo records.
    for (0..4) |round| {
        for (0..8) |i| try db.set_transient_storage(a, i, (round + 1) * 100 + i);
    }
    try testing.expectEqual(undo_after_insert, db.undo_log.len());
    for (0..8) |i| try testing.expectEqual(@as(u256, 400 + i), try db.get_transient_storage(a, i));

    // 2) Ephemeral overlay reads base inline slots without mutating them, and clear hides them until discard.
    try db.begin_ephemeral_view();
    try testing.expectEqual(@as(u256, 403), try db.get_transient_storage(a, 3));
    try db.set_transient_storage(a, 3, 999);
    try testing.expectEqual(@as(u256, 999), try db.get_transient_storage(a, 3));
    db.clear_transient_storage();
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 3));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 7));
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 403), try db.get_transient_storage(a, 3));
    try testing.expectEqual(@as(u256, 407), try db.get_transient_storage(a, 7));

    // 3) 9th distinct slot spills cleanly into HashMap and still reverts across the spill boundary.
    const snap2 = try db.create_snapshot();
    try db.set_transient_storage(a, 8, 888);
    try testing.expect(db.transient_spilled);
    try testing.expectEqual(@as(u256, 888), try db.get_transient_storage(a, 8));
    try testing.expectEqual(@as(u256, 407), try db.get_transient_storage(a, 7));
    try db.revert_to_snapshot(snap2);
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, 8));
    try testing.expectEqual(@as(u256, 407), try db.get_transient_storage(a, 7));

    try db.revert_to_snapshot(snap1);
    for (0..8) |i| try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(a, i));
    db.clear_transient_storage();
    try testing.expect(!db.transient_spilled);
    try testing.expectEqual(@as(u8, 0), db.transient_inline_len);
}

test "Database spilled transient same-value TSTORE after cache miss still records undo for later overwrite" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const addr = @as([20]u8, @splat(0xC3));

    // Spill past the 8-slot inline buffer into the backing HashMap (slots 0..16).
    // Writing slots 0..16 also evicts slot 0 from the 16-entry direct-mapped cache
    // because slot 16 hashes/collides or overwrites cache buckets.
    for (0..17) |i| {
        try db.set_transient_storage(addr, i, 100 + i);
    }
    try testing.expect(db.transient_spilled);
    // Explicitly evict slot 0 from transient_cache by touching keys 1..32.
    for (1..33) |i| {
        try db.set_transient_storage(addr, i, 100 + i);
    }
    try testing.expectEqual(@as(u256, 100), try db.get_transient_storage(addr, 0));
    // Re-evict slot 0 so the next TSTORE(0, 100) misses transient_cache.
    for (1..33) |i| {
        _ = try db.get_transient_storage(addr, i);
    }

    const child_snap = try db.create_snapshot();
    // 1. Cache-missed same-value TSTORE in child snapshot: must NOT suppress undo on later overwrite.
    try db.set_transient_storage(addr, 0, 100);
    // 2. Subsequent overwrite in same child snapshot hits transient_cache and MUST record undo.
    try db.set_transient_storage(addr, 0, 999);
    try testing.expectEqual(@as(u256, 999), try db.get_transient_storage(addr, 0));

    // 3. Reverting child snapshot MUST restore original value 100 (never leave 999 behind).
    try db.revert_to_snapshot(child_snap);
    try testing.expectEqual(@as(u256, 100), try db.get_transient_storage(addr, 0));
}

test "Database overlay TSTORE(k, 0) shadows non-zero base inline and spilled transient slots" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const addr = @as([20]u8, @splat(0xD4));

    // Case A: base transient storage still inline (<= 8 slots).
    try db.set_transient_storage(addr, 5, 0xCAFE);
    try testing.expect(!db.transient_spilled);

    try db.begin_ephemeral_view();
    try testing.expectEqual(@as(u256, 0xCAFE), try db.get_transient_storage(addr, 5));
    const snap_a = try db.create_snapshot();
    try db.set_transient_storage(addr, 5, 0);
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 5));

    // Nested overwrite + revert inside overlay must restore the 0 shadow, not the base value.
    const snap_a2 = try db.create_snapshot();
    try db.set_transient_storage(addr, 5, 0xBEEF);
    try testing.expectEqual(@as(u256, 0xBEEF), try db.get_transient_storage(addr, 5));
    try db.revert_to_snapshot(snap_a2);
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 5));

    // Reverting the overlay clear restores visibility of base 0xCAFE.
    try db.revert_to_snapshot(snap_a);
    try testing.expectEqual(@as(u256, 0xCAFE), try db.get_transient_storage(addr, 5));
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 0xCAFE), try db.get_transient_storage(addr, 5));

    // Case B: base transient storage spilled (> 8 slots).
    for (0..12) |i| try db.set_transient_storage(addr, i, 500 + i);
    try testing.expect(db.transient_spilled);

    try db.begin_ephemeral_view();
    try testing.expectEqual(@as(u256, 505), try db.get_transient_storage(addr, 5));
    try db.set_transient_storage(addr, 5, 0);
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 5));
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 505), try db.get_transient_storage(addr, 5));
}
