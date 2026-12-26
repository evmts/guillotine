//! Groups of the first round against a slow model.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const schedule = gpu.schedule;

/// The smallest transaction with the same sender, by quadratic search.
fn model(arena: std.mem.Allocator, txs: []const abi.Tx) ![]u32 {
    const root = try arena.alloc(u32, txs.len);
    for (root, txs, 0..) |*r, tx, i| {
        r.* = for (txs[0..i], 0..) |other, k| {
            if (std.meta.eql(other.from, tx.from)) break @intCast(k);
        } else @intCast(i);
    }
    return root;
}

fn addressOf(n: u32) abi.Addr {
    return .{ .w = .{ n, n *% 77, 0, 5, n << 20 } };
}

fn random(txs: []abi.Tx, prng: std.Random, accounts: u32) void {
    for (txs) |*tx| {
        tx.* = .{ .from = addressOf(prng.uintLessThan(u32, accounts)), .gas_limit = 21000 };
        if (prng.uintLessThan(u32, 16) == 0) tx.flags = abi.tx_create else {
            tx.to = addressOf(prng.uintLessThan(u32, accounts));
        }
        if (prng.boolean()) tx.value = .from(prng.uintAtMost(u256, 3));
        if (prng.uintLessThan(u32, 3) == 0) {
            tx.to = addressOf(1_000_000 + prng.uintLessThan(u32, 4));
            tx.data_len = 68;
            tx.reserved[0] = prng.uintLessThan(u32, 3);
        }
    }
}

fn expectPlan(plan: schedule.Plan, to: schedule.Target, range: schedule.Range, root: []const u32) !void {
    var seen: u32 = 0;
    var next = to.group_base;
    var class: u8 = 0;
    for (plan.list()) |run| {
        try std.testing.expectEqual(next, run.first);
        try std.testing.expect(run.count > 0 and run.how.class >= class);
        class = run.how.class;
        next += run.count;
    }
    try std.testing.expectEqual(to.group_base + plan.groups, next);
    for (to.groups[to.group_base..][0..plan.groups]) |group| {
        const members = to.order[group.first..][0..group.count];
        try std.testing.expect(group.count > 0);
        const name = root[members[0] - range.first];
        for (members, 0..) |tx, i| {
            if (i > 0) try std.testing.expect(members[i - 1] < tx);
            try std.testing.expectEqual(name, root[tx - range.first]);
        }
        // The group holds every transaction of its set.
        var size: usize = 0;
        for (root) |r| size += @intFromBool(r == name);
        try std.testing.expectEqual(size, members.len);
        seen += group.count;
    }
    try std.testing.expectEqual(range.count, seen);
}

test "a group holds all transactions of one sender" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var world = try gpu.state.State.init(std.testing.allocator, dev, .{});
    defer world.deinit();
    try world.load(&.{.{ .address = addressOf(1_000_000).wire(), .code = "\x60\x01" }});
    const groups = try allocator.alloc(abi.Group, 12000);
    const order = try allocator.alloc(u32, 12000);
    var prng = std.Random.DefaultPrng.init(0x5c4ed);
    for ([_]u32{ 1, 2, 5 }) |width| {
        var pool = try schedule.threads.Pool.init(std.testing.allocator, width);
        defer pool.deinit();
        var scheduler = try schedule.Scheduler.init(std.testing.allocator, &pool, .{ .max_txs = 12000 });
        defer scheduler.deinit();
        for ([_]u32{ 1, 2, 30, 300, 1000, 9000 }) |count| for ([_]u32{ 3, 50, 3000 }) |accounts| {
            const first = prng.random().uintLessThan(u32, 7);
            const txs = try allocator.alloc(abi.Tx, first + count);
            random(txs, prng.random(), accounts);
            const range: schedule.Range = .{ .first = first, .count = count };
            const to: schedule.Target = .{ .groups = groups, .order = order, .group_base = 11, .order_base = 23 };
            const plan = try scheduler.plan(&world, txs, range, to);
            try expectPlan(plan, to, range, try model(allocator, txs[first..]));
        };
    }
}

