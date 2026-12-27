//! Compile-time configuration of the reference executors, and the clock they share.
//!
//! The options are those of the repository's block benchmark (bench/blocks/main.zig): fused dispatch with the
//! default profile, large schedule caches and no dump tracking. Two differ. The frame gas limit is raised,
//! because a transaction may ask for more than the default 30 million. The loop quota is off, because a
//! reference must not stop a long loop.

const std = @import("std");
const api = @import("api.zig");
const evm = @import("evm");

/// Guillotine's name of a fork.
pub fn hardfork(comptime fork: api.Fork) evm.Hardfork {
    return switch (fork) {
        .cancun => .CANCUN,
        .prague => .PRAGUE,
        .osaka => .OSAKA,
    };
}

/// One thread on the plain in-memory database.
pub fn serial(comptime fork: api.Fork, comptime jit: bool) evm.EvmConfig {
    return .{
        .eips = .{ .hardfork = hardfork(fork) },
        .block_gas_limit = std.math.maxInt(i64),
        .enable_fusion = true,
        .fusion_profile = evm.getBuildConfig().fusion_profile,
        .fusion_trace = false,
        .track_state_dump = false,
        .dispatch_cache_entries = 24576,
        .dispatch_cache_bytes = 1024 * 1024 * 1024,
        .loop_quota = null,
        .tracer_config = .disabled,
        .enable_jit = jit,
        // The batch contains no block-level system calls.
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
    };
}

/// One Block-STM worker. The memory limit is that of the block benchmark: above 64 MiB the frame memory pool
/// is off, whose unmapping interrupts all worker threads.
pub fn worker(comptime fork: api.Fork, comptime jit: bool) evm.EvmConfig {
    var config = serial(fork, jit);
    config.DatabaseType = evm.block.SpeculativeDb;
    config.memory_limit = 128 * 1024 * 1024;
    return config;
}

/// Gives a VM with the native tier its program cache, with the production admission policy. Does nothing for
/// a VM without it.
pub fn configureNative(comptime Vm: type, vm: *Vm) !void {
    if (comptime Vm.JitBridge == void) return;
    const Bridge = Vm.JitBridge;
    if (comptime !Bridge.supported) return error.NativeCodeUnsupported;
    const policy: evm.TierPolicy = .{};
    try policy.validate();
    var cache = Bridge.jit.jit_cache.Config.fromPolicy(policy, Bridge.options);
    // The database stores code under its keccak256.
    cache.content_addressed = true;
    vm.jit_bridge.deinit();
    vm.jit_bridge.cache = try Bridge.jit.JitCache.init(vm.allocator, cache);
}

/// Frames that ran as native code.
pub fn nativeFrames(comptime Vm: type, vm: *const Vm) u64 {
    if (comptime Vm.JitBridge == void) return 0;
    return vm.jit_bridge.stats.native_frames;
}

extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;

/// Monotonic nanoseconds, excluding suspension.
pub fn now() u64 {
    if (@import("builtin").os.tag == .macos) return clock_gettime_nsec_np(8);
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// A stopwatch that can be paused.
pub const Clock = struct {
    total: u64 = 0,
    since: u64,

    pub fn start() Clock {
        return .{ .since = now() };
    }

    pub fn pause(self: *Clock) void {
        self.total += now() - self.since;
    }

    pub fn proceed(self: *Clock) void {
        self.since = now();
    }

    pub fn stop(self: *Clock) u64 {
        self.pause();
        return self.total;
    }
};
