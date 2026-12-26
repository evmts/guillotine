//! Which transactions of a batch depend on each other, from the model of the generator.
//!
//! The model names every slot, contract nonce and contract balance that a transaction changes and
//! every slot that decides what it does. Reads of values that no transaction changes may be missing.
//! Credits of ether are left out, because they commute (DESIGN.md, rules 10 and 11).
const std = @import("std");
const types = @import("../types.zig");

pub const Kind = enum {
    read,
    write,
    /// Adds to a number or subtracts from it, for example a token balance.
    add,
};

pub const Place = struct {
    /// Identifies the contract; 0 stands for the sender of a transaction.
    owner: usize,
    field: enum { slot, balance, nonce },
    key: u256,
};

pub const Access = struct { place: Place, kind: Kind };

pub const Range = struct { first: u32, end: u32 };

/// Accesses of one batch.
pub const Trace = struct {
    accesses: std.ArrayList(Access) = .empty,
    /// Accesses of every transaction. Transactions that one call of a generator emits share them.
    ranges: std.ArrayList(Range) = .empty,
};

/// Collects what the model does while `trace` is set.
pub const Recorder = struct {
    arena: std.mem.Allocator,
    trace: ?*Trace = null,
    failed: bool = false,

    pub fn note(self: *Recorder, place: Place, kind: Kind) void {
        const trace = self.trace orelse return;
        trace.accesses.append(self.arena, .{ .place = place, .kind = kind }) catch {
            self.failed = true;
        };
    }
};

/// What counts as a conflict between two transactions.
pub const Rule = enum {
    /// Any write against any other access, the rule of the engine for storage.
    exact,
    /// Additions to the same number commute, as if the engine kept them as sums.
    commuting,
};

pub const Shape = struct {
    /// Sets of transactions without a conflict between them.
    groups: u32 = 0,
    /// Transactions and gas of the group that uses the most gas.
    largest_txs: u32 = 0,
    largest_gas: u64 = 0,
    /// Gas of the longest chain in which every transaction needs the result of the one before.
    path_gas: u64 = 0,
    gas: u64 = 0,

    /// Speedup over one thread with unlimited lanes when a lane runs a whole group.
    pub fn groupSpeedup(self: Shape) f64 {
        return ratio(self.gas, self.largest_gas);
    }
    /// The same when transactions wait only for the results that they need.
    pub fn pathSpeedup(self: Shape) f64 {
        return ratio(self.gas, self.path_gas);
    }
    fn ratio(a: u64, b: u64) f64 {
        return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(@max(b, 1)));
    }
};

const Spot = struct {
    /// Any transaction that touches the place, to join the others with.
    member: u32,
    reads: bool = false,
    writes: bool = false,
    adds: bool = false,
    /// Gas position at which the last access of each kind is done.
    read_end: u64 = 0,
    write_end: u64 = 0,
    add_end: u64 = 0,

    fn shared(self: Spot) bool {
        return self.writes or (self.adds and self.reads);
    }
    fn ready(self: Spot, kind: Kind) u64 {
        return switch (kind) {
            .read => @max(self.write_end, self.add_end),
            .add => @max(self.write_end, self.read_end),
            .write => @max(self.write_end, self.read_end, self.add_end),
        };
    }
};

const Spots = std.array_hash_map.Auto(Place, Spot);

/// `gas` holds the gas of every transaction of the batch.
pub fn analyze(
    gpa: std.mem.Allocator,
    txs: []const types.Transaction,
    trace: *const Trace,
    gas: []const u64,
    rule: Rule,
) !Shape {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var spots: Spots = .empty;
    const parents = try a.alloc(u32, txs.len);
    for (parents, 0..) |*parent, i| parent.* = @intCast(i);
    for (txs, trace.ranges.items, 0..) |tx, range, i| {
        try visit(a, &spots, sender(tx), @intCast(i));
        for (trace.accesses.items[range.first..range.end]) |access| {
            try visit(a, &spots, ruled(access, rule), @intCast(i));
        }
    }
    var shape: Shape = .{};
    for (txs, trace.ranges.items, gas, 0..) |tx, range, cost, i| {
        const accesses = trace.accesses.items[range.first..range.end];
        var start = join(&spots, parents, sender(tx), @intCast(i));
        for (accesses) |access| start = @max(start, join(&spots, parents, ruled(access, rule), @intCast(i)));
        finish(&spots, sender(tx), start + cost);
        for (accesses) |access| finish(&spots, ruled(access, rule), start + cost);
        shape.path_gas = @max(shape.path_gas, start + cost);
        shape.gas += cost;
    }
    try measure(a, &shape, parents, gas);
    return shape;
}