test "independent transactions of one program are neighbours" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var world = try gpu.state.State.init(std.testing.allocator, dev, .{});
    defer world.deinit();
    try world.load(&.{
        .{ .address = addressOf(1_000_000).wire(), .code = "\x60\x01" },
        .{ .address = addressOf(1_000_001).wire(), .code = "\x60\x02" },
        .{ .address = addressOf(1_000_002).wire(), .code = "\x60\x01" },
    });
    var pool = try schedule.threads.Pool.init(std.testing.allocator, 4);
    defer pool.deinit();
    var scheduler = try schedule.Scheduler.init(std.testing.allocator, &pool, .{ .max_txs = 1 << 16 });
    defer scheduler.deinit();
    const n = 50_000;
    const txs = try std.testing.allocator.alloc(abi.Tx, n);
    defer std.testing.allocator.free(txs);
    const groups = try std.testing.allocator.alloc(abi.Group, n);
    defer std.testing.allocator.free(groups);
    const order = try std.testing.allocator.alloc(u32, n);
    defer std.testing.allocator.free(order);
    for (txs, 0..) |*tx, i| {
        const id: u32 = @intCast(i);
        tx.* = .{ .from = addressOf(id + 1), .to = addressOf(2_000_000 + id), .gas_limit = 21000 };
        if (i % 4 == 3) continue;
        tx.to = addressOf(@intCast(1_000_000 + i % 4));
        tx.data_len = 4;
        tx.reserved[0] = 0xabcd;
    }
    for (0..3) |_| {
        const to: schedule.Target = .{ .groups = groups, .order = order };
        const plan = try scheduler.plan(&world, txs, .{ .first = 0, .count = n }, to);
        try std.testing.expectEqual(@as(u32, n), plan.groups);
        try std.testing.expectEqual(@as(u32, 1), plan.run_count);
        var changes: u32 = 0;
        var last: u32 = 99;
        for (groups) |group| {
            const i = order[group.first] % 4;
            const kind: u32 = if (i == 2) 0 else i; // the first and the third contract share their code
            changes += @intFromBool(kind != last);
            last = kind;
        }
        try std.testing.expectEqual(@as(u32, 3), changes);
    }
}

test "a raised program starts in its class and returns after a while" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var world = try gpu.state.State.init(std.testing.allocator, dev, .{});
    defer world.deinit();
    try world.load(&.{});
    var pool = try schedule.threads.Pool.init(std.testing.allocator, 1);
    defer pool.deinit();
    var scheduler = try schedule.Scheduler.init(std.testing.allocator, &pool, .{ .max_txs = 16 });
    defer scheduler.deinit();
    var groups: [2]abi.Group = undefined;
    var order: [2]u32 = undefined;
    const to: schedule.Target = .{ .groups = &groups, .order = &order };
    const txs = [_]abi.Tx{
        .{ .from = addressOf(1), .to = addressOf(7), .gas_limit = 1, .data_len = 4 },
        .{ .from = addressOf(2), .to = addressOf(8), .gas_limit = 1 },
    };
    _ = try scheduler.plan(&world, &txs, .{ .first = 0, .count = 2 }, to);
    scheduler.known.raise(scheduler.kindOf(&txs[0]), .{ .class = 2, .heavy = true });
    const plan = try scheduler.plan(&world, &txs, .{ .first = 0, .count = 2 }, to);
    try std.testing.expectEqual(@as(u32, 2), plan.run_count);
    try std.testing.expectEqual(schedule.How{}, plan.runs[0].how);
    try std.testing.expectEqual(schedule.How{ .class = 2, .heavy = true }, plan.runs[1].how);
    try std.testing.expectEqual(@as(u32, 0), order[groups[1].first]);
    for (0..1000) |_| _ = try scheduler.plan(&world, &txs, .{ .first = 0, .count = 2 }, to);
    const later = try scheduler.plan(&world, &txs, .{ .first = 0, .count = 2 }, to);
    try std.testing.expectEqual(@as(u32, 1), later.run_count);
}

