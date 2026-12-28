//! Tier promotion policy: when code leaves the interpreter tiers (Tier 0/1) for
//! Tier 2 native code, how large a contract may be, and where it compiles.
//!
//! `TierPolicy` is plain data. `EvmConfig.tier_policy` fixes it at comptime for
//! an `Evm` type, so a chain picks its policy once:
//!
//! ```zig
//! const BaseEvm = Evm(.{ .enable_jit = true, .tier_policy = .{
//!     .admission = .self_gas,
//!     .gas_min = 200_000,
//!     .compile = .{ .background = 2 },
//! } });
//! ```
//!
//! The same struct is a runtime value for tools that sweep policies on one
//! binary (`bench/blocks`): `jit_cache.Config.fromPolicy` is the only place a
//! policy becomes a cache configuration.

const std = @import("std");
const builtin = @import("builtin");

/// What a contract must accumulate in Tier 0/1 before it compiles.
pub const AdmissionPolicy = enum {
    /// Invocation count: compile on the call reaching
    /// `call_threshold + code.len / bytes_per_hit`.
    call_count,
    /// Deterministic work: accumulate decayed exclusive gas executed in Tier 0/1
    /// and compile once it reaches
    /// `gas_min + gas_per_byte * max(code.len, compile_floor_bytes)`, or a quarter
    /// of it with background compilation. The same block promotes the same contracts
    /// on every host.
    self_gas,
    /// Measured work: accumulate decayed exclusive interpreter ticks
    /// (`rdtsc`/`cntvct_el0`) and compile once they reach
    /// `ski_mult_x10 / 10` times the compile time estimated for `code.len`,
    /// calibrated from this host's own compilations. With background
    /// compilation the multiplier is `async_ski_mult_x10`.
    ski_rental_ticks,
};

/// Where a promoted contract compiles.
pub const CompileMode = union(enum) {
    /// On the executing thread, before it runs a call of a contract that has
    /// reached its threshold.
    sync,
    /// On this many background threads (1 to 8). The interpreter keeps running
    /// the contract until the native code is installed.
    background: u8,

    pub fn workers(self: CompileMode) u8 {
        return switch (self) {
            .sync => 0,
            .background => |n| n,
        };
    }
};

/// Largest `background` worker count (`async_compiler.max_workers`).
pub const max_background_workers = 8;

