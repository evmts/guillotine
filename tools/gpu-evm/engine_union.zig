//! Lock-free union-find over transaction or group numbers. The root of a set is its smallest member,
//! whatever the order of the unions was.
const std = @import("std");

/// Follows the parents to the root and halves the path on the way.
pub fn find(parent: []u32, start: u32) u32 {
    var x = start;
    while (true) {
        const p = @atomicLoad(u32, &parent[x], .monotonic);
        if (p == x) return x;
        const above = @atomicLoad(u32, &parent[p], .monotonic);
        if (above != p) _ = @cmpxchgWeak(u32, &parent[x], p, above, .monotonic, .monotonic);
        x = above;
    }
}

/// Joins two sets. Returns false when they were one set already.
pub fn join(parent: []u32, a: u32, b: u32) bool {
    var x = find(parent, a);
    var y = find(parent, b);
    while (x != y) {
        if (x < y) std.mem.swap(u32, &x, &y);
        // x is the larger root; it goes below y unless another thread moved it first.
        if (@cmpxchgStrong(u32, &parent[x], x, y, .monotonic, .monotonic) == null) return true;
        x = find(parent, x);
        y = find(parent, y);
    }
    return false;
}

test "the root is the smallest member" {
    var parent: [10]u32 = undefined;
    for (&parent, 0..) |*p, i| p.* = @intCast(i);
    try std.testing.expect(join(&parent, 7, 3));
    try std.testing.expect(join(&parent, 9, 7));
    try std.testing.expect(join(&parent, 4, 5));
    try std.testing.expect(!join(&parent, 9, 3));
    try std.testing.expect(join(&parent, 5, 9));
    for ([_]u32{ 3, 4, 5, 7, 9 }) |n| try std.testing.expectEqual(@as(u32, 3), find(&parent, n));
    try std.testing.expectEqual(@as(u32, 8), find(&parent, 8));
}
