//! What the envelopes of a batch tell about conflicts between its transactions: a transaction writes its
//! sender, and its recipient when it carries value.

const std = @import("std");
const convert = @import("convert.zig");

const Allocator = std.mem.Allocator;
const Map = std.AutoHashMapUnmanaged([20]u8, u32);

/// For every transaction the latest earlier one that writes its sender or recipient. Block-STM runs that one
/// first.
pub fn hints(arena: Allocator, items: []const convert.Item) ![]?u32 {
    const out = try arena.alloc(?u32, items.len);
    var writers: Map = .empty;
    try writers.ensureTotalCapacity(arena, @intCast(2 * items.len));
    for (items, out, 0..) |*item, *hint, i| {
        const index: u32 = @intCast(i);
        hint.* = writers.get(item.tx.from.bytes);
        if (item.tx.to) |to| {
            if (writers.get(to.bytes)) |writer| hint.* = @max(hint.* orelse writer, writer);
            if (item.tx.value != 0) writers.putAssumeCapacity(to.bytes, index);
        }
        writers.putAssumeCapacity(item.tx.from.bytes, index);
    }
    return out;
}

/// Transactions by shard: shard `s` has `members[starts[s]..starts[s + 1]]`, in batch order.
pub const Shards = struct {
    members: []u32,
    starts: []u32,

    pub fn count(self: Shards) usize {
        return self.starts.len - 1;
    }

    pub fn of(self: Shards, shard: usize) []const u32 {
        return self.members[self.starts[shard]..self.starts[shard + 1]];
    }
};

/// Union-find over transactions. The root of a set is its smallest index.
const Sets = struct {
    parent: []u32,

    fn find(self: Sets, start: u32) u32 {
        var node = start;
        while (self.parent[node] != node) {
            self.parent[node] = self.parent[self.parent[node]];
            node = self.parent[node];
        }
        return node;
    }

    fn join(self: Sets, a: u32, b: u32) void {
        const x = self.find(a);
        const y = self.find(b);
        self.parent[@max(x, y)] = @min(x, y);
    }
};

/// Puts transactions with a common written account into the same shard and fills up to `limit` shards evenly
/// by transaction count. Conflicts inside contracts are not visible here, the executor finds them.
pub fn shards(arena: Allocator, items: []const convert.Item, limit: u32) !Shards {
    const count: u32 = @intCast(items.len);
    const sets = Sets{ .parent = try arena.alloc(u32, count) };
    for (sets.parent, 0..) |*parent, i| parent.* = @intCast(i);
    var owners: Map = .empty;
    try owners.ensureTotalCapacity(arena, 2 * count);
    for (items, 0..) |*item, i| {
        const index: u32 = @intCast(i);
        claim(&owners, sets, item.tx.from.bytes, index);
        if (item.tx.to) |to| if (item.tx.value != 0) claim(&owners, sets, to.bytes, index);
    }

    const sizes = try arena.alloc(u32, count);
    @memset(sizes, 0);
    for (0..count) |i| sizes[sets.find(@intCast(i))] += 1;
    // The shard of a root. Roots come before their members, so one pass places everything.
    const places = try arena.alloc(u32, count);
    const starts = try arena.alloc(u32, limit + 1);
    @memset(starts, 0);
    var placed: u64 = 0;
    for (0..count) |i| {
        const root = sets.find(@intCast(i));
        if (root == i) {
            places[i] = @intCast(placed * limit / count);
            placed += sizes[i];
        } else places[i] = places[root];
        starts[places[i] + 1] += 1;
    }
    for (starts[1..], starts[0..limit]) |*start, before| start.* += before;
    const members = try arena.alloc(u32, count);
    const next = try arena.dupe(u32, starts[0..limit]);
    for (places, 0..) |place, i| {
        members[next[place]] = @intCast(i);
        next[place] += 1;
    }
    return .{ .members = members, .starts = starts };
}

fn claim(owners: *Map, sets: Sets, address: [20]u8, index: u32) void {
    const slot = owners.getOrPutAssumeCapacity(address);
    if (slot.found_existing) sets.join(index, slot.value_ptr.*) else slot.value_ptr.* = index;
}
