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
    p99_ns: u64,
    mad_ns: f64,
    stddev_ns: f64,
    cv_pct: f64,
    ops_per_sec: f64,
    mgas_per_sec: f64,
};

fn sortedMedian(sorted: []const u64) f64 {
    const mid = sorted.len / 2;
    return if (sorted.len % 2 == 0)
        (@as(f64, @floatFromInt(sorted[mid - 1])) + @as(f64, @floatFromInt(sorted[mid]))) / 2.0
    else
        @as(f64, @floatFromInt(sorted[mid]));
}

fn nearestRank(sorted: []const u64, pct: usize) u64 {
    const idx = (sorted.len * pct + 99) / 100 - 1;
    return sorted[@min(idx, sorted.len - 1)];
}

/// Samples are full EVM invocations. Sort only after measurement. Quantiles
/// (p95/p99) use nearest rank; median averages the two central observations for
/// even N; MAD (median absolute deviation), IQR, stddev, and CV% quantify run
/// noise so A/B benchmark gates can distinguish real speedups from jitter.
pub fn summarize(samples: []u64, operations: u32, gas: u64) !Stats {
    if (samples.len == 0 or operations == 0) return error.EmptySamples;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var sum: u128 = 0;
    for (samples) |sample| sum += sample;
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples.len));
    if (mean == 0 or !std.math.isFinite(mean)) return error.TimerResolution;
    const median = sortedMedian(samples);
    const p25 = samples[samples.len / 4];
    const p75 = samples[(samples.len * 3) / 4];
    const iqr_u64 = p75 - p25;
    const ops_per_sec = @as(f64, @floatFromInt(operations)) * 1e9 / mean;
    const mgas_per_sec = @as(f64, @floatFromInt(gas)) * 1e3 / mean;
    if (!std.math.isFinite(median) or !std.math.isFinite(ops_per_sec) or !std.math.isFinite(mgas_per_sec)) {
        return error.NonFiniteStats;
    }

    // Sample variance & standard deviation (Bessel-corrected for N >= 2).
    var sq_sum: f64 = 0.0;
    for (samples) |sample| {
        const diff = @as(f64, @floatFromInt(sample)) - mean;
        sq_sum += diff * diff;
    }
    const variance = if (samples.len > 1) sq_sum / @as(f64, @floatFromInt(samples.len - 1)) else 0.0;
    const stddev = @sqrt(variance);
    const cv_pct = (stddev / mean) * 100.0;

    // Median absolute deviation (exact in-place stack sort for <= 1024 samples;
    // falls back to half-IQR for huge sample counts without allocating).
    var mad: f64 = @as(f64, @floatFromInt(iqr_u64)) * 0.5;
    if (samples.len <= 1024) {
        var devs: [1024]f64 = undefined;
        for (samples, 0..) |sample, i| {
            devs[i] = @abs(@as(f64, @floatFromInt(sample)) - median);
        }
        const dev_slice = devs[0..samples.len];
        std.mem.sort(f64, dev_slice, {}, std.sort.asc(f64));
        const mid = dev_slice.len / 2;
        mad = if (dev_slice.len % 2 == 0)
            (dev_slice[mid - 1] + dev_slice[mid]) / 2.0
        else
            dev_slice[mid];
    }

    return .{
        .median_ns = median,
        .mean_ns = mean,
        .min_ns = samples[0],
        .max_ns = samples[samples.len - 1],
        .p25_ns = p25,
        .p75_ns = p75,
        .iqr_ns = iqr_u64,
        .p95_ns = nearestRank(samples, 95),
        .p99_ns = nearestRank(samples, 99),
        .mad_ns = mad,
        .stddev_ns = stddev,
        .cv_pct = cv_pct,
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

test "statistics use even median, quartiles, IQR, nearest-rank p95/p99, MAD, stddev, and CV%" {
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
    try std.testing.expectEqual(@as(u64, 40), result.p99_ns);
    try std.testing.expectEqual(@as(f64, 10), result.mad_ns);
    try std.testing.expect(result.stddev_ns > 12.9 and result.stddev_ns < 12.92);
    try std.testing.expect(result.cv_pct > 51.6 and result.cv_pct < 51.7);
    try std.testing.expectEqual(@as(f64, 80_000_000), result.ops_per_sec);
    try std.testing.expectEqual(@as(f64, 4000), result.mgas_per_sec);
}

test "statistics report zero dispersion on constant samples and handle outliers via MAD" {
    var constant = [_]u64{ 100, 100, 100, 100, 100 };
    const c_res = try summarize(&constant, 10, 50);
    try std.testing.expectEqual(@as(f64, 100), c_res.median_ns);
    try std.testing.expectEqual(@as(u64, 0), c_res.iqr_ns);
    try std.testing.expectEqual(@as(f64, 0), c_res.mad_ns);
    try std.testing.expectEqual(@as(f64, 0), c_res.stddev_ns);
    try std.testing.expectEqual(@as(f64, 0), c_res.cv_pct);

    // One massive spike leaves median and MAD stable while stddev/max detect the tail.
    var spiky = [_]u64{ 100, 101, 100, 99, 100, 101, 50_000 };
    const s_res = try summarize(&spiky, 1, 0);
    try std.testing.expectEqual(@as(f64, 100), s_res.median_ns);
    try std.testing.expectEqual(@as(f64, 1), s_res.mad_ns);
    try std.testing.expectEqual(@as(u64, 50_000), s_res.max_ns);
    try std.testing.expect(s_res.cv_pct > 100.0);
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
    try std.testing.expectEqual(@as(u64, 7), result.p99_ns);
    try std.testing.expectEqual(@as(u64, 0), result.iqr_ns);
    try std.testing.expectEqual(@as(f64, 0), result.stddev_ns);

    try std.testing.expectApproxEqAbs(@as(f64, 2.0), try geomean(&.{ 1.0, 4.0 }), 1e-12);
    try std.testing.expectError(error.EmptySamples, geomean(&.{}));
    try std.testing.expectError(error.InvalidRatio, geomean(&.{ 1.0, 0.0 }));
    try std.testing.expectError(error.InvalidRatio, geomean(&.{ 1.0, std.math.nan(f64) }));
}
