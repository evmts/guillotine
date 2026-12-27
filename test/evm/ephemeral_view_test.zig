//! Regressions for #844, #848 and #849. The second address forces the
//! single-account overlay to spill while the base cache is already hot.
const std = @import("std");
const testing = std.testing;
const Database = @import("evm").Database;

fn expectAccount(db: *Database, address: [20]u8, exists: bool, amount: u256, nonce: u64) !void {
    try testing.expectEqual(exists, db.account_exists(address));
    try testing.expectEqual(amount, try db.get_balance(address));
    try testing.expectEqual(nonce, try db.get_nonce(address));
}

test "ephemeral deletion, spill, recreation and nested discard keep account views coherent" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const base: [20]u8 = @splat(0x45);
    const absent: [20]u8 = @splat(0xa1);
    try db.set_balance(base, 41);
    try db.set_nonce(base, 17);
    for (0..32) |i| {
        const amount = std.math.maxInt(u256) - @as(u256, i);
        const nonce = std.math.maxInt(u64) - @as(u64, i);
        try expectAccount(&db, base, true, 41, 17);
        try expectAccount(&db, absent, false, 0, 0);
        try db.begin_ephemeral_view();
        try db.delete_account(base);
        try expectAccount(&db, base, false, 0, 0);
        try db.set_balance(absent, amount);
        try db.set_nonce(absent, nonce);
        try expectAccount(&db, base, false, 0, 0);
        try expectAccount(&db, absent, true, amount, nonce);

        try db.begin_ephemeral_view();
        try db.set_nonce(base, nonce);
        try db.delete_account(absent);
        try expectAccount(&db, base, true, 0, nonce);
        try expectAccount(&db, absent, false, 0, 0);
        db.discard_ephemeral_view();
        try expectAccount(&db, base, false, 0, 0);
        try expectAccount(&db, absent, true, amount, nonce);
        db.discard_ephemeral_view();
        try testing.expect(db.overlayIsClean());
        try expectAccount(&db, base, true, 41, 17);
        try expectAccount(&db, absent, false, 0, 0);
    }
}

test "discarding a populated code overlay frees its entries while retaining base code" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const permanent = [_]u8{ 0x60, 0xff, 0x00 };
    const original = try db.set_code(&permanent);
    var hashes: [64][32]u8 = undefined;
    for (0..4) |_| {
        try db.begin_ephemeral_view();
        for (&hashes, 0..) |*hash, i| {
            const bytes = [_]u8{ 0x60, @intCast(i), 0x00 };
            hash.* = try db.set_code(&bytes);
            try testing.expectEqualSlices(u8, &bytes, try db.get_code(hash.*));
        }
        db.discard_ephemeral_view();
        for (hashes) |hash| try testing.expectError(error.CodeNotFound, db.get_code(hash));
        try testing.expectEqualSlices(u8, &permanent, try db.get_code(original));
    }
}
