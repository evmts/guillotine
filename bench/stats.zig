const std = @import("std");

pub const Stats = struct {
    median_ns: f64,
    mean_ns: f64,
    min_ns: u64,
    max_ns: u64,
    p25_ns: u64,
    p75_ns: u64,
    iqr_ns: u64,
    p95_ns: u64,
    ops_per_sec: f64,
    mgas_per_sec: f64,
};

/// Samples are full EVM invocations. Sort only after measurement. Quantiles use
/// nearest rank; median averages the two central observations for even N.
pub fn summarize(samples: []u64, operations: u32, gas: u64) !Stats {
    if (samples.len == 0 or operations == 0) return error.EmptySamples;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var sum: u128 = 0;
    for (samples) |sample| sum += sample;
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples.len));
    if (mean == 0 or !std.math.isFinite(mean)) return error.TimerResolution;
    const mid = samples.len / 2;
    const median = if (samples.len % 2 == 0)
        (@as(f64, @floatFromInt(samples[mid - 1])) + @as(f64, @floatFromInt(samples[mid]))) / 2
    else
        @as(f64, @floatFromInt(samples[mid]));
    const p25 = samples[samples.len / 4];
    const p75 = samples[(samples.len * 3) / 4];
    const ops_per_sec = @as(f64, @floatFromInt(operations)) * 1e9 / mean;
    const mgas_per_sec = @as(f64, @floatFromInt(gas)) * 1e3 / mean;
    if (!std.math.isFinite(median) or !std.math.isFinite(ops_per_sec) or !std.math.isFinite(mgas_per_sec)) {
        return error.NonFiniteStats;
    }
    return .{
        .median_ns = median,
        .mean_ns = mean,
        .min_ns = samples[0],
        .max_ns = samples[samples.len - 1],
        .p25_ns = p25,
        .p75_ns = p75,
        .iqr_ns = p75 - p25,
        .p95_ns = samples[(samples.len * 95 + 99) / 100 - 1],
        .ops_per_sec = ops_per_sec,
        .mgas_per_sec = mgas_per_sec,
    };
}

/// Geometric mean over strictly positive finite ratios; returns error if none.
pub fn geomean(values: []const f64) !f64 {
    var log_sum: f64 = 0;
    var count: usize = 0;
    for (values) |v| {
        if (!std.math.isFinite(v) or v <= 0) return error.InvalidRatio;
        log_sum += @log(v);
        count += 1;
    }
    if (count == 0) return error.EmptySamples;
    const res = @exp(log_sum / @as(f64, @floatFromInt(count)));
    if (!std.math.isFinite(res)) return error.NonFiniteStats;
    return res;
}

test "statistics use even median, quartiles, IQR, nearest-rank p95, and explicit operation count" {
    var samples = [_]u64{ 40, 10, 30, 20 };
    const result = try summarize(&samples, 2, 100);
    try std.testing.expectEqual(@as(f64, 25), result.median_ns);
    try std.testing.expectEqual(@as(f64, 25), result.mean_ns);
    try std.testing.expectEqual(@as(u64, 10), result.min_ns);
    try std.testing.expectEqual(@as(u64, 40), result.max_ns);
    try std.testing.expectEqual(@as(u64, 20), result.p25_ns);
    try std.testing.expectEqual(@as(u64, 40), result.p75_ns);
    try std.testing.expectEqual(@as(u64, 20), result.iqr_ns);
    try std.testing.expectEqual(@as(u64, 40), result.p95_ns);
    try std.testing.expectEqual(@as(f64, 80_000_000), result.ops_per_sec);
    try std.testing.expectEqual(@as(f64, 4000), result.mgas_per_sec);
}

test "statistics reject empty and zero duration samples and validate geomean" {
    var empty: [0]u64 = .{};
    try std.testing.expectError(error.EmptySamples, summarize(&empty, 1, 1));
    var zero = [_]u64{0};
    try std.testing.expectError(error.TimerResolution, summarize(&zero, 1, 1));
    var one = [_]u64{7};
    const result = try summarize(&one, 1, 0);
    try std.testing.expectEqual(@as(f64, 7), result.median_ns);
    try std.testing.expectEqual(@as(u64, 7), result.p95_ns);
    try std.testing.expectEqual(@as(u64, 0), result.iqr_ns);

    try std.testing.expectApproxEqAbs(@as(f64, 2.0), try geomean(&.{ 1.0, 4.0 }), 1e-12);
    try std.testing.expectError(error.EmptySamples, geomean(&.{}));
    try std.testing.expectError(error.InvalidRatio, geomean(&.{ 1.0, 0.0 }));
    try std.testing.expectError(error.InvalidRatio, geomean(&.{ 1.0, std.math.nan(f64) }));
}
