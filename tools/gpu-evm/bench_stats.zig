//! Order statistics of repeated measurements.
const std = @import("std");

pub const Summary = struct {
    median: u64 = 0,
    min: u64 = 0,
    p05: u64 = 0,
    p95: u64 = 0,

    /// Sorts `values`.
    pub fn of(values: []u64) Summary {
        if (values.len == 0) return .{};
        std.mem.sort(u64, values, {}, std.sort.asc(u64));
        return .{
            .median = rank(values, 50),
            .min = values[0],
            .p05 = rank(values, 5),
            .p95 = rank(values, 95),
        };
    }

    /// Linear interpolation between the two closest ranks.
    fn rank(sorted: []const u64, percent: u64) u64 {
        const scaled = (sorted.len - 1) * percent;
        const low = sorted[scaled / 100];
        const high = sorted[@min(scaled / 100 + 1, sorted.len - 1)];
        return low + (high - low) * (scaled % 100) / 100;
    }
};

/// `count` events in `ns` nanoseconds as a rate per second.
pub fn rate(count: u64, ns: u64) f64 {
    if (ns == 0) return 0;
    return @as(f64, @floatFromInt(count)) * 1e9 / @as(f64, @floatFromInt(ns));
}

test "percentiles interpolate" {
    var values = [_]u64{ 50, 10, 40, 20, 30 };
    const s: Summary = .of(&values);
    try std.testing.expectEqual(@as(u64, 30), s.median);
    try std.testing.expectEqual(@as(u64, 10), s.min);
    try std.testing.expectEqual(@as(u64, 12), s.p05);
    try std.testing.expectEqual(@as(u64, 48), s.p95);
    var one = [_]u64{7};
    try std.testing.expectEqual(@as(u64, 7), Summary.of(&one).p95);
}