fn sender(tx: types.Transaction) Access {
    const key = std.mem.readInt(u160, &tx.from, .big);
    return .{ .place = .{ .owner = 0, .field = .nonce, .key = key }, .kind = .write };
}

fn ruled(access: Access, rule: Rule) Access {
    return .{ .place = access.place, .kind = if (rule == .exact and access.kind == .add) .write else access.kind };
}

fn visit(a: std.mem.Allocator, spots: *Spots, access: Access, tx: u32) !void {
    const entry = try spots.getOrPutValue(a, access.place, .{ .member = tx });
    switch (access.kind) {
        .read => entry.value_ptr.reads = true,
        .write => entry.value_ptr.writes = true,
        .add => entry.value_ptr.adds = true,
    }
}

/// Joins the transaction with the others at the place and returns when the place is ready for it.
fn join(spots: *Spots, parents: []u32, access: Access, tx: u32) u64 {
    const spot = spots.getPtr(access.place) orelse return 0;
    if (spot.shared()) {
        const one = root(parents, spot.member);
        const other = root(parents, tx);
        parents[@max(one, other)] = @min(one, other);
    }
    return spot.ready(access.kind);
}

fn finish(spots: *Spots, access: Access, end: u64) void {
    const spot = spots.getPtr(access.place) orelse return;
    const last = switch (access.kind) {
        .read => &spot.read_end,
        .write => &spot.write_end,
        .add => &spot.add_end,
    };
    last.* = @max(last.*, end);
}

fn root(parents: []u32, start: u32) u32 {
    var at = start;
    while (parents[at] != at) {
        parents[at] = parents[parents[at]];
        at = parents[at];
    }
    return at;
}

fn measure(a: std.mem.Allocator, shape: *Shape, parents: []u32, gas: []const u64) !void {
    const sums = try a.alloc(u64, parents.len);
    const counts = try a.alloc(u32, parents.len);
    @memset(sums, 0);
    @memset(counts, 0);
    for (gas, 0..) |cost, i| {
        const at = root(parents, @intCast(i));
        sums[at] += cost;
        counts[at] += 1;
    }
    for (sums, counts) |sum, count| {
        shape.groups += @intFromBool(count > 0);
        if (sum <= shape.largest_gas) continue;
        shape.largest_gas = sum;
        shape.largest_txs = count;
    }
}

test "groups and chains" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var trace: Trace = .{};
    const hot: Place = .{ .owner = 1, .field = .slot, .key = 7 };
    // Three payments to one balance, then a transaction that reads it, then one that is alone.
    const kinds = [_][]const Kind{ &.{.add}, &.{.add}, &.{.add}, &.{.read}, &.{} };
    var txs: [5]types.Transaction = undefined;
    for (&txs, kinds, 0..) |*tx, list, i| {
        tx.* = .{ .from = @splat(@intCast(i)), .to = null, .gas_limit = 0 };
        const first: u32 = @intCast(trace.accesses.items.len);
        for (list) |kind| try trace.accesses.append(a, .{ .place = hot, .kind = kind });
        try trace.ranges.append(a, .{ .first = first, .end = @intCast(trace.accesses.items.len) });
    }
    const gas = [_]u64{ 10, 10, 10, 5, 1 };
    const exact = try analyze(gpa, &txs, &trace, &gas, .exact);
    const want: Shape = .{ .groups = 2, .largest_txs = 4, .largest_gas = 35, .path_gas = 35, .gas = 36 };
    try std.testing.expectEqual(want, exact);
    const commuting = try analyze(gpa, &txs, &trace, &gas, .commuting);
    try std.testing.expectEqual(@as(u32, 2), commuting.groups);
    try std.testing.expectEqual(@as(u64, 15), commuting.path_gas);
}
