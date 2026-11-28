//! Allocation-failure tests for `Database` writes under an open snapshot: a
//! write that cannot allocate changes nothing, and a rollback never allocates.

const std = @import("std");
const testing = std.testing;
const Database = @import("database.zig").Database;
const Account = @import("database_interface_account.zig").Account;

test "Database write that runs out of memory under a snapshot changes nothing" {
    const Write = enum {
        account_new,
        account_overwrite,
        slot_new,
        slot_overwrite,
        transient_new,
        transient_overwrite,
        code_new,
    };
    const held = @as([20]u8, @splat(0x11));
    const fresh = @as([20]u8, @splat(0x22));
    const new_code = [_]u8{ 0x60, 0x07, 0x00 };
    var new_code_hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&new_code, &new_code_hash, .{});

    for ([_]bool{ false, true }) |in_view| {
        for (std.enums.values(Write)) |write| {
            var failures: usize = 0;
            var fail_offset: usize = 0;
            while (true) : (fail_offset += 1) {
                var failing = testing.FailingAllocator.init(testing.allocator, .{});
                var db = Database.init(failing.allocator());
                defer db.deinit();
                var seeded = Account.zero();
                seeded.balance = 1000;
                try db.set_account(held, seeded);
                try db.set_storage(held, 1, 10);
                if (in_view) try db.begin_ephemeral_view();
                try db.set_transient_storage(held, 1, 20);
                _ = try db.create_snapshot();

                failing.fail_index = failing.alloc_index + fail_offset;
                var changed = seeded;
                changed.balance = 2000;
                const result: Database.Error!void = switch (write) {
                    .account_new => db.set_account(fresh, changed),
                    .account_overwrite => db.set_account(held, changed),
                    .slot_new => db.set_storage(held, 2, 77),
                    .slot_overwrite => db.set_storage(held, 1, 77),
                    .transient_new => db.set_transient_storage(held, 2, 77),
                    .transient_overwrite => db.set_transient_storage(held, 1, 77),
                    .code_new => if (db.set_code(&new_code)) |_| {} else |err| err,
                };
                failing.fail_index = std.math.maxInt(usize);
                if (result) |_| break else |err| try testing.expectEqual(Database.Error.OutOfMemory, err);
                failures += 1;

                // The failed write left no trace: not in the state, not in the log.
                try testing.expectEqual(@as(?Database.Error, Database.Error.OutOfMemory), db.failure);
                try testing.expectEqual(@as(u256, 1000), (try db.get_account(held)).?.balance);
                try testing.expect(!db.account_exists(fresh));
                try testing.expectEqual(@as(u256, 10), try db.get_storage(held, 1));
                try testing.expectEqual(@as(u256, 0), try db.get_storage(held, 2));
                try testing.expectEqual(@as(u256, 20), try db.get_transient_storage(held, 1));
                try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(held, 2));
                try testing.expectError(Database.Error.CodeNotFound, db.get_code(new_code_hash));
                try testing.expectEqual(@as(usize, 1), db.snapshot_depth());
                try testing.expectEqual(@as(usize, 0), db.undo_log.len());
                try testing.expectEqual(@as(usize, 0), db.undo_log.accounts.items.len);
                try testing.expectEqual(@as(usize, 0), db.undo_log.slots.items.len);
                try testing.expectEqual(@as(usize, 0), db.undo_log.code.items.len);

                // The open snapshot still reverts, without allocating.
                failing.fail_index = failing.alloc_index;
                db.revert_to_depth(0);
                if (in_view) db.discard_ephemeral_view();
                failing.fail_index = std.math.maxInt(usize);
                try testing.expectEqual(@as(u256, 1000), (try db.get_account(held)).?.balance);
                try testing.expectEqual(@as(u256, 10), try db.get_storage(held, 1));
            }
            // Every one of these writes allocates at least its undo record.
            try testing.expect(failures >= 2);
        }
    }
}