pub const TierPolicy = struct {
    /// What a contract must accumulate before it compiles. Defaults to
    /// deterministic `.self_gas` so consensus nodes promote identical contracts
    /// without depending on host tick counters; `.ski_rental_ticks` remains
    /// available as an explicit opt-in for single-host profiling/benchmarks.
    admission: AdmissionPolicy = .self_gas,

    /// Calls of one code hash before it may compile. 0 or 1 compiles every
    /// eligible contract on first use, whatever `admission` says. In the work
    /// modes a contract needs `call_threshold - 1` completed calls as well as
    /// its work budget.
    call_threshold: u32 = 2,

    /// `.call_count` only: one extra required call per this many bytecode
    /// bytes (0 = no size scaling).
    bytes_per_hit: u32 = 0,

    /// `.call_count` only: credit `min(gas >> shift, 1024)` extra hits per
    /// interpreted frame (0 = pure call counting).
    gas_weight_shift: u6 = 0,

    /// `.self_gas`: exclusive Tier 0/1 gas a contract of any size must burn.
    gas_min: u64 = 500_000,

    /// `.self_gas`: additional exclusive gas required per bytecode byte.
    gas_per_byte: u64 = 512,

    /// `.ski_rental_ticks`: break-even multiplier in tenths (`30` compiles once
    /// interpreted time reaches 3.0 times the estimated compile time).
    ski_mult_x10: u32 = 30,

    /// `.ski_rental_ticks` with background compilation: multiplier in tenths
    /// (`2` promotes at 0.2 times the estimated compile time; the executing
    /// thread never stalls on a compile, so promoting early costs it nothing).
    async_ski_mult_x10: u32 = 2,

    /// Work modes: bytecode length floor for the compile-cost estimate, so a
    /// tiny contract cannot compile on trivial work.
    compile_floor_bytes: u32 = 512,

    /// Shortest bytecode that may compile. Forwarding proxies and stubs below
    /// it run faster interpreted. Ignored when `call_threshold <= 1`.
    min_code_bytes: u32 = 256,

    /// Longest bytecode that may compile (0 = the backend's own limit). Bounds
    /// the worst single compile pause in `.sync` mode.
    max_code_bytes: u32 = 0,

    /// Compiled programs kept per `Evm`; a hotter candidate replaces the
    /// coldest unpinned entry.
    cache_capacity: usize = 2048,

    /// Budget on live native code bytes per `Evm` (0 = unbounded).
    max_native_bytes: usize = 0,

    /// Where a promoted contract compiles. An eager policy and a
    /// single-threaded target always compile synchronously. `.sync` is the
    /// default: on one core a background worker takes its time from the
    /// executing thread (see `background`).
    compile: CompileMode = .sync,

    /// Share one parameterized native template across contracts that differ
    /// only in `PUSH32` immutables or CBOR metadata (pool clones, vaults,
    /// factory clones). Off for an eager policy.
    enable_templates: bool = false,

    /// Tier 3 (LLVM, `src/jit/tier3`): runs of a Tier 2 program before LLVM
    /// recompiles it. 0 turns Tier 3 off. Only a build with `-Dllvm-jit=true`
    /// reads the three Tier 3 fields.
    llvm_threshold: u32 = 0,

    /// Background compile threads for Tier 3. 0 compiles on the executing
    /// thread, at the run that crosses `llvm_threshold`.
    llvm_workers: u8 = 0,

    /// Compile with LLVM instead of Tier 2 when code is admitted.
    llvm_standalone: bool = false,

    /// For a host with a spare core per `Evm`: one background compile thread
    /// and clone templates. Measured against the
    /// default on mainnet blocks 26,498,000 to 26,498,999 pinned to ONE core
    /// (2026-12-06, EPYC 7443P): Cold 8% to 9% slower, Realistic Warm within 2%,
    /// steady passes 1% to 4% faster. With a core of its own for the worker it
    /// measured faster on a 200-block range (commit 77d14db9).
    pub const background: TierPolicy = .{ .compile = .{ .background = 1 }, .enable_templates = true };

    /// Compile every eligible contract on its first call.
    pub const eager: TierPolicy = .{
        .admission = .call_count,
        .call_threshold = 1,
        .min_code_bytes = 0,
        .compile = .sync,
        .enable_templates = false,
    };

    /// Compile on the `threshold`-th call, inside that call, with no size floor
    /// and no work budget: the same calls run natively on every host.
    pub fn callCount(threshold: u32) TierPolicy {
        return .{ .admission = .call_count, .call_threshold = threshold, .min_code_bytes = 0, .compile = .sync };
    }

    /// True when every eligible contract compiles on first use.
    pub fn isEager(self: TierPolicy) bool {
        return self.call_threshold <= 1;
    }

    /// The admission mode in force: eager policies count calls.
    pub fn effectiveAdmission(self: TierPolicy) AdmissionPolicy {
        return if (self.isEager()) .call_count else self.admission;
    }

    /// The size floor in force: eager policies have none.
    pub fn effectiveMinCodeBytes(self: TierPolicy) u32 {
        return if (self.isEager()) 0 else self.min_code_bytes;
    }

    /// Background compile threads in force: none for an eager policy or on a
    /// single-threaded target.
    pub fn effectiveWorkers(self: TierPolicy) u8 {
        if (builtin.single_threaded or self.isEager()) return 0;
        return self.compile.workers();
    }

    /// True when uncompiled frames must report exclusive work.
    pub fn tracksWork(self: TierPolicy) bool {
        return self.effectiveAdmission() != .call_count;
    }

    /// True when uncompiled frames must read the tick counter.
    pub fn tracksTicks(self: TierPolicy) bool {
        return self.effectiveAdmission() == .ski_rental_ticks;
    }

    /// True when a contract of `code_len` bytes may ever compile under this
    /// policy (the backend applies its own limits on top).
    pub fn admitsCodeLen(self: TierPolicy, code_len: usize) bool {
        if (code_len == 0) return false;
        if (code_len < self.effectiveMinCodeBytes()) return false;
        return self.max_code_bytes == 0 or code_len <= self.max_code_bytes;
    }

    pub const Invalid = error{
        ZeroCacheCapacity,
        TooManyBackgroundWorkers,
        ZeroBackgroundWorkers,
        MinCodeAboveMaxCode,
        ZeroSkiMultiplier,
    };

    /// Reject a policy that can never promote or cannot run on this target.
    pub fn validate(self: TierPolicy) Invalid!void {
        if (self.cache_capacity == 0) return error.ZeroCacheCapacity;
        switch (self.compile) {
            .sync => {},
            .background => |n| {
                if (n == 0) return error.ZeroBackgroundWorkers;
                if (n > max_background_workers) return error.TooManyBackgroundWorkers;
            },
        }
        const floor = self.effectiveMinCodeBytes();
        if (self.max_code_bytes != 0 and floor > self.max_code_bytes) return error.MinCodeAboveMaxCode;
        if (self.effectiveAdmission() == .ski_rental_ticks and self.ski_mult_x10 == 0) return error.ZeroSkiMultiplier;
    }

    /// `validate` as a compile error, for `EvmConfig`.
    pub fn validateComptime(comptime self: TierPolicy) void {
        self.validate() catch |err| @compileError("invalid EvmConfig.tier_policy: " ++ @errorName(err));
    }
};

