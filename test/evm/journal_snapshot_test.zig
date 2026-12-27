//! #841. Exercise the production snapshot width and just the last 16 usable
//! identifiers. Keep a separate append log for the reference rollback.
const std = @import("std");
const testing = std.testing;
const evm = @import("evm");
const Address = @import("voltaire").Address;
const Journal = evm.Evm(.{}).Journal;
const end = std.math.maxInt(u64);

pub fn exercise(allocator: std.mem.Allocator) !void {
    var journal = Journal.initEmpty(allocator);
    defer journal.deinit();
    const address = Address{ .bytes = @splat(0xb5) };
    var prng = std.Random.DefaultPrng.init(0x085905fa);
    const random = prng.random();
    const Event = struct { id: u64, slot: u8, value: u256 };
    var events: [128]Event = undefined;
    for (0..96) |round| {
        journal.clear();
        try testing.expectEqual(@as(u64, 0), try journal.create_snapshot());
        try testing.expectEqual(@as(usize, 0), journal.originalStorageCount());
        journal.next_snapshot_id = end - 16;
        var ids: [16]u64 = undefined;
        for (&ids, 0..) |*id, i| {
            id.* = try journal.create_snapshot();
            try testing.expectEqual(@as(u64, end - 16) + i, id.*);
        }
        const width: u8 = switch (round % 4) {
            0 => 1,
            1 => 8,
            2 => 9,
            else => 32,
        };
        for (&events, 0..) |*event, i| {
            // Sorted IDs exercise tail truncation, interleaved IDs force a
            // filter and rebuild. Every slot is touched at least once.
            const id = if (round % 8 < 4) ids[i / 8] else ids[random.int(u4)];
            const slot: u8 = if (i < width) @intCast(i) else random.uintLessThan(u8, width);
            event.* = .{ .id = id, .slot = slot, .value = random.int(u256) };
            try journal.record_storage_change(id, address, slot, event.value);
        }

        for (0..17) |offset| {
            const threshold: u64 = end - @as(u64, offset);
            journal.revert_to_snapshot(threshold);
            try testing.expectError(error.SnapshotIdExhausted, journal.create_snapshot());
            try testing.expectEqual(@as(u64, end), journal.next_snapshot_id);
            var first: [32]?u256 = @splat(null);
            var count: usize = 0;
            var distinct: usize = 0;
            var highest: u64 = 0;
            for (events) |event| {
                if (event.id >= threshold) continue;
                if (first[event.slot] == null) {
                    first[event.slot] = event.value;
                    distinct += 1;
                }
                highest = @max(highest, event.id);
                try testing.expect(count < journal.entry_count());
                try testing.expectEqual(event.id, journal.entries.items[count].snapshot_id);
                try testing.expectEqual(highest, journal.prefix_max.items[count]);
                count += 1;
            }
            try testing.expectEqual(count, journal.entry_count());
            try testing.expectEqual(distinct, journal.originalStorageCount());
            for (first, 0..) |value, key| {
                try testing.expectEqual(value, journal.get_original_storage(address, key));
            }
        }
    }
}

test "journal exhaustion never recycles an ID while reverting original storage" {
    try exercise(testing.allocator);
}

test "a pre-funded frame cannot hide journal exhaustion as an ordinary halt" {
    var db = evm.Database.init(testing.allocator);
    defer db.deinit();
    const caller = Address{ .bytes = @splat(1) };
    const owner = Address{ .bytes = @splat(2) };
    const block = evm.BlockInfo{
        .number = 1,
        .timestamp = 1,
        .difficulty = 0,
        .gas_limit = 30000000,
        .coinbase = caller,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const context = evm.TransactionContext{ .gas_limit = 1000000, .coinbase = caller, .chain_id = 1 };
    var vm = try evm.Evm(.{}).init(testing.allocator, &db, block, context, 0, caller);
    defer vm.deinit();
    vm.journal.next_snapshot_id = end;
    const code = [_]u8{ 0x60, 1, 0x60, 0, 0x55, 0 };
    const result = vm.executePreFundedFrame(&code, &.{}, 100000, owner, caller, 0, false, 7);
    try testing.expect(!result.success);
    try testing.expectEqual(@as(u64, 0), result.gas_left);
    try testing.expectEqual(@as(?anyerror, error.SnapshotIdExhausted), vm.host_failure);
    try testing.expectEqual(@as(u64, end), vm.journal.next_snapshot_id);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try testing.expectEqual(@as(u256, 0), try db.get_storage(owner.bytes, 0));
    try testing.expectEqual(@as(u11, 0), vm.depth);
}
