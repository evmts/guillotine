//! Creation, repeated destruction, transfer aliases and allocation ownership.
const std = @import("std");
const evm = @import("evm");
const testing = std.testing;
const Address = @import("voltaire").Address;

fn address(i: u8) Address {
    return .{ .bytes = @splat(i) };
}

pub fn trackers(created: *evm.CreatedContracts, doomed: *evm.SelfDestruct) !void {
    var prng = std.Random.DefaultPrng.init(0x640d9653);
    const random = prng.random();
    for (0..32) |i| {
        const a = address(@intCast(i));
        try created.mark_created(a);
        try doomed.mark_for_destruction(a, address(100));
    }
    for (0..64) |_| {
        const first = created.checkpoint();
        const second = doomed.checkpoint();
        var recipients: [64]?Address = @splat(null);
        for (recipients[0..32]) |*slot| slot.* = address(100);
        for (0..128) |_| {
            const index = random.int(u6);
            const a = address(index);
            const next = address(random.int(u8));
            try created.mark_created(a);
            try doomed.mark_for_destruction(a, next);
            recipients[index] = next;
        }
        for (recipients, 0..) |recipient, i| {
            const a = address(@intCast(i));
            try testing.expectEqual(recipient != null, created.was_created_in_tx(a));
            try testing.expectEqual(recipient, doomed.get_recipient(a));
        }
        created.revert(first);
        doomed.revert(second);
        try testing.expectEqual(@as(u32, 32), created.count());
        try testing.expectEqual(@as(u32, 32), doomed.count());
        for (0..64) |i| {
            const a = address(@intCast(i));
            try testing.expectEqual(i < 32, created.was_created_in_tx(a));
            const restored: ?Address = if (i < 32) address(100) else null;
            try testing.expectEqual(restored, doomed.get_recipient(a));
        }
    }
}

test "Evm.deinit frees populated creation, destruction and replacement tables" {
    var db = evm.Database.init(testing.allocator);
    defer db.deinit();
    const block = evm.BlockInfo{
        .number = 1,
        .timestamp = 1,
        .difficulty = 0,
        .gas_limit = 30000000,
        .coinbase = address(2),
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const context = evm.TransactionContext{ .gas_limit = 1000000, .coinbase = address(2), .chain_id = 1 };
    var vm = try evm.Evm(.{}).init(testing.allocator, &db, block, context, 0, address(1));
    defer vm.deinit();
    try trackers(&vm.created_contracts, &vm.self_destruct);
}

pub fn payments(db: *evm.Database) !void {
    const sender = address(1).bytes;
    const target = address(2).bytes;
    const miner = address(3).bytes;
    const max = std.math.maxInt(u256);
    for ([_][20]u8{ target, miner }, 0..) |beneficiary, i| {
        const shared = i == 0;
        const value: u256 = 7;
        const fee: u256 = 63000;
        const tip: u256 = 42000;
        const reserved: u256 = tip + (if (shared) value else 0);
        try db.set_balance(sender, 500000);
        try db.set_nonce(sender, 0);
        try db.set_balance(target, 0);
        try db.set_balance(beneficiary, max - reserved + 1);
        try testing.expect(!try db.apply_plain_eoa_tx(sender, target, beneficiary, fee, value, 1, tip));
        try testing.expectEqual(@as(u256, 500000), try db.get_balance(sender));
        try testing.expectEqual(@as(u64, 0), try db.get_nonce(sender));
        try testing.expectEqual(max - reserved + 1, try db.get_balance(beneficiary));
        if (!shared) try testing.expectEqual(@as(u256, 0), try db.get_balance(target));
        try db.set_balance(beneficiary, max - reserved);
        try testing.expect(try db.apply_plain_eoa_tx(sender, target, beneficiary, fee, value, 1, tip));
        try testing.expectEqual(@as(u256, 500000 - fee - value), try db.get_balance(sender));
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender));
        try testing.expectEqual(@as(u256, max), try db.get_balance(beneficiary));
        if (!shared) try testing.expectEqual(value, try db.get_balance(target));
    }
}

test "plain EOA transfers reject overflowing fees before publishing any balance" {
    var db = evm.Database.init(testing.allocator);
    defer db.deinit();
    try payments(&db);
}
