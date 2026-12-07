const std = @import("std");
const ParallelExecutor = @import("parallel_executor.zig").ParallelExecutor;
const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
const Database = @import("../storage/database.zig").Database;
const Address = @import("voltaire").Address.Address;

test "Block-STM transfers, contended writes and inner revert match serial state at every worker count" {
    const Context = struct {
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };
        fail: ?u32 = null,

        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }

        pub fn execute(self: *@This(), _: *Worker, db: anytype, idx: u32) !ParallelExecutor.Receipt {
            if (self.fail == idx) return error.SyntheticHostFailure;
            // Interleave A->B->C chains with disjoint transfers.
            const source: u8 = if (idx % 3 == 2) @intCast(5 + idx) else @intCast(idx % 3);
            const from: [20]u8 = @splat(source);
            const to: [20]u8 = @splat(source + 1);
            const contract: [20]u8 = @splat(4);
            const amount = (try db.get_balance(from)) / 3;
            try db.set_balance(from, try db.get_balance(from) - amount);
            try db.set_balance(to, try db.get_balance(to) + amount);
            const old = try db.get_storage(contract, 0);
            try db.set_storage(contract, 0, old + 2);
            const depth = db.snapshot_depth();
            _ = try db.create_snapshot();
            try db.set_storage(contract, 0, old + 1);
            if (idx % 2 == 0) db.revert_to_depth(depth) else db.commit_to_depth(depth);
            if (self.fail != null) return ParallelExecutor.Receipt.withLogs(std.testing.allocator, true, 0, &.{.{
                .address = Address.ZERO,
                .topics = &.{old},
                .data = "discarded",
            }});
            return .{ .success = true, .gas_used = @intCast(amount + old) };
        }
    };

    const allocator = std.testing.allocator;
    var ctx: Context = .{};
    var worker: Context.Worker = .{};
    var serial = Database.init(allocator);
    defer serial.deinit();
    for (0..30) |n| try serial.set_balance(@splat(@intCast(n)), 900 + n);
    var expected: [24]ParallelExecutor.Receipt = undefined;
    for (&expected, 0..) |*receipt, idx| receipt.* = try ctx.execute(&worker, &serial, @intCast(idx));

    for ([_]usize{ 1, 2, 4, 8 }) |threads| {
        var db = Database.init(allocator);
        defer db.deinit();
        for (0..30) |n| try db.set_balance(@splat(@intCast(n)), 900 + n);
        var receipts: [expected.len]ParallelExecutor.Receipt = undefined;
        const stats = try ParallelExecutor.run(allocator, std.testing.io, threads, &db, @splat(40), &receipts, &ctx);
        try std.testing.expectEqual(expected.len + stats.reexecutions, stats.executions);
        try std.testing.expectEqualDeep(expected, receipts);
        for (0..30) |n| {
            const addr: [20]u8 = @splat(@intCast(n));
            try std.testing.expectEqualDeep(try serial.get_account(addr), try db.get_account(addr));
        }
        try std.testing.expectEqual(try serial.get_storage(@splat(4), 0), try db.get_storage(@splat(4), 0));
    }

    var aborted = Database.init(allocator);
    defer aborted.deinit();
    try aborted.set_balance(@splat(0), 900);
    ctx.fail = 2;
    var receipts: [5]ParallelExecutor.Receipt = @splat(.{ .success = false, .gas_used = 999 });
    try std.testing.expectError(error.SyntheticHostFailure, ParallelExecutor.run(
        allocator,
        std.testing.io,
        4,
        &aborted,
        @splat(40),
        &receipts,
        &ctx,
    ));
    try std.testing.expectEqual(@as(u256, 900), try aborted.get_balance(@splat(0)));
    try std.testing.expectEqual(@as(u256, 0), try aborted.get_storage(@splat(4), 0));
    for (receipts) |receipt| try std.testing.expectEqual(@as(u64, 999), receipt.gas_used);
}
