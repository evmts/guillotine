//! Types shared by the fuzz and invariant campaigns: run options and the
//! per-test tally that each worker fills and the runner merges.
const std = @import("std");

pub const Options = struct {
    /// Runs of each `test*` function that takes parameters.
    fuzz_runs: u64 = 256,
    /// Call sequences generated for each `invariant*` function.
    invariant_runs: u64 = 256,
    /// Calls in each invariant sequence.
    depth: u32 = 500,
    threads: u32 = 1,
    seed: u64 = 0,
    /// Run hot code on the Tier 2 native JIT.
    jit: bool = true,
    /// Accounts an invariant campaign sends calls from (1 to `engine.max_senders`).
    senders: u8 = 4,
    /// Executions one counterexample shrink may spend.
    shrink_limit: u32 = 4096,
    /// `vm.assume` rejections tolerated per worker before a fuzz test fails.
    max_rejects: u64 = 65_536,
    match_test: ?[]const u8 = null,
    match_contract: ?[]const u8 = null,
};

pub const Status = enum { pass, fail, unsupported };

pub const Tally = struct {
    status: Status = .pass,
    /// Completed fuzz runs or invariant sequences.
    runs: u64 = 0,
    /// Inputs discarded by `vm.assume`.
    rejects: u64 = 0,
    /// Invariant campaigns: calls made into target contracts.
    calls: u64 = 0,
    /// Invariant campaigns: target calls that reverted.
    reverts: u64 = 0,
    /// Top-level EVM executions, including shrinking and invariant checks.
    execs: u64 = 0,
    gas_sum: u128 = 0,
    gas_min: u64 = std.math.maxInt(u64),
    gas_max: u64 = 0,
    gas_samples: u64 = 0,
    reason: []const u8 = "",
    counterexample: []const u8 = "",

    pub fn recordGas(self: *Tally, gas: u64) void {
        self.gas_sum += gas;
        self.gas_min = @min(self.gas_min, gas);
        self.gas_max = @max(self.gas_max, gas);
        self.gas_samples += 1;
    }

    pub fn meanGas(self: *const Tally) u64 {
        if (self.gas_samples == 0) return 0;
        return @intCast(self.gas_sum / self.gas_samples);
    }

    /// Record a terminal verdict. `reason` and `counterexample` are copied into `keep`.
    pub fn settle(
        self: *Tally,
        keep: std.mem.Allocator,
        status: Status,
        reason: []const u8,
        counterexample: []const u8,
    ) !void {
        self.status = status;
        self.reason = try keep.dupe(u8, reason);
        self.counterexample = try keep.dupe(u8, counterexample);
    }

    /// Fold another worker's tally into this one. The first verdict that is not
    /// a pass wins, so the merged result does not depend on thread timing.
    pub fn merge(self: *Tally, other: Tally) void {
        self.runs += other.runs;
        self.rejects += other.rejects;
        self.calls += other.calls;
        self.reverts += other.reverts;
        self.execs += other.execs;
        self.gas_sum += other.gas_sum;
        self.gas_min = @min(self.gas_min, other.gas_min);
        self.gas_max = @max(self.gas_max, other.gas_max);
        self.gas_samples += other.gas_samples;
        if (self.status == .pass and other.status != .pass) {
            self.status = other.status;
            self.reason = other.reason;
            self.counterexample = other.counterexample;
        }
    }
};

/// The number of `total` runs that `worker` of `threads` executes.
pub fn share(total: u64, threads: u32, worker: u32) u64 {
    const base = total / threads;
    return base + @intFromBool(worker < total % threads);
}

/// Seed of one worker's generator for one test, independent of scheduling.
pub fn streamSeed(seed: u64, worker: u32, slot: usize) u64 {
    var key: [12]u8 = undefined;
    std.mem.writeInt(u32, key[0..4], worker, .little);
    std.mem.writeInt(u64, key[4..12], slot, .little);
    return std.hash.Wyhash.hash(seed, &key);
}

test "share splits runs across workers without losing any" {
    var total: u64 = 0;
    for (0..8) |worker| total += share(1003, 8, @intCast(worker));
    try std.testing.expectEqual(@as(u64, 1003), total);
    try std.testing.expectEqual(@as(u64, 126), share(1003, 8, 0));
    try std.testing.expectEqual(@as(u64, 125), share(1003, 8, 7));
    try std.testing.expectEqual(@as(u64, 0), share(3, 8, 5));
}

test "merge sums counters and keeps the first failing verdict" {
    var merged = Tally{};
    var passing = Tally{ .runs = 5 };
    passing.recordGas(100);
    merged.merge(passing);
    merged.merge(.{ .runs = 1, .status = .fail, .reason = "first" });
    merged.merge(.{ .runs = 2, .status = .unsupported, .reason = "second" });
    try std.testing.expectEqual(@as(u64, 8), merged.runs);
    try std.testing.expectEqual(Status.fail, merged.status);
    try std.testing.expectEqualStrings("first", merged.reason);
    try std.testing.expectEqual(@as(u64, 100), merged.meanGas());
}

test "streamSeed differs per worker and per test slot" {
    try std.testing.expect(streamSeed(1, 0, 0) != streamSeed(1, 1, 0));
    try std.testing.expect(streamSeed(1, 0, 0) != streamSeed(1, 0, 1));
    try std.testing.expectEqual(streamSeed(9, 3, 4), streamSeed(9, 3, 4));
}
