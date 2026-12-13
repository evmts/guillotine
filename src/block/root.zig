//! Public exports and test root for deterministic Block-STM parallel execution.
pub const mv_memory = @import("mv_memory.zig");
pub const MVMemory = mv_memory.MVMemory;
pub const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
pub const ParallelExecutor = @import("parallel_executor.zig").ParallelExecutor;
pub const WorkerPool = @import("worker_pool.zig").WorkerPool;
pub const Work = @import("scheduler.zig").Work;

test {
    _ = @import("mv_memory.zig");
    _ = @import("speculative_db.zig");
    _ = @import("parallel_executor.zig");
    _ = @import("worker_pool.zig");
    _ = @import("scheduler.zig");
    _ = @import("read_set.zig");
    _ = @import("settle.zig");
    _ = @import("publication.zig");
}

test "Block-STM EVM block matches serial receipts and post-state for 1, 2, 4 and 8 workers" {
    const std = @import("std");
    const primitives = @import("voltaire");
    const Address = primitives.Address.Address;
    const Evm = @import("../evm.zig").Evm;
    const Database = @import("../storage/database.zig").Database;
    const Account = @import("../storage/database_interface_account.zig").Account;
    const Serial = Evm(.{ .eips = .{ .hardfork = .OSAKA }, .track_state_dump = false });
    const Worker = Evm(.{ .eips = .{ .hardfork = .OSAKA }, .track_state_dump = false, .DatabaseType = SpeculativeDb });
    const Tx = struct {
        sender: Address,
        to: ?Address,
        value: u256 = 0,
        input: []const u8 = &.{},
        signed: bool = false,
    };
    const coinbase = Address{ .bytes = @splat(0xc0) };
    const alice = Address{ .bytes = @splat(0xa1) };
    const bob = Address{ .bytes = @splat(0xb2) };
    const carol = Address{ .bytes = @splat(0xc3) };
    const empty = Address{ .bytes = @splat(0xe0) };
    const deployer = Address{ .bytes = @splat(0xd1) };
    const factory = Address{ .bytes = @splat(0xf2) };
    const outer = Address{ .bytes = @splat(0xf1) };
    const destruct = Address{ .bytes = @splat(0x5d) };
    const journal = Address{ .bytes = @splat(0x37) };
    const delegate = Address{ .bytes = @splat(0xd7) };
    const gas = 300_000;
    const price = 2;
    const allocator = std.testing.allocator;
    // Both deployments return runtime code which stores 42 in slot zero.
    const runtime = [_]u8{ 0x60, 0x2a, 0x5f, 0x55, 0x00 };
    const initcode = [_]u8{ 0x60, 0x05, 0x60, 0x0a, 0x5f, 0x39, 0x60, 0x05, 0x5f, 0xf3 } ++ runtime;
    // Copy the embedded initcode, CREATE2 with salt 1, then STOP.
    const factorycode = [_]u8{ 0x60, initcode.len, 0x60, 0x0f, 0x5f, 0x39, 0x60, 0x01, 0x60, initcode.len, 0x5f, 0x5f, 0xf5, 0x50, 0x00 } ++ initcode;
    // Commit an outer write, call the reverting branch with one calldata byte,
    // and store the inner call's success bit in a second slot.
    const nested = [_]u8{ 0x60, 0x07, 0x5f, 0x55, 0x60, 0x01, 0x5f, 0x53, 0x5f, 0x5f, 0x60, 0x01, 0x5f, 0x5f, 0x73 } ++
        journal.bytes ++ [_]u8{ 0x62, 0x01, 0x86, 0xa0, 0xf1, 0x60, 0x01, 0x55, 0x00 };
    const payout = [_]u8{0x73} ++ alice.bytes ++ [_]u8{0xff};
    const created = try primitives.Address.calculateCreateAddress(allocator, deployer, 0);
    const salted = try primitives.Address.calculateCreate2Address(allocator, factory, 1, &initcode);
    var signed = try primitives.Authorization.createAuthorization(allocator, 1, delegate, 0, @splat(0x42));
    signed.v -= 27;
    const tuples = [_]primitives.Authorization.Authorization{signed};
    const authority = try signed.authority();
    const txs = [_]Tx{
        .{ .sender = alice, .to = bob, .value = 1_000_000 },
        .{ .sender = carol, .to = deployer, .value = 1 },
        .{ .sender = bob, .to = alice, .value = 13 },
        .{ .sender = deployer, .to = null, .input = &initcode },
        .{ .sender = alice, .to = created },
        .{ .sender = carol, .to = factory },
        .{ .sender = alice, .to = salted },
        .{ .sender = carol, .to = journal, .input = &.{1} },
        .{ .sender = alice, .to = journal },
        .{ .sender = carol, .to = empty, .signed = true },
        .{ .sender = alice, .to = authority },
        .{ .sender = carol, .to = coinbase },
        .{ .sender = alice, .to = alice, .value = 123 },
        .{ .sender = carol, .to = destruct, .value = 31 },
        .{ .sender = alice, .to = outer },
    };
    const Context = struct {
        txs: []const Tx,
        auth: []const primitives.Authorization.Authorization,

        pub fn initWorker(_: *@This(), alloc: std.mem.Allocator, db: *SpeculativeDb, _: usize) !Worker {
            return Worker.init(
                alloc,
                db,
                .{
                    .number = 1,
                    .timestamp = 0,
                    .difficulty = 0,
                    .gas_limit = 30_000_000,
                    .coinbase = coinbase,
                    .base_fee = 0,
                    .prev_randao = @splat(0),
                },
                .{ .gas_limit = gas, .coinbase = coinbase, .chain_id = 1 },
                price,
                alice,
            );
        }

        pub fn execute(self: *@This(), vm: anytype, _: anytype, idx: u32) !ParallelExecutor.Receipt {
            const tx = self.txs[idx];
            vm.origin = tx.sender;
            vm.context.authorization_list = if (tx.signed) self.auth else &.{};
            vm.context.is_set_code_transaction = tx.signed;
            var result = if (tx.to) |to| vm.call(.{ .call = .{
                .caller = tx.sender,
                .to = to,
                .value = tx.value,
                .input = tx.input,
                .gas = gas,
            } }) else vm.call(.{ .create = .{
                .caller = tx.sender,
                .value = tx.value,
                .init_code = tx.input,
                .gas = gas,
            } });
            defer result.deinit(vm.allocator);
            if (vm.host_failure) |err| return err;
            if (result.error_info != null) return error.InvalidTestTransaction;
            return .{ .success = result.success, .gas_used = gas - result.gas_left };
        }
    };
    var context: Context = .{ .txs = &txs, .auth = &tuples };
    var expected: [txs.len]ParallelExecutor.Receipt = undefined;
    var oracle = Database.init(allocator);
    defer oracle.deinit();
    for ([_]usize{ 0, 1, 2, 4, 8 }) |threads| {
        var parallel = Database.init(allocator);
        defer parallel.deinit();
        const db = if (threads == 0) &oracle else &parallel;
        for ([_]Address{ alice, carol, deployer }) |sender| try db.set_balance(sender.bytes, 100_000_000);
        try db.set_account(empty.bytes, Account.zero());
        for ([_]struct { Address, []const u8 }{
            .{ factory, &factorycode },
            .{ destruct, &payout },
            .{ outer, &nested },
            .{ delegate, &runtime },
            .{ coinbase, &.{ 0x41, 0x31, 0x5f, 0x55, 0x00 } }, // SSTORE(0, BALANCE(COINBASE))
            // Nonempty calldata writes 9 and reverts. Empty calldata writes 8 and commits.
            .{ journal, &.{ 0x36, 0x15, 0x60, 0x0c, 0x57, 0x60, 0x09, 0x5f, 0x55, 0x5f, 0x5f, 0xfd, 0x5b, 0x60, 0x08, 0x5f, 0x55, 0x00 } },
        }) |contract| {
            var account = Account.zero();
            account.nonce = 1;
            account.code_hash = try db.set_code(contract[1]);
            try db.set_account(contract[0].bytes, account);
        }
        if (threads == 0) {
            var vm = try Serial.init(
                allocator,
                db,
                .{
                    .number = 1,
                    .timestamp = 0,
                    .difficulty = 0,
                    .gas_limit = 30_000_000,
                    .coinbase = coinbase,
                    .base_fee = 0,
                    .prev_randao = @splat(0),
                },
                .{ .gas_limit = gas, .coinbase = coinbase, .chain_id = 1 },
                price,
                alice,
            );
            defer vm.deinit();
            for (&expected, 0..) |*receipt, idx| {
                receipt.* = try context.execute(&vm, db, @intCast(idx));
                try std.testing.expectEqual(idx != 7, receipt.success);
            }
            for ([_]Address{ created, salted, authority }) |contract| {
                try std.testing.expectEqual(@as(u256, 42), try db.get_storage(contract.bytes, 0));
            }
            try std.testing.expectEqual(delegate, (try db.get_account(authority.bytes)).?.delegated_address.?);
            try std.testing.expectEqual(@as(u256, 0), try db.get_balance(destruct.bytes));
            try std.testing.expectEqualSlices(u8, &payout, try db.get_code_by_address(destruct.bytes));
            try std.testing.expectEqual(@as(u256, 7), try db.get_storage(outer.bytes, 0));
            try std.testing.expectEqual(@as(u256, 0), try db.get_storage(outer.bytes, 1));
            try std.testing.expectEqual(@as(u256, 8), try db.get_storage(journal.bytes, 0));
            try std.testing.expect(!db.account_exists(empty.bytes));
            var tipped: u256 = 0;
            for (expected[0..11]) |receipt| tipped += receipt.gas_used * price;
            try std.testing.expectEqual(tipped, try db.get_storage(coinbase.bytes, 0));
            continue;
        }
        var receipts: [txs.len]ParallelExecutor.Receipt = undefined;
        _ = try ParallelExecutor.run(allocator, std.testing.io, threads, db, coinbase.bytes, &receipts, &context);
        try std.testing.expectEqualSlices(ParallelExecutor.Receipt, &expected, &receipts);
        try std.testing.expectEqual(try oracle.get_state_root(), try db.get_state_root());
        try std.testing.expectEqual(oracle.accounts.count(), db.accounts.count());
        var accounts = oracle.accounts.iterator();
        while (accounts.next()) |entry| {
            try std.testing.expectEqual(
                entry.value_ptr.*,
                (try db.get_account(entry.key_ptr.*)) orelse return error.MissingAccount,
            );
        }
        try std.testing.expectEqual(oracle.storage.count(), db.storage.count());
        var slots = oracle.storage.iterator();
        while (slots.next()) |entry| {
            try std.testing.expectEqual(
                entry.value_ptr.*,
                db.storage.get(entry.key_ptr.*) orelse return error.MissingSlot,
            );
        }
        try std.testing.expectEqual(oracle.code_storage.count(), db.code_storage.count());
        var codes = oracle.code_storage.iterator();
        while (codes.next()) |entry| try std.testing.expectEqualSlices(
            u8,
            entry.value_ptr.*,
            try db.get_code(entry.key_ptr.*),
        );
    }
}

