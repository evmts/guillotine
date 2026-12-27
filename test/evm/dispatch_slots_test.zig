//! Keep a linear occupancy list independent of the cache's packed words.
const std = @import("std");
const testing = std.testing;
const evm = @import("evm");
const Cache = evm.Evm(.{}).DispatchCache;

fn check(slots: *const Cache.FreeSlots, expected: []const bool) !void {
    try testing.expectEqual(std.mem.indexOfScalar(bool, expected, true), slots.lowest());
    var count: usize = 0;
    for (expected, 0..) |free, index| {
        try testing.expectEqual(free, slots.isFree(index));
        count += @intFromBool(free);
    }
    try testing.expectEqual(count, slots.count());
}

pub fn exercise() !void {
    const size = Cache.max_entries;
    var slots = Cache.FreeSlots.initFull();
    var free: [size]bool = @splat(true);
    try check(&slots, &free);
    // Take all slots in ascending order. No extra bits can be visible.
    for (0..size) |i| {
        slots.take(i);
        free[i] = false;
        try check(&slots, &free);
    }
    var prng = std.Random.DefaultPrng.init(0x9a7447d1);
    for (0..4096) |_| {
        const index = prng.random().uintLessThan(usize, size);
        if (free[index]) slots.take(index) else slots.release(index);
        free[index] = !free[index];
        try check(&slots, &free);
    }
    // Cover partial final words independently of the default cache size.
    for (0..258) |capacity| {
        for (0..6) |index| {
            const bits = evm.verified_ops.slotBitmapFullWord(capacity, index);
            var expected: u64 = 0;
            for (0..64) |bit| {
                if (64 * index + bit < capacity) expected |= @as(u64, 1) << @intCast(bit);
            }
            try testing.expectEqual(expected, bits);
        }
    }
}

test "dispatch slots follow occupancy through saturation and arbitrary release order" {
    try exercise();
}
