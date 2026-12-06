pub const FusionProfile = @import("opcodes/fusion_profile.zig").FusionProfile;
pub const FusionMask = @import("opcodes/fusion_profile.zig").FusionMask;
const std = @import("std");
const builtin = @import("builtin");
const FrameConfig = @import("frame/frame_config.zig").FrameConfig;
const Eips = @import("eips_and_hardforks/eips.zig").Eips;
const EipOverride = @import("eips_and_hardforks/eips.zig").EipOverride;
const Hardfork = @import("eips_and_hardforks/eips.zig").Hardfork;
const primitives = @import("voltaire");
const Address = primitives.Address;
const SafetyCounter = @import("internal/safety_counter.zig").SafetyCounter;
const Mode = @import("internal/safety_counter.zig").Mode;

/// Custom precompile implementation
pub const PrecompileOverride = struct {
    address: Address,
    execute: *const fn (allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!PrecompileOutput,
};

/// Runtime precompile override with an opaque host context pointer.
/// Lets embedders (e.g. ZEVM Hardhat console.log, Foundry cheatcodes, L2 hosts)
/// attach per-instance or per-call precompile overrides without thread-local globals.
pub const RuntimePrecompileOverride = struct {
    address: Address,
    context: ?*anyopaque = null,
    execute: *const fn (
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        input: []const u8,
        gas_limit: u64,
    ) anyerror!PrecompileOutput,
};

/// Precompile output result (duplicated here to avoid circular dependency)
pub const PrecompileOutput = struct {
    output: []const u8,
    gas_used: u64,
    success: bool,
};

/// Call kind observed by a stateful native precompile.
pub const StatefulCallKind = enum { call, staticcall, delegatecall, callcode };

/// Execution outcome of a stateful native precompile.
pub const StatefulPrecompileStatus = enum { success, revert, halt };

/// Result of a stateful native precompile invocation.
pub const StatefulPrecompileOutput = struct {
    status: StatefulPrecompileStatus,
    gas_used: u64,
    refund: i64 = 0,
    output: []const u8 = &.{},
};

/// Storage slot read returned by `StatefulHost.sload`.
pub const StatefulSlotRead = struct {
    value: u256,
    original: u256,
    is_cold: bool,
};

/// Account existence/code read returned by `StatefulHost.account_has_code`.
pub const StatefulAccountRead = struct {
    has_code: bool,
    is_cold: bool,
};

/// Snapshot handle pairing EVM journal, database, access list, logs, and refund checkpoints.
pub const StatefulSnapshot = struct {
    journal_id: u64,
    db_depth: usize,
    logs_len: usize,
    refund: u64,
};

/// Host operations exposed to stateful native precompiles (e.g. Base Beryl+ precompiles).
pub const StatefulHost = struct {
    context: *anyopaque,
    sload: *const fn (ctx: *anyopaque, address: Address, slot: u256) anyerror!StatefulSlotRead,
    sstore: *const fn (ctx: *anyopaque, address: Address, slot: u256, value: u256) anyerror!void,
    tload: *const fn (ctx: *anyopaque, address: Address, slot: u256) anyerror!u256,
    tstore: *const fn (ctx: *anyopaque, address: Address, slot: u256, value: u256) anyerror!void,
    account_has_code: *const fn (ctx: *anyopaque, address: Address) anyerror!StatefulAccountRead,
    install_marker: *const fn (ctx: *anyopaque, address: Address, code: []const u8) anyerror!bool,
    emit_log: *const fn (ctx: *anyopaque, address: Address, topics: []const u256, data: []const u8) anyerror!void,
    create_snapshot: *const fn (ctx: *anyopaque) anyerror!StatefulSnapshot,
    revert_snapshot: *const fn (ctx: *anyopaque, snap: StatefulSnapshot) anyerror!void,
};

/// Full call context passed to a `StatefulPrecompileDispatcher`.
pub const StatefulPrecompileCall = struct {
    kind: StatefulCallKind,
    address: Address,
    caller: Address,
    origin: Address,
    value: u256,
    is_static: bool,
    /// True when `address` was reached through an EIP-7702 delegation of the call
    /// target. Only a dispatcher with `handles_delegated` sees such calls.
    delegated: bool = false,
    gas_limit: u64,
    chain_id: u64,
    timestamp: u64,
    input: []const u8,
    allocator: std.mem.Allocator,
    host: StatefulHost,
};

/// Optional per-instance dispatcher for stateful native precompiles (zero overhead when null).
/// Returns null when `call.address` is not a stateful precompile.
pub const StatefulPrecompileDispatcher = struct {
    context: ?*anyopaque = null,
    /// Also offer calls whose code address came from an EIP-7702 delegation
    /// (`call.delegated`). Ethereum runs the delegating account's code for those,
    /// so the default leaves them alone; Monad rejects a delegation to `0x1000`.
    handles_delegated: bool = false,
    execute: *const fn (ctx: ?*anyopaque, call: StatefulPrecompileCall) anyerror!?StatefulPrecompileOutput,
};

pub const EvmConfig = struct {
    // Comptime known configuration of Eip and hardfork information
    // Default to the latest mainnet hardfork, OSAKA (Fusaka, December 2025).
    // `eips.overrides` is the one place that turns a single EIP on or off; every
    // EIP check of the EVM reads it through `Eips.is_eip_active`.
    eips: Eips = Eips{ .hardfork = Hardfork.DEFAULT },

    /// Maximum call depth allowed in the EVM (defaults to 1024 levels)
    /// This prevents infinite recursion and stack overflow attacks
    max_call_depth: u11 = 1024,

    /// Enable precompiled contracts support (default: true)
    /// When disabled, precompile calls will fail with an error
    enable_precompiles: bool = true,

    /// Enable bytecode fusion optimizations (default: true)
    /// When enabled, common opcode patterns like PUSH+ADD are fused into single operations
    fusion_profile: FusionProfile = .legacy,
    enable_fusion: bool = true,

    /// Record every address and storage slot a call touches so that
    /// `Evm.dumpState` can report the state the instance has touched (default:
    /// true). A host that never dumps state can turn this off: the touched sets
    /// are then never written and `dumpState` returns `error.StateDumpDisabled`.
    track_state_dump: bool = true,
    /// Maximum cached analyzed bytecode entries in DispatchCache (default 256).
    dispatch_cache_entries: usize = 256,
    /// Let an embedding lend a same-type dispatch cache across message lifetimes.
    borrow_dispatch_cache: bool = false,
    /// Maximum total bytes kept by DispatchCache (default 32 MiB).
    dispatch_cache_bytes: usize = 32 * 1024 * 1024,

    /// Start code in the Tier 0 baseline interpreter
    /// (`frame/baseline_interpreter.zig`) and build its Tier 1 schedule one basic
    /// block at a time (`frame/block_schedule.zig`) instead of building the whole
    /// schedule up front (default: true). A block is published on its second visit
    /// and runs in Tier 1 from its third, also in the middle of a call. Builds with
    /// the tracer or an inspector always build the whole schedule.
    enable_cold_tier0: bool = true,
    /// Not read since Tier 1 is built block by block: a block is promoted by its
    /// visit count, not by the static gas its frame interpreted. Kept because the
    /// C API carries the field (`ExecutionOptionsFFI.cold_tier0_osr_gas`).
    cold_tier0_osr_gas: u64 = 50_000,

    /// Disable gas checks for testing/development (default: false).
    /// Honored by the interpreter in Debug builds only (`Frame.gas_checks_disabled`):
    /// there no block, dynamic or memory charge is made and none can fail, so gas
    /// no longer bounds execution. Other build modes always charge gas.
    /// Transaction admission skips its fee-cap and calldata-floor checks whenever
    /// the flag is set.
    disable_gas_checks: bool = false,

    /// Disable balance checks for testing/development (default: false)
    /// When enabled, balance checks always return 0
    disable_balance_checks: bool = false,

    /// SIMD vector length for optimized memory operations
    /// Auto-detected based on target CPU, or explicitly set for testing
    /// Value of 1 disables SIMD and uses scalar operations
    vector_length: comptime_int = 0, // 0 means auto-detect

    // Frame configuration fields (previously nested)
    /// The maximum stack size for the evm. Defaults to 1024
    stack_size: u12 = 1024,

    /// The size of a single word in the EVM - Defaults to u256
    WordType: type = u256,

    /// The maximum amount of bytes allowed in contract code
    max_bytecode_size: u32 = 24576,

    /// The maximum amount of bytes allowed in contract deployment
    max_initcode_size: u32 = 49152,

    /// The maximum gas limit for a block
    block_gas_limit: u64 = 30_000_000,

    /// Memory configuration
    memory_initial_capacity: usize = 4096,

    /// Most bytes one frame's memory may hold; at most `maxInt(u32)`.
    /// The default costs 538_443_776 gas to fill, more than the default
    /// `block_gas_limit`, so gas stops memory growth first, as Ethereum specifies.
    /// `FrameConfig.memory_limit` states what a limit that gas can reach means;
    /// `frame_config().memoryLimitBindsBeforeGas()` reports which case a config is in.
    memory_limit: u64 = 0xFFFFFF,

    /// Most call-arena capacity (in bytes) an EVM keeps from one call to the next.
    /// It is a retain limit, not a limit on one call: a call that needs more
    /// gets it, and the arena is trimmed back to its initial size afterwards.
    /// The hard limit on one call is `GrowingArenaAllocator.MAX_ABSOLUTE_CAPACITY`.
    arena_capacity_limit: usize = 4 * 1024 * 1024,
    /// Database implementation type for storage operations (always required)
    DatabaseType: type = @import("storage/database.zig").Database,

    /// Custom precompile implementations
    /// These will override or add new precompiles
    /// Set to empty slice for no overrides
    precompile_overrides: []const PrecompileOverride = &.{},

    /// Built-in fork precompile addresses to disable (e.g. KZG 0x0A on chains
    /// without EIP-4844 blobs such as Polygon PoS, BSC, Avalanche, or HyperEVM).
    /// Zero overhead when empty.
    disabled_precompiles: []const Address = &.{},

    /// Total gas of a cold account access (EIP-2929: 2600). A chain that reprices cold
    /// state access sets it (Monad pricing version 1: 10_100). The warm cost stays 100.
    cold_account_access_cost: u64 = 2600,

    /// Total gas of a cold storage slot access (EIP-2929: 2100; Monad pricing version 1: 8_100).
    cold_sload_cost: u64 = 2100,

    /// Halt CREATE and CREATE2 in a frame whose executing account is an EIP-7702
    /// delegated account (Monad). Ethereum allows it, so the default is false.
    forbid_create_in_delegated: bool = false,

    /// Loop quota for safety counters to prevent infinite loops
    /// null = disabled (default for optimized builds)
    /// value = maximum iterations before panic (default for debug/safe builds)
    loop_quota: ?u32 = if (builtin.mode == .debug or builtin.mode == .safe) 1_000_000 else null,

    /// Enable system contract updates (EIP-4788 beacon roots, EIP-2935 historical block hashes)
    /// When true, these contracts are updated at the start of each transaction
    enable_beacon_roots: bool = true,

    enable_historical_block_hashes: bool = true,

    enable_validator_deposits: bool = true,

    enable_validator_withdrawals: bool = true,

    /// Tracer configuration for execution monitoring and debugging
    /// Controls what tracing features are enabled
    /// Default: disabled (must be explicitly enabled when needed)
    tracer_config: @import("tracer/tracer.zig").TracerConfig = @import("tracer/tracer.zig").TracerConfig.disabled,

    /// Optional zero-cost comptime execution inspector (e.g. CallTracer, PrestateTracer).
    /// When `void` (default), zero bytes and zero instructions are added to `Evm`.
    InspectorType: type = void,

    /// Run hot contracts as native code (Tier 2, `src/jit`). Applies on AArch64
    /// and x86_64 hosts with the default word and stack sizes and no tracer or inspector;
    /// every other configuration interprets. When false, `Evm` carries no JIT
    /// state and no JIT code.
    enable_jit: bool = false,
    /// Opt-in bounded thread-local Keccak-256 cache for inputs <= 128 bytes
    /// (matching alloy-primitives/keccak-cache-global). Off by default.
    enable_keccak_cache: bool = false,

    /// Calls of one code hash before it is compiled. 0 or 1 compiles eagerly on
    /// first use (forcing `.call_count` admission with no minimum code size).
    jit_hot_threshold: u32 = 2,

    /// Compiled programs kept per `Evm`; frequency-gated eviction replaces the
    /// coldest unpinned entry from the LRU tail.
    jit_cache_capacity: usize = 2048,

    /// Admission policy governing when cold contracts promote to Tier 2 JIT.
    jit_admission: @import("jit/jit_cache.zig").AdmissionPolicy = .ski_rental_ticks,

    /// Minimum contract bytecode length eligible for Tier 2 JIT compilation
    /// (skips tiny forwarding proxies/stubs where Tier 0/1 is already faster).
    jit_min_code_bytes: u32 = 256,

    /// Minimum cumulative exclusive self-gas before compilation in `.self_gas` mode.
    jit_gas_min: u64 = 500_000,

    /// Additional exclusive self-gas required per bytecode byte in `.self_gas` mode.
    jit_gas_per_byte: u64 = 512,

    /// Ski-Rental break-even multiplier in tenths for `.ski_rental_ticks` mode
    /// (`30` = 3.0x estimated compile ticks, 2-competitive for ~1.5x JIT speedup).
    jit_ski_mult_x10: u32 = 30,

    /// Effective bytecode length floor used for compile-cost estimation.
    jit_compile_floor_bytes: u32 = 512,

    /// Share one parameterized native template across structural `PUSH32`-immutable
    /// and CBOR-only contract clones (e.g. Uniswap V3 pools, vaults, factory clones).
    jit_enable_templates: bool = true,

    /// Background compiler worker threads (`0` = synchronous single-threaded;
    /// `1..8` = non-blocking priority background compilation pool).
    jit_async_workers: u8 = 1,

    /// Aggressive Ski-Rental multiplier in tenths when `jit_async_workers > 0`
    /// (`2` = 0.2x estimated compile ticks; safe because foreground compile stall is 0).
    jit_async_ski_mult_x10: u32 = 2,

    /// Comptime-gated per-frame exclusive timing and JIT compilation audit recorder.
    /// Zero bytes and zero instructions when false (the default).
    enable_jit_audit: bool = false,

    /// Tier 3 (LLVM, `src/jit/tier3`): runs of a Tier 2 program before LLVM
    /// recompiles it. 0 turns Tier 3 off. Needs `enable_jit` and a build with
    /// `-Dllvm-jit=true`; every other build ignores the three Tier 3 fields.
    jit_llvm_threshold: u32 = 0,
    /// Background compile threads for Tier 3. 0 compiles on the executing
    /// thread, at the run that crosses `jit_llvm_threshold`.
    jit_llvm_workers: u8 = 0,
    /// Compile with LLVM instead of Tier 2 when code reaches `jit_hot_threshold`.
    jit_llvm_standalone: bool = false,

    /// Get the effective SIMD vector length for the current target
    /// Automatically detects optimal vector length for CPU if not explicitly set
    pub fn getVectorLength(self: EvmConfig) comptime_int {
        if (self.vector_length > 0) return self.vector_length;
        const target = @import("builtin").target;
        return std.simd.suggestVectorLengthForCpu(u8, target.cpu) orelse 1;
    }

    /// Create a loop safety counter based on the configuration
    /// Returns either an enabled or disabled counter depending on loop_quota
    /// Automatically selects the smallest type that can hold the quota
    pub fn createLoopSafetyCounter(comptime self: EvmConfig) type {
        const mode: Mode = if (self.loop_quota != null) .enabled else .disabled;
        const limit = self.loop_quota orelse 0;

        // Compile-time check that loop_quota doesn't exceed u64 max
        if (limit > std.math.maxInt(u64)) {
            @compileError("loop_quota exceeds maximum u64 value");
        }

        const T = if (limit <= std.math.maxInt(u8))
            u8
        else if (limit <= std.math.maxInt(u16))
            u16
        else if (limit <= std.math.maxInt(u32))
            u32
        else
            u64;

        const Counter = SafetyCounter(T, mode);
        return Counter;
    }

    /// Computed frame configuration from the fields above
    pub fn frame_config(self: EvmConfig) FrameConfig {
        return .{
            .hardfork = self.eips.hardfork,
            .stack_size = self.stack_size,
            .WordType = self.WordType,
            .max_bytecode_size = self.max_bytecode_size,
            .max_initcode_size = self.max_initcode_size,
            .block_gas_limit = self.block_gas_limit,
            .memory_initial_capacity = self.memory_initial_capacity,
            .memory_limit = self.memory_limit,
            .DatabaseType = self.DatabaseType,
            .disable_gas_checks = self.disable_gas_checks,
            .disable_balance_checks = self.disable_balance_checks,
            .disable_fusion = !self.enable_fusion,
            .fusion_profile = self.fusion_profile,
            .enable_keccak_cache = self.enable_keccak_cache,
            .vector_length = self.getVectorLength(),
            .loop_quota = self.loop_quota,
            // TracerType removed - tracer is always present but enabled/disabled via config
        };
    }

    /// Gets the appropriate type for depth based on max_call_depth
    pub fn get_depth_type(self: EvmConfig) type {
        return if (self.max_call_depth <= std.math.maxInt(u8))
            u8
        else if (self.max_call_depth <= std.math.maxInt(u11))
            u11
        else
            @compileError("max_call_depth too large");
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "EvmConfig - default initialization" {
    const config = EvmConfig{};

    try testing.expectEqual(Hardfork.OSAKA, config.eips.hardfork);
    try testing.expectEqual(@as(usize, 0), config.eips.overrides.len);
    try testing.expectEqual(@as(u11, 1024), config.max_call_depth);
    try testing.expectEqual(true, config.enable_precompiles);
    try testing.expectEqual(true, config.enable_fusion);
    try testing.expectEqual(false, config.disable_gas_checks);
    try testing.expectEqual(false, config.disable_balance_checks);
}

test "EvmConfig - custom configuration" {
    const config = EvmConfig{
        .eips = Eips{ .hardfork = Hardfork.BERLIN },
        .max_call_depth = 512,
        .enable_precompiles = false,
        .enable_fusion = false,
    };

    try testing.expectEqual(Hardfork.BERLIN, config.eips.hardfork);
    try testing.expectEqual(@as(u11, 512), config.max_call_depth);
    try testing.expectEqual(false, config.enable_precompiles);
    try testing.expectEqual(false, config.enable_fusion);
}

test "EvmConfig - get_depth_type" {
    const config_u8 = EvmConfig{ .max_call_depth = 255 };
    try testing.expectEqual(u8, config_u8.get_depth_type());

    const config_u11 = EvmConfig{ .max_call_depth = 1024 };
    try testing.expectEqual(u11, config_u11.get_depth_type());

    // Test boundary values
    const config_boundary = EvmConfig{ .max_call_depth = 256 };
    try testing.expectEqual(u11, config_boundary.get_depth_type());
}

test "EvmConfig - depth type edge cases" {
    const config_min = EvmConfig{ .max_call_depth = 1 };
    try testing.expectEqual(u8, config_min.get_depth_type());

    const config_max_u8 = EvmConfig{ .max_call_depth = 255 };
    try testing.expectEqual(u8, config_max_u8.get_depth_type());

    const config_beyond_u8 = EvmConfig{ .max_call_depth = 256 };
    try testing.expectEqual(u11, config_beyond_u8.get_depth_type());

    const config_max_u11 = EvmConfig{ .max_call_depth = 2047 };
    try testing.expectEqual(u11, config_max_u11.get_depth_type());
}

test "EvmConfig - hardfork variations" {
    const configs = [_]EvmConfig{
        EvmConfig{ .eips = Eips{ .hardfork = Hardfork.FRONTIER } },
        EvmConfig{ .eips = Eips{ .hardfork = Hardfork.HOMESTEAD } },
        EvmConfig{ .eips = Eips{ .hardfork = Hardfork.BYZANTIUM } },
        EvmConfig{ .eips = Eips{ .hardfork = Hardfork.BERLIN } },
        EvmConfig{ .eips = Eips{ .hardfork = Hardfork.LONDON } },
        EvmConfig{ .eips = Eips{ .hardfork = Hardfork.SHANGHAI } },
        EvmConfig{ .eips = Eips{ .hardfork = Hardfork.CANCUN } },
    };

    inline for (configs) |config| {
        // All should have same default non-hardfork settings
        try testing.expectEqual(@as(u11, 1024), config.max_call_depth);
        try testing.expectEqual(true, config.enable_precompiles);
    }
}

test "EvmConfig - call depth limits" {
    const minimal_depth = EvmConfig{ .max_call_depth = 1 };
    try testing.expectEqual(@as(u11, 1), minimal_depth.max_call_depth);

    const standard_depth = EvmConfig{ .max_call_depth = 1024 };
    try testing.expectEqual(@as(u11, 1024), standard_depth.max_call_depth);

    const max_depth = EvmConfig{ .max_call_depth = 2047 }; // Maximum u11 value
    try testing.expectEqual(@as(u11, 2047), max_depth.max_call_depth);
}

test "EvmConfig - frame_config carries the memory and gas limits that FrameConfig validates" {
    const default = (EvmConfig{}).frame_config();
    comptime default.validate();
    try testing.expectEqual(@as(u64, 0xFFFFFF), default.memory_limit);
    try testing.expectEqual(@as(u64, 30_000_000), default.block_gas_limit);
    try testing.expectEqual(@as(u64, 538_443_776), default.memoryLimitGas());
    try testing.expect(!default.memoryLimitBindsBeforeGas());
    try testing.expect(FrameConfig.memoryLimitGasFits(default.GasType(), default.memory_limit));

    const capped = (EvmConfig{ .block_gas_limit = 3_000_000_000 }).frame_config();
    comptime capped.validate();
    try testing.expect(capped.memoryLimitBindsBeforeGas());

    const large = (EvmConfig{ .memory_limit = 128 * 1024 * 1024 }).frame_config();
    comptime large.validate();
    try testing.expectEqual(@as(u64, 128 * 1024 * 1024), large.memory_limit);
    try testing.expect(!large.memoryLimitBindsBeforeGas());
    try testing.expect(!FrameConfig.memoryLimitGasFits(i32, large.memory_limit));
    try testing.expect(FrameConfig.memoryLimitGasIsRefused(i32, large.memory_limit));
}

test "EvmConfig - precompiles and fusion combinations" {
    const configs = [_]EvmConfig{
        EvmConfig{ .enable_precompiles = true, .enable_fusion = true },
        EvmConfig{ .enable_precompiles = true, .enable_fusion = false },
        EvmConfig{ .enable_precompiles = false, .enable_fusion = true },
        EvmConfig{ .enable_precompiles = false, .enable_fusion = false },
    };

    try testing.expectEqual(true, configs[0].enable_precompiles);
    try testing.expectEqual(true, configs[0].enable_fusion);

    try testing.expectEqual(true, configs[1].enable_precompiles);
    try testing.expectEqual(false, configs[1].enable_fusion);

    try testing.expectEqual(false, configs[2].enable_precompiles);
    try testing.expectEqual(true, configs[2].enable_fusion);

    try testing.expectEqual(false, configs[3].enable_precompiles);
    try testing.expectEqual(false, configs[3].enable_fusion);
}

test "EvmConfig - tracer type handling" {
    const TracerConfig = @import("tracer/tracer.zig").TracerConfig;
    // Tracing and the inspector are off unless a configuration turns them on.
    const config = EvmConfig{};
    try testing.expectEqual(false, config.tracer_config.enabled);
    try testing.expectEqual(TracerConfig.disabled.enabled, config.tracer_config.enabled);
    try testing.expect(config.InspectorType == void);

    const traced = EvmConfig{ .tracer_config = TracerConfig.debug };
    try testing.expectEqual(true, traced.tracer_config.enabled);
    try testing.expectEqual(true, traced.tracer_config.enable_validation);
}

test "EvmConfig - complete custom configuration" {
    const config = EvmConfig{
        .eips = Eips{ .hardfork = Hardfork.ISTANBUL },
        .max_call_depth = 2000,
        .enable_precompiles = false,
        .enable_fusion = false,
    };

    try testing.expectEqual(Hardfork.ISTANBUL, config.eips.hardfork);
    try testing.expectEqual(@as(u11, 2000), config.max_call_depth);
    try testing.expectEqual(false, config.enable_precompiles);
    try testing.expectEqual(false, config.enable_fusion);
    try testing.expectEqual(u11, config.get_depth_type());
}

test "EvmConfig - EIP overrides" {
    // Test enabling a future EIP on an older hardfork
    const enable_future = EvmConfig{
        .eips = Eips{
            .hardfork = Hardfork.LONDON,
            .overrides = &[_]EipOverride{
                .{ .eip = 3855, .enabled = true }, // Enable PUSH0 on London
                .{ .eip = 1153, .enabled = true }, // Enable transient storage on London
            },
        },
    };

    // London does not have PUSH0 (EIP-3855) or transient storage (EIP-1153) on its own.
    const london = EvmConfig{ .eips = Eips{ .hardfork = Hardfork.LONDON } };
    try testing.expect(!london.eips.eip_3855_push0_enabled());
    try testing.expect(!london.eips.eip_1153_transient_storage_enabled());
    try testing.expect(enable_future.eips.eip_3855_push0_enabled());
    try testing.expect(enable_future.eips.eip_1153_transient_storage_enabled());

    // Test disabling an existing EIP
    const disable_existing = EvmConfig{
        .eips = Eips{
            .hardfork = Hardfork.CANCUN,
            .overrides = &[_]EipOverride{
                .{ .eip = 6780, .enabled = false }, // Disable SELFDESTRUCT restriction
                .{ .eip = 4844, .enabled = false }, // Disable blob transactions
            },
        },
    };

    // Cancun normally has these features, but we've disabled them
    try testing.expect(!disable_existing.eips.eip_6780_selfdestruct_same_transaction_only());
    try testing.expect(!disable_existing.eips.eip_4844_blob_transactions_enabled());

    // Other Cancun features should still be enabled
    try testing.expect(disable_existing.eips.eip_1153_transient_storage_enabled());
}

/// Test-only handler with the frame's handler ABI. Each `code` gives a distinct
/// function that exits with that code.
fn TestOverrideHandler(comptime TestFrame: type, comptime code: handler_abi.ExitCode) type {
    return struct {
        fn handler(
            frame: *TestFrame,
            cursor: [*]const TestFrame.Dispatch.Item,
            sp: [*]TestFrame.WordType,
            gas: TestFrame.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            _ = frame;
            _ = cursor;
            _ = sp;
            _ = gas;
            _ = t0;
            _ = t1;
            _ = t2;
            _ = t3;
            return code;
        }
    };
}

const handler_abi = @import("preprocessor/handler_abi.zig");

test "EvmConfig - custom opcode handlers" {
    const frame_handlers = @import("frame/frame_handlers.zig");
    const Opcode = @import("opcodes/opcode_data.zig").Opcode;
    const TestFrame = @import("evm.zig").Evm(.{}).Frame;

    const custom_add = &TestOverrideHandler(TestFrame, .out_of_gas).handler;
    const custom_invalid = &TestOverrideHandler(TestFrame, .stack_underflow).handler;

    // ADD and the otherwise invalid byte 0xFE get custom handlers.
    const overrides = [_]frame_handlers.HandlerOverride(TestFrame){
        .{ .opcode = @backingInt(Opcode.ADD), .handler = custom_add },
        .{ .opcode = 0xFE, .handler = custom_invalid },
    };
    const handlers = comptime frame_handlers.getOpcodeHandlers(TestFrame, &overrides);

    try testing.expect(handlers[@backingInt(Opcode.ADD)] == custom_add);
    try testing.expect(handlers[0xFE] == custom_invalid);
    try testing.expect(TestFrame.opcode_handlers[@backingInt(Opcode.ADD)] != custom_add);

    // Every other opcode keeps its default handler.
    for (handlers, TestFrame.opcode_handlers, 0..) |handler, default, byte| {
        if (byte == @backingInt(Opcode.ADD) or byte == 0xFE) continue;
        try testing.expect(handler == default);
    }
}

test "EvmConfig - empty opcode overrides" {
    const frame_handlers = @import("frame/frame_handlers.zig");
    const Opcode = @import("opcodes/opcode_data.zig").Opcode;
    const TestFrame = @import("evm.zig").Evm(.{}).Frame;

    const handlers = comptime frame_handlers.getOpcodeHandlers(TestFrame, &.{});

    // No overrides gives exactly the frame's handler table.
    for (handlers, TestFrame.opcode_handlers) |handler, default| {
        try testing.expect(handler == default);
    }
    // Undefined bytes go to the invalid handler; defined opcodes do not.
    const invalid = frame_handlers.invalidHandler(TestFrame);
    try testing.expect(handlers[0x0C] == invalid);
    try testing.expect(handlers[0xEF] == invalid);
    try testing.expect(handlers[@backingInt(Opcode.ADD)] != invalid);
    try testing.expect(handlers[@backingInt(Opcode.STOP)] != invalid);
}

test "EvmConfig - multiple opcode overrides" {
    const frame_handlers = @import("frame/frame_handlers.zig");
    const Opcode = @import("opcodes/opcode_data.zig").Opcode;
    const TestFrame = @import("evm.zig").Evm(.{}).Frame;

    const handler1 = &TestOverrideHandler(TestFrame, .out_of_gas).handler;
    const handler2 = &TestOverrideHandler(TestFrame, .stack_underflow).handler;
    const handler3 = &TestOverrideHandler(TestFrame, .stack_overflow).handler;
    try testing.expect(handler1 != handler2);
    try testing.expect(handler2 != handler3);

    const overrides = [_]frame_handlers.HandlerOverride(TestFrame){
        .{ .opcode = @backingInt(Opcode.ADD), .handler = handler1 },
        .{ .opcode = @backingInt(Opcode.MUL), .handler = handler2 },
        .{ .opcode = 0xFC, .handler = handler3 }, // Undefined byte
    };
    const handlers = comptime frame_handlers.getOpcodeHandlers(TestFrame, &overrides);

    try testing.expect(handlers[@backingInt(Opcode.ADD)] == handler1);
    try testing.expect(handlers[@backingInt(Opcode.MUL)] == handler2);
    try testing.expect(handlers[0xFC] == handler3);
    try testing.expect(handlers[@backingInt(Opcode.SUB)] == TestFrame.opcode_handlers[@backingInt(Opcode.SUB)]);
}

test "EvmConfig - gas and balance check disabling" {
    const config_default = EvmConfig{};
    try testing.expectEqual(false, config_default.disable_gas_checks);
    try testing.expectEqual(false, config_default.disable_balance_checks);

    const config_gas_disabled = EvmConfig{ .disable_gas_checks = true };
    try testing.expectEqual(true, config_gas_disabled.disable_gas_checks);
    try testing.expectEqual(false, config_gas_disabled.disable_balance_checks);

    const config_balance_disabled = EvmConfig{ .disable_balance_checks = true };
    try testing.expectEqual(false, config_balance_disabled.disable_gas_checks);
    try testing.expectEqual(true, config_balance_disabled.disable_balance_checks);

    const config_both_disabled = EvmConfig{
        .disable_gas_checks = true,
        .disable_balance_checks = true,
    };
    try testing.expectEqual(true, config_both_disabled.disable_gas_checks);
    try testing.expectEqual(true, config_both_disabled.disable_balance_checks);
}

test "EvmConfig - fusion disabling" {
    const config_default = EvmConfig{};
    try testing.expectEqual(true, config_default.enable_fusion);

    const config_fusion_disabled = EvmConfig{ .enable_fusion = false };
    try testing.expectEqual(false, config_fusion_disabled.enable_fusion);

    const config_all_disabled = EvmConfig{
        .disable_gas_checks = true,
        .disable_balance_checks = true,
        .enable_fusion = false,
    };
    try testing.expectEqual(true, config_all_disabled.disable_gas_checks);
    try testing.expectEqual(true, config_all_disabled.disable_balance_checks);
    try testing.expectEqual(false, config_all_disabled.enable_fusion);

    // The frame configuration carries the switches through.
    try testing.expectEqual(false, config_default.frame_config().disable_fusion);
    try testing.expectEqual(true, config_fusion_disabled.frame_config().disable_fusion);
    try testing.expectEqual(true, config_all_disabled.frame_config().disable_gas_checks);
    try testing.expectEqual(true, config_all_disabled.frame_config().disable_balance_checks);
}

/// Test-only precompile implementations for the precompile override test.
const TestPrecompiles = struct {
    fn ecrecover(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!PrecompileOutput {
        _ = allocator;
        _ = input;
        _ = gas_limit;
        return PrecompileOutput{ .output = &.{}, .gas_used = 3000, .success = true };
    }

    fn custom(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!PrecompileOutput {
        _ = allocator;
        _ = input;
        _ = gas_limit;
        return PrecompileOutput{ .output = &.{0x42}, .gas_used = 100, .success = true };
    }
};

test "EvmConfig - precompile overrides" {
    const config = comptime EvmConfig{
        .precompile_overrides = &[_]PrecompileOverride{
            .{ .address = Address.fromU256(1), .execute = &TestPrecompiles.ecrecover }, // ECRECOVER
            .{ .address = Address.fromU256(99), .execute = &TestPrecompiles.custom }, // Custom precompile
        },
    };

    try testing.expectEqual(@as(usize, 2), config.precompile_overrides.len);
    try testing.expectEqual(Address.fromU256(1), config.precompile_overrides[0].address);
    try testing.expectEqual(Address.fromU256(99), config.precompile_overrides[1].address);

    // The address is the low 20 bytes of the number, big-endian.
    const expected_99 = @as([19]u8, @splat(0)) ++ [_]u8{99};
    try testing.expectEqualSlices(u8, &expected_99, &config.precompile_overrides[1].address.bytes);

    const first = try config.precompile_overrides[0].execute(testing.allocator, &.{}, 10_000);
    try testing.expectEqual(@as(u64, 3000), first.gas_used);
    try testing.expect(first.success);
    try testing.expectEqual(@as(usize, 0), first.output.len);

    const second = try config.precompile_overrides[1].execute(testing.allocator, &.{}, 10_000);
    try testing.expectEqual(@as(u64, 100), second.gas_used);
    try testing.expectEqualSlices(u8, &.{0x42}, second.output);
}

test "EvmConfig - disabled precompiles and custom bytecode size limits" {
    const kzg_addr = comptime Address.fromU256(0x0A);
    const config = comptime EvmConfig{
        .max_bytecode_size = 32_768,
        .max_initcode_size = 49_152,
        .disabled_precompiles = &[_]Address{kzg_addr},
    };
    try testing.expectEqual(@as(u32, 32_768), config.max_bytecode_size);
    try testing.expectEqual(@as(usize, 1), config.disabled_precompiles.len);
    try testing.expect(config.disabled_precompiles[0].equals(kzg_addr));
    const CustomEvm = @import("evm.zig").Evm(config);
    try testing.expect(CustomEvm.isDisabledPrecompile(kzg_addr));
    try testing.expect(!CustomEvm.isBuiltinPrecompileActive(kzg_addr));
    try testing.expect(CustomEvm.isBuiltinPrecompileActive(Address.fromU256(0x01)));
}