test "Block-STM reexecution withdraws a stale conditional write" {
    const std = @import("std");
    const Database = @import("../storage/database.zig").Database;
    const Context = struct {
        read: std.Io.Event = .unset,
        scan: bool,
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };

        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }

        pub fn execute(self: *@This(), _: *Worker, db: *SpeculativeDb, idx: u32) !ParallelExecutor.Receipt {
            const addr: [20]u8 = @splat(0xa1);
            switch (idx) {
                0 => {
                    // Force the second transaction's initial read to see base state.
                    try self.read.waitTimeout(
                        std.testing.io,
                        .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
                    );
                    try db.set_storage(addr, 0, 1);
                },
                1 => {
                    // A fresh CREATE destination has no concrete slot to read.
                    // Its range subscription alone must trigger the retry.
                    const slot: u256 = if (self.scan) @intFromBool(try db.has_storage(addr)) else try db.get_storage(addr, 0);
                    self.read.set(std.testing.io);
                    try db.set_storage(addr, 1 + slot, 42);
                    return ParallelExecutor.Receipt.withLogs(std.testing.allocator, true, 0, &.{.{
                        .address = .{ .bytes = addr },
                        .topics = &.{slot},
                        .data = if (slot == 0) "stale" else "canonical",
                    }});
                },
                else => {
                    const first = try db.get_storage(addr, 1);
                    const second = try db.get_storage(addr, 2);
                    return .{ .success = first == 0, .gas_used = @intCast(second) };
                },
            }
            return .{ .success = true, .gas_used = 0 };
        }
    };

    for ([_]bool{ false, true }) |scan| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var ctx = Context{ .scan = scan };
        var receipts: [3]ParallelExecutor.Receipt = undefined;
        const stats = try ParallelExecutor.run(
            std.testing.allocator,
            std.testing.io,
            2,
            &db,
            @splat(0xc0),
            &receipts,
            &ctx,
        );
        defer for (&receipts) |*result| result.deinit(std.testing.allocator);
        try std.testing.expect(stats.reexecutions > 0);
        try std.testing.expectEqual(@as(usize, 1), receipts[1].logs.len);
        try std.testing.expectEqualSlices(u256, &.{1}, receipts[1].logs[0].topics);
        try std.testing.expectEqualStrings("canonical", receipts[1].logs[0].data);
        try std.testing.expect(receipts[2].success);
        try std.testing.expectEqual(@as(u64, 42), receipts[2].gas_used);
        try std.testing.expectEqual(@as(u256, 0), try db.get_storage(@splat(0xa1), 1));
        try std.testing.expectEqual(@as(u256, 42), try db.get_storage(@splat(0xa1), 2));
    }
}