const testing = std.testing;

test "TierPolicy default is work-based, deterministic, synchronous, template-free and valid" {
    const policy: TierPolicy = .{};
    try policy.validate();
    try testing.expectEqual(AdmissionPolicy.self_gas, policy.effectiveAdmission());
    try testing.expect(policy.tracksWork());
    try testing.expect(!policy.tracksTicks());
    try testing.expect(!policy.isEager());
    try testing.expectEqual(@as(u8, 0), policy.effectiveWorkers());
    try testing.expect(!policy.enable_templates);
    try testing.expectEqual(@as(usize, 2048), policy.cache_capacity);
}

test "TierPolicy background preset adds one worker and clone templates to the default" {
    const policy = TierPolicy.background;
    try policy.validate();
    try testing.expectEqual(AdmissionPolicy.self_gas, policy.effectiveAdmission());
    try testing.expectEqual(@as(u8, 1), policy.compile.workers());
    try testing.expectEqual(@as(u8, if (builtin.single_threaded) 0 else 1), policy.effectiveWorkers());
    try testing.expect(policy.enable_templates);
    try testing.expectEqual(@as(u32, 2), policy.async_ski_mult_x10);
}

test "TierPolicy eager forces call counting with no size floor" {
    const policy: TierPolicy = .{ .admission = .ski_rental_ticks, .call_threshold = 0, .min_code_bytes = 256 };
    try testing.expect(policy.isEager());
    try testing.expectEqual(AdmissionPolicy.call_count, policy.effectiveAdmission());
    try testing.expectEqual(@as(u32, 0), policy.effectiveMinCodeBytes());
    try testing.expect(!policy.tracksWork());
    try testing.expect(!policy.tracksTicks());
    try testing.expect(policy.admitsCodeLen(1));
    try testing.expect(TierPolicy.eager.isEager());
    // An eager policy compiles inside the first call, whatever `compile` says.
    var background_eager = TierPolicy.eager;
    background_eager.compile = .{ .background = 4 };
    try testing.expectEqual(@as(u8, 0), background_eager.effectiveWorkers());
}

test "TierPolicy admitsCodeLen applies both size bounds" {
    const policy: TierPolicy = .{ .min_code_bytes = 100, .max_code_bytes = 1000 };
    try testing.expect(!policy.admitsCodeLen(0));
    try testing.expect(!policy.admitsCodeLen(99));
    try testing.expect(policy.admitsCodeLen(100));
    try testing.expect(policy.admitsCodeLen(1000));
    try testing.expect(!policy.admitsCodeLen(1001));
    const unbounded: TierPolicy = .{ .min_code_bytes = 100 };
    try testing.expect(unbounded.admitsCodeLen(1 << 20));
}

test "TierPolicy validate rejects policies that cannot run" {
    try testing.expectError(error.ZeroCacheCapacity, (TierPolicy{ .cache_capacity = 0 }).validate());
    try testing.expectError(error.ZeroBackgroundWorkers, (TierPolicy{ .compile = .{ .background = 0 } }).validate());
    try testing.expectError(error.TooManyBackgroundWorkers, (TierPolicy{ .compile = .{ .background = 9 } }).validate());
    const inverted: TierPolicy = .{ .min_code_bytes = 512, .max_code_bytes = 256 };
    try testing.expectError(error.MinCodeAboveMaxCode, inverted.validate());
    try testing.expectError(
        error.ZeroSkiMultiplier,
        (TierPolicy{ .admission = .ski_rental_ticks, .ski_mult_x10 = 0 }).validate(),
    );
    // An eager policy ignores the floor and the multiplier, so neither can invalidate it.
    try (TierPolicy{ .call_threshold = 1, .min_code_bytes = 512, .max_code_bytes = 256, .ski_mult_x10 = 0 }).validate();
    try (TierPolicy{ .compile = .{ .background = 8 } }).validate();
}

test "TierPolicy callCount keeps the legacy threshold semantics" {
    const policy = TierPolicy.callCount(256);
    try policy.validate();
    try testing.expectEqual(AdmissionPolicy.call_count, policy.effectiveAdmission());
    try testing.expectEqual(@as(u32, 256), policy.call_threshold);
    try testing.expectEqual(@as(u8, 0), policy.effectiveWorkers());
    try testing.expect(policy.admitsCodeLen(1));
}