test "Database create_snapshot that runs out of memory opens nothing" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var db = Database.init(failing.allocator());
    defer db.deinit();
    const address = @as([20]u8, @splat(0x11));
    // Fill the snapshot list to its capacity so that the next one must grow it.
    var last = try db.create_snapshot();
    while (db.snapshots.items.len < db.snapshots.capacity) last = try db.create_snapshot();
    try db.set_storage(address, 1, 10);
    const depth = db.snapshot_depth();

    failing.fail_index = failing.alloc_index;
    try testing.expectError(Database.Error.OutOfMemory, db.create_snapshot());
    try testing.expectEqual(depth, db.snapshot_depth());
    try testing.expectEqual(@as(?Database.Error, Database.Error.OutOfMemory), db.failure);
    failing.fail_index = std.math.maxInt(usize);

    // The ID the failed call would have used was not consumed.
    const next = try db.create_snapshot();
    try testing.expectEqual(last + 1, next);
    try db.set_storage(address, 1, 11);
    try db.revert_to_snapshot(next);
    try testing.expectEqual(@as(u256, 10), try db.get_storage(address, 1));
    try db.revert_to_snapshot(last);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 1));
}

test "Database delete_account that runs out of memory is fully undone by the open snapshot" {
    const held = @as([20]u8, @splat(0x11));
    for ([_]bool{ false, true }) |in_view| {
        var failures: usize = 0;
        var fail_offset: usize = 0;
        while (true) : (fail_offset += 1) {
            var failing = testing.FailingAllocator.init(testing.allocator, .{});
            var db = Database.init(failing.allocator());
            defer db.deinit();
            var seeded = Account.zero();
            seeded.nonce = 9;
            try db.set_account(held, seeded);
            for (1..6) |slot| try db.set_storage(held, slot, slot * 10);
            if (in_view) try db.begin_ephemeral_view();
            _ = try db.create_snapshot();

            failing.fail_index = failing.alloc_index + fail_offset;
            const result = db.delete_account(held);
            // The rollback runs with every allocation failing.
            failing.fail_index = failing.alloc_index;
            const succeeded = if (result) |_| true else |err| blk: {
                try testing.expectEqual(Database.Error.OutOfMemory, err);
                break :blk false;
            };
            db.revert_to_depth(0);
            failing.fail_index = std.math.maxInt(usize);

            try testing.expectEqual(@as(u64, 9), (try db.get_account(held)).?.nonce);
            for (1..6) |slot| try testing.expectEqual(@as(u256, slot * 10), try db.get_storage(held, slot));
            try testing.expect(try db.has_storage(held));
            try testing.expectEqual(@as(usize, 0), db.undo_log.len());
            try testing.expectEqual(@as(usize, 0), db.undo_log.slots.items.len);
            if (succeeded) break;
            failures += 1;
        }
        try testing.expect(failures >= 2);
    }
}