test "Block-STM snapshot rollback restores slot, code, transient and beneficiary state" {
    const std = @import("std");
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    const addr: [20]u8 = @splat(0x11);
    var base = Database.init(a);
    defer base.deinit();
    try base.set_storage(addr, 1, 9);
    var memory = MVMemory.init(a);
    defer memory.deinit();
    var db = SpeculativeDb.start(a, &memory, &base, 0, addr);
    defer db.deinit();
    try db.set_balance(addr, 10);
    const outer = try db.create_snapshot();
    try db.set_storage(addr, 1, 19);
    try db.set_transient_storage(addr, 2, 29);
    const inner = try db.create_snapshot();
    try db.delete_account(addr);
    try db.deferReward(8);
    const hash = try db.set_code("block-stm");
    db.clear_transient_storage();
    try std.testing.expectEqual(8, try db.get_balance(addr));
    try db.revert_to_snapshot(inner);
    try std.testing.expectEqual(10, try db.get_balance(addr));
    try std.testing.expectEqual(0, try db.get_transient_storage(addr, 2));
    try std.testing.expectEqual(19, try db.get_storage(addr, 1));
    try std.testing.expectError(error.CodeNotFound, db.get_code(hash));
    try db.revert_to_snapshot(outer);
    try std.testing.expectEqual(0, try db.get_transient_storage(addr, 2));
    try std.testing.expectEqual(9, try db.get_storage(addr, 1));
    try std.testing.expectEqual(0, db.snapshot_depth());
}

