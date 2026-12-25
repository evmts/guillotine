//! Merging of groups against a slow model.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const schedule = gpu.schedule;
const regroup = gpu.engine.regroup;

const World = struct {
    /// Set of every transaction, the smallest member names it.
    owner: []u32,

    fn join(self: World, a: u32, b: u32) void {
        const low = @min(self.owner[a], self.owner[b]);
        const high = @max(self.owner[a], self.owner[b]);
        for (self.owner) |*o| if (o.* == high) {
            o.* = low;
        };
    }
};

fn check(tables: regroup.Tables, world: World) !void {
    var seen: usize = 0;
    for (tables.groups[0..tables.groups_used], tables.live[0..tables.groups_used]) |group, live| {
        if (live == 0) continue;
        const list = tables.order[group.first..][0..group.count];
        const name = world.owner[list[0]];
        try std.testing.expectEqual(name, list[0]);
        for (list, 0..) |tx, i| {
            if (i > 0) try std.testing.expect(list[i - 1] < tx);
            try std.testing.expectEqual(name, world.owner[tx]);
        }
        seen += list.len;
    }
    try std.testing.expectEqual(world.owner.len, seen);
}

test "merged groups hold all members in block order over many rounds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x9e06);
    const random = prng.random();
    var work: regroup.Regroup = .{ .allocator = std.testing.allocator };
    defer work.deinit();
    for ([_]u32{ 2, 17, 900 }) |n| {
        var tables: regroup.Tables = .{
            .groups = try allocator.alloc(abi.Group, 4 * n),
            .order = try allocator.alloc(u32, 40 * n),
            .live = try allocator.alloc(u32, 4 * n),
            .groups_used = n,
            .order_used = n,
        };
        const world: World = .{ .owner = try allocator.alloc(u32, n) };
        for (0..n) |i| {
            tables.groups[i] = .{ .first = @intCast(i), .count = 1 };
            tables.order[i] = @intCast(i);
            tables.live[i] = 1;
            world.owner[i] = @intCast(i);
        }
        var known: u32 = 0;
        for (0..12) |round| {
            try work.begin(known, tables.groups_used);
            known = tables.groups_used;
            for (0..n / 3 + 1) |_| {
                const a = random.uintLessThan(u32, tables.groups_used);
                const b = random.uintLessThan(u32, tables.groups_used);
                if (tables.live[a] == 0 or tables.live[b] == 0) continue;
                try work.again(a, .{ .class = @intCast(round % 2) });
                if (random.uintLessThan(u32, 4) == 0) continue; // a retry without a conflict
                try work.again(b, .{});
                work.link(a, b);
                world.join(tables.order[tables.groups[a].first], tables.order[tables.groups[b].first]);
            }
            const plan = try work.build(&tables);
            var next = known;
            for (plan.list()) |run| {
                try std.testing.expectEqual(next, run.first);
                next += run.count;
            }
            try std.testing.expectEqual(tables.groups_used, next);
            try check(tables, world);
        }
    }
}

test "a regroup without room changes nothing" {
    var work: regroup.Regroup = .{ .allocator = std.testing.allocator };
    defer work.deinit();
    var groups = [_]abi.Group{ .{ .first = 0, .count = 1 }, .{ .first = 1, .count = 1 }, undefined };
    var order = [_]u32{ 0, 1, 99 };
    var live = [_]u32{ 1, 1, 0 };
    var tables: regroup.Tables = .{
        .groups = &groups,
        .order = &order,
        .live = &live,
        .groups_used = 2,
        .order_used = 2,
    };
    try work.begin(0, 2);
    try work.again(0, .{});
    try work.again(1, .{});
    work.link(0, 1);
    try std.testing.expectError(error.NoRoom, work.build(&tables));
    try std.testing.expectEqualSlices(u32, &.{ 1, 1, 0 }, &live);
    try std.testing.expectEqual(@as(u32, 2), tables.groups_used);
}