test "Database survives an allocation failure at every allocation of a long write sequence" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var db = Database.init(failing.allocator());
    defer db.deinit();
    var prng = std.Random.DefaultPrng.init(0x6f6f6d21);
    const random = prng.random();

    const accounts = 5;
    const slots = 40;
    var nonces: [accounts]?u64 = @splat(null);
    var storage: [accounts][slots]u256 = @splat(@splat(0));
    var transient: [accounts][slots]u256 = @splat(@splat(0));
    // Seed state that the final revert must restore.
    for (0..accounts) |index| {
        const address = @as([20]u8, @splat(@intCast(index + 1)));
        var account = Account.zero();
        account.nonce = index + 1;
        try db.set_account(address, account);
        nonces[index] = index + 1;
        try db.set_storage(address, index, index + 100);
        storage[index][index] = index + 100;
    }
    const seed_nonces = nonces;
    const seed_storage = storage;

    _ = try db.create_snapshot();
    var failed_writes: usize = 0;
    for (0..3000) |step| {
        const index = random.uintLessThan(usize, accounts);
        const slot = random.uintLessThan(usize, slots);
        const address = @as([20]u8, @splat(@intCast(index + 1)));
        const value: u256 = if (random.boolean()) 0 else (@as(u256, step) << 130) | step;
        const kind = random.uintLessThan(u8, 5);
        failing.fail_index = std.math.maxInt(usize);
        if (step % 500 == 499) _ = try db.create_snapshot();

        // First attempt: the next allocation fails. A write that allocates must
        // fail and change nothing; the retry then runs with memory available.
        for (0..2) |attempt| {
            failing.fail_index = if (attempt == 0) failing.alloc_index else std.math.maxInt(usize);
            const log_len = db.undo_log.len();
            var account = Account.zero();
            account.nonce = step + 10;
            var code: [8]u8 = undefined;
            std.mem.writeInt(u64, &code, step, .little);
            const result: Database.Error!void = switch (kind) {
                0 => db.set_account(address, account),
                1 => db.set_storage(address, slot, value),
                2 => db.set_transient_storage(address, slot, value),
                3 => if (db.set_code(&code)) |_| {} else |err| err,
                else => db.set_storage(address, slot, value +% 1),
            };
            if (result) |_| {
                switch (kind) {
                    0 => nonces[index] = step + 10,
                    1 => storage[index][slot] = value,
                    2 => transient[index][slot] = value,
                    3 => {},
                    else => storage[index][slot] = value +% 1,
                }
                break;
            } else |err| {
                try testing.expectEqual(Database.Error.OutOfMemory, err);
                try testing.expectEqual(@as(usize, 0), attempt);
                try testing.expectEqual(log_len, db.undo_log.len());
                failed_writes += 1;
            }
            const seen = try db.get_account(address);
            try testing.expectEqual(nonces[index], if (seen) |found| @as(?u64, found.nonce) else null);
            try testing.expectEqual(storage[index][slot], try db.get_storage(address, slot));
            try testing.expectEqual(transient[index][slot], try db.get_transient_storage(address, slot));
        }
    }
    // Growth of the order stream, of each payload array and of each map failed
    // at least once along the way.
    try testing.expect(failed_writes >= 20);
    for (0..accounts) |index| {
        const address = @as([20]u8, @splat(@intCast(index + 1)));
        for (0..slots) |slot| {
            try testing.expectEqual(storage[index][slot], try db.get_storage(address, slot));
            try testing.expectEqual(transient[index][slot], try db.get_transient_storage(address, slot));
        }
    }

    // The whole sequence rolls back with every allocation failing.
    failing.fail_index = failing.alloc_index;
    const allocations = failing.allocations;
    db.revert_to_depth(0);
    try testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);
    for (0..accounts) |index| {
        const address = @as([20]u8, @splat(@intCast(index + 1)));
        try testing.expectEqual(seed_nonces[index], (try db.get_account(address)).?.nonce);
        for (0..slots) |slot| {
            try testing.expectEqual(seed_storage[index][slot], try db.get_storage(address, slot));
            try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(address, slot));
        }
    }
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
}

test "Database scenario leaks nothing and stays consistent under checkAllAllocationFailures" {
    const Scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var db = Database.init(allocator);
            defer db.deinit();
            const a = @as([20]u8, @splat(0xA1));
            var account = Account.zero();
            account.balance = 5;
            try db.set_account(a, account);
            try db.set_storage(a, 1, 10);
            const outer = try db.create_snapshot();
            try db.set_storage(a, 1, 11);
            try db.set_storage(a, 2, 12);
            const inner = try db.create_snapshot();
            account.balance = 6;
            try db.set_account(a, account);
            try db.set_transient_storage(a, 1, 13);
            _ = try db.set_code(&[_]u8{ 0x60, 0x09 });
            try db.begin_ephemeral_view();
            try db.set_storage(a, 1, 99);
            try db.delete_account(a);
            db.discard_ephemeral_view();
            try db.commit_snapshot(inner);
            try db.delete_account(a);
            try db.revert_to_snapshot(outer);
            try testing.expectEqual(@as(u256, 5), (try db.get_account(a)).?.balance);
            try testing.expectEqual(@as(u256, 10), try db.get_storage(a, 1));
            try testing.expectEqual(@as(u256, 0), try db.get_storage(a, 2));
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Scenario.run, .{});
}