test "Block-STM detects range phantoms and commits a clear followed by a rewrite" {
    const std = @import("std");
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    var base = Database.init(a);
    defer base.deinit();
    var memory = MVMemory.init(a);
    defer memory.deinit();
    const addr: [20]u8 = @splat(0x55);
    const cb: [20]u8 = @splat(0x99);
    var reader = SpeculativeDb.start(a, &memory, &base, 2, cb);
    defer reader.deinit();
    try std.testing.expect(!try reader.has_storage(addr));
    var writer = SpeculativeDb.start(a, &memory, &base, 0, cb);
    defer writer.deinit();
    try writer.set_storage(addr, 1, 10);
    try writer.set_storage(addr, 2, 11);
    try writer.publish(0, 0, null, &.{});
    try std.testing.expectEqual(.invalid, try reader.validate());
    var wipe = SpeculativeDb.start(a, &memory, &base, 1, cb);
    defer wipe.deinit();
    try std.testing.expect(try wipe.has_storage(addr));
    try wipe.set_storage(addr, 3, 7);
    try wipe.clear_account_storage(addr);
    try wipe.set_storage(addr, 1, 99);
    try wipe.publish(1, 0, null, &.{});
    var final = SpeculativeDb.start(a, &memory, &base, 2, cb);
    defer final.deinit();
    try std.testing.expectEqual(0, try final.get_storage(addr, 2));
    try std.testing.expectEqual(0, try final.get_storage(addr, 3));
    try std.testing.expectEqual(99, try final.get_storage(addr, 1));
    try writer.commit(&base);
    try wipe.commit(&base);
    try std.testing.expectEqual(99, try base.get_storage(addr, 1));
    try std.testing.expectEqual(0, try base.get_storage(addr, 2));
    try std.testing.expectEqual(0, try base.get_storage(addr, 3));
}

test "Block-STM explicit coinbase reads validate earlier tips and a direct write resets the accumulated prefix" {
    const std = @import("std");
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    var base = Database.init(a);
    defer base.deinit();
    var memory = MVMemory.init(a);
    defer memory.deinit();
    const cb: [20]u8 = @splat(0x99);
    var first = SpeculativeDb.start(a, &memory, &base, 0, cb);
    defer first.deinit();
    var stale = SpeculativeDb.start(a, &memory, &base, 2, cb);
    defer stale.deinit();
    try std.testing.expectEqual(0, try stale.get_balance(cb));
    try first.deferReward(5);
    try first.publish(0, 0, null, &.{});
    try std.testing.expectEqual(.invalid, try stale.validate());
    var second = SpeculativeDb.start(a, &memory, &base, 1, cb);
    defer second.deinit();
    try std.testing.expectEqual(5, try second.get_balance(cb));
    try second.set_balance(cb, 4);
    try second.deferReward(3);
    try second.publish(1, 0, null, &.{});
    var final = SpeculativeDb.start(a, &memory, &base, 2, cb);
    defer final.deinit();
    try std.testing.expectEqual(7, try final.get_balance(cb));
    const root = try final.get_state_root();
    try first.commit(&base);
    try second.commit(&base);
    try std.testing.expectEqual(7, try base.get_balance(cb));
    try std.testing.expectEqual(root, try base.get_state_root());
}