test "planHint enables native transfer fast path only for distinct senders" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var world = try gpu.state.State.init(std.testing.allocator, dev, .{});
    defer world.deinit();
    try world.load(&.{});

    const groups = try allocator.alloc(abi.Group, 10000);
    const order = try allocator.alloc(u32, 10000);
    var pool = try schedule.threads.Pool.init(std.testing.allocator, 2);
    defer pool.deinit();
    var scheduler = try schedule.Scheduler.init(std.testing.allocator, &pool, .{ .max_txs = 10000 });
    defer scheduler.deinit();

    for ([_]u32{ 1, 32, 256, 9000 }) |count| {
        const txs = try allocator.alloc(abi.Tx, count);
        for (txs, 0..) |*tx, i| {
            tx.* = .{ .from = addressOf(@intCast(i + 1)), .to = addressOf(@intCast(50000 + i)), .gas_limit = 21000 };
        }
        const range: schedule.Range = .{ .first = 0, .count = count };
        const to: schedule.Target = .{ .groups = groups, .order = order };

        // Distinct senders + allow_xfer=true -> xfer fast path enabled.
        const fast = try scheduler.planHint(&world, txs, range, to, true);
        try std.testing.expect(fast.xfer);
        try std.testing.expectEqual(count, fast.groups);
        try std.testing.expectEqual(@as(u32, 1), fast.run_count);

        // Distinct senders + allow_xfer=false -> normal groups/order plan.
        const normal = try scheduler.planHint(&world, txs, range, to, false);
        try std.testing.expect(!normal.xfer);
        try expectPlan(normal, to, range, try model(allocator, txs));

        // Duplicate sender disables xfer and materializes merged groups.
        if (count > 1) {
            txs[count - 1].from = txs[0].from;
            const dup = try scheduler.planHint(&world, txs, range, to, true);
            try std.testing.expect(!dup.xfer);
            try std.testing.expectEqual(count - 1, dup.groups);
            try expectPlan(dup, to, range, try model(allocator, txs));
        }
    }
}

test "planFast reuses identity groups for uniform unique-sender batches and invalidates on subranges" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var world = try gpu.state.State.init(std.testing.allocator, dev, .{});
    defer world.deinit();
    const target = addressOf(0x9999);
    try world.load(&.{.{ .address = target.wire(), .code = "\x60\x01" }});

    var pool = try schedule.threads.Pool.init(std.testing.allocator, 1);
    defer pool.deinit();
    var scheduler = try schedule.Scheduler.init(std.testing.allocator, &pool, .{ .max_txs = 128 });
    defer scheduler.deinit();

    var txs: [64]abi.Tx = undefined;
    for (&txs, 0..) |*tx, i| {
        tx.* = .{
            .from = addressOf(@intCast(i + 1)),
            .to = target,
            .gas_limit = 50_000,
            .data_len = 68,
            .reserved = .{ 0xbb9c05a9, 0 },
        };
    }
    var groups: [64]abi.Group = undefined;
    var order: [64]u32 = undefined;
    const to: schedule.Target = .{ .groups = &groups, .order = &order };
    const input: gpu.batch.Encoded = .{
        .count = 64,
        .unique_senders = true,
        .uniform_call = true,
        .uniform_to = target,
        .uniform_sel = 0xbb9c05a9,
    };

    var identity_len: u32 = 0;
    const p1 = try scheduler.planFast(&world, &txs, .{ .first = 0, .count = 32 }, to, input, &identity_len);
    try std.testing.expectEqual(@as(u32, 32), p1.groups);
    try std.testing.expectEqual(@as(u32, 32), identity_len);
    try std.testing.expectEqual(@as(u32, 31), order[31]);

    // Extending to 64 reuses the first 32 entries and populates 32..64.
    const p2 = try scheduler.planFast(&world, &txs, .{ .first = 0, .count = 64 }, to, input, &identity_len);
    try std.testing.expectEqual(@as(u32, 64), p2.groups);
    try std.testing.expectEqual(@as(u32, 64), identity_len);
    try std.testing.expectEqual(@as(u32, 63), order[63]);

    // Subrange with first != 0 invalidates identity_len and writes shifted indices.
    const p3 = try scheduler.planFast(&world, &txs, .{ .first = 10, .count = 20 }, to, input, &identity_len);
    try std.testing.expectEqual(@as(u32, 20), p3.groups);
    try std.testing.expectEqual(@as(u32, 0), identity_len);
    try std.testing.expectEqual(@as(u32, 10), order[0]);
    try std.testing.expectEqual(@as(u32, 29), order[19]);

    // planXferDirect marks xfer without modifying groups/order.
    const xfer = scheduler.planXferDirect(.{ .first = 0, .count = 64 }, to);
    try std.testing.expect(xfer.xfer and xfer.groups == 64 and xfer.run_count == 1);
}