test "Block-STM reverted designator metadata resolves subsequent account writes without restoring code" {
    const std = @import("std");
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    const addr: [20]u8 = @splat(0xab);
    const target: [20]u8 = @splat(0x31);
    const code = [_]u8{ 0xef, 0x01, 0x00 } ++ target;
    var base = Database.init(a);
    defer base.deinit();
    var memory = MVMemory.init(a);
    defer memory.deinit();
    var deploy = SpeculativeDb.start(a, &memory, &base, 0, @splat(0));
    defer deploy.deinit();
    const snap = try deploy.create_snapshot();
    const hash = try deploy.set_code(&code);
    try deploy.revert_to_snapshot(snap);
    try std.testing.expectError(error.CodeNotFound, deploy.get_code(hash));
    try deploy.publish(0, 0, null, &.{});
    var install = SpeculativeDb.start(a, &memory, &base, 1, @splat(0));
    defer install.deinit();
    var acc = @import("../storage/database.zig").Account.zero();
    acc.code_hash = hash;
    try install.set_account(addr, acc);
    try std.testing.expectEqual(target, (try install.get_account(addr)).?.delegated_address.?.bytes);
    try deploy.commit(&base);
    try install.commit(&base);
    try std.testing.expectEqual(target, (try base.get_account(addr)).?.delegated_address.?.bytes);
    try std.testing.expectError(error.CodeNotFound, base.get_code(hash));
    try std.testing.expectEqual(target, base.delegation_targets.get(hash).?);
}

test "Block-STM last transaction installs surviving transient slots and clears the preceding transaction" {
    const std = @import("std");
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    const addr: [20]u8 = @splat(0xcd);
    var base = Database.init(a);
    defer base.deinit();
    try base.set_transient_storage(addr, 1, 42);
    var memory = MVMemory.init(a);
    defer memory.deinit();
    var tx = SpeculativeDb.start(a, &memory, &base, 1, @splat(0));
    defer tx.deinit();
    try std.testing.expectEqual(0, try tx.get_transient_storage(addr, 1));
    try tx.set_transient_storage(addr, 2, 88);
    try tx.begin_ephemeral_view();
    try tx.set_transient_storage(addr, 2, 91);
    tx.discard_ephemeral_view();
    try std.testing.expectEqual(88, try tx.get_transient_storage(addr, 2));
    const snap = try base.create_snapshot();
    try tx.commitTransient(&base);
    try std.testing.expectEqual(0, try base.get_transient_storage(addr, 1));
    try std.testing.expectEqual(88, try base.get_transient_storage(addr, 2));
    try base.revert_to_snapshot(snap);
    try std.testing.expectEqual(0, try base.get_transient_storage(addr, 2));
}

test "Block-STM commit allocation failure restores newly learned designator metadata" {
    const std = @import("std");
    const Database = @import("../storage/database.zig").Database;
    const a = std.testing.allocator;
    var memory = MVMemory.init(a);
    defer memory.deinit();
    const addr: [20]u8 = @splat(0xac);
    const code = [_]u8{ 0xef, 0x01, 0x00 } ++ addr;

    var index: usize = 0;
    while (index < 128) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
        var base = Database.init(failing.allocator());
        defer base.deinit();
        var tx = SpeculativeDb.start(a, &memory, &base, 0, @splat(0));
        defer tx.deinit();
        const hash = try tx.set_code(&code);
        try tx.set_storage(addr, 0, 100);
        tx.commit(&base) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(null, base.delegation_targets.get(hash));
            try std.testing.expectError(error.CodeNotFound, base.get_code(hash));
            try std.testing.expectEqual(0, try base.get_storage(addr, 0));
            continue;
        };
        try std.testing.expectEqual(addr, base.delegation_targets.get(hash).?);
        return;
    }
    return error.CommitNeverSucceeded;
}
