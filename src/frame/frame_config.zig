//! Comptime configuration (`FrameConfig`) for `Frame(config)`.
//!
//! Controls stack/memory bounds, hardfork rules, loop safety counters, tracing, and fusions.
const std = @import("std");
const builtin = @import("builtin");
const SafetyCounter = @import("../internal/safety_counter.zig").SafetyCounter;
const Mode = @import("../internal/safety_counter.zig").Mode;
const verified_ops = @import("../core/verified_ops.zig");

pub const FrameConfig = struct {
    const Self = @This();

    /// Largest word count `Memory` prices; a larger memory costs `maxInt(u64)`.
    /// `words^2` stays below 2^54 up to here, so the cost is exact in `u64`.
    pub const max_priced_memory_words: u64 = 134_217_727;

    /// Execution fork for opcode activation. Propagated from EvmConfig so a
    /// specialized frame never reads fork rules through a default-EVM cast.
    hardfork: @import("../eips_and_hardforks/eips.zig").Hardfork = .CANCUN,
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

    /// The initial allocation created by the EVM. Defaults to 4096
    memory_initial_capacity: usize = 4096,

    /// Allocation limit for the EVM. Default is 0xffffff, which fits typical
    /// bytecode and gas limits while bounding memory expansion.
    ///
    /// Two bounds stop memory growth: gas and this limit. Which one binds depends
    /// on `block_gas_limit` (`memoryLimitBindsBeforeGas`), and both are valid:
    /// - `memoryLimitGas() > block_gas_limit` (the default: 538_443_776 against
    ///   30_000_000): no frame of a block-sized transaction can pay for the whole
    ///   limit, so every expansion ends by gas, as Ethereum specifies, and the limit
    ///   only caps the host allocation. A limit whose cost exceeds `maxInt(GasType)`
    ///   is the same case for every frame; `validate` allows it because the charge
    ///   refuses such a cost (see `memoryLimitGasFits`).
    /// - `memoryLimitGas() <= block_gas_limit`: the limit is a host resource cap
    ///   that binds first. An expansion past it halts the frame even when its gas
    ///   could pay, which Ethereum does not specify, so a consensus host must keep
    ///   the first case.
    memory_limit: u64 = 0xFFFFFF,

    /// Database implementation type for storage operations (always required).
    DatabaseType: type,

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

    /// Disable fusion optimizations (default: false)
    /// When enabled, bytecode fusion handlers are not registered
    fusion_profile: @import("../opcodes/fusion_profile.zig").FusionProfile = .default,
    disable_fusion: bool = false,
    fusion_trace: bool = false,
    enable_keccak_cache: bool = false,

    /// SIMD vector length for optimized operations
    /// Value of 1 means scalar operations (no SIMD)
    vector_length: comptime_int = 1,

    /// Loop quota for safety counters to prevent infinite loops
    /// null = disabled (default for optimized builds)
    /// value = maximum iterations before panic (default for debug/safe builds)
    loop_quota: ?u32 = if (builtin.mode == .debug or builtin.mode == .safe) 1_000_000 else null,

    pub fn validate(self: Self) void {
        if (self.stack_size > 4095) @compileError("stack_size cannot exceed 4095");
        if (@bitSizeOf(self.WordType) > 512) @compileError("WordType cannot exceed u512");
        if (self.max_bytecode_size > 262_144) @compileError("max_bytecode_size must be at most 262144");

        // Validate gas limit fits in i64
        if (self.block_gas_limit > std.math.maxInt(i64)) {
            @compileError(std.fmt.comptimePrint("block_gas_limit ({d}) must fit in i64 (max {d})", .{
                self.block_gas_limit,
                std.math.maxInt(i64),
            }));
        }

        // Dynamic gas costs are u64. `Frame.chargeDynamicGas` compares a cost with the
        // gas left in u64 and only then narrows it to GasType, which is sound for a
        // signed GasType of at most 64 bits that can hold the whole block gas limit.
        const Gas = self.GasType();
        const gas_info = @typeInfo(Gas).int;
        if (gas_info.signedness != .signed or gas_info.bits < 32 or gas_info.bits > 64) {
            @compileError("GasType must be a signed integer of 32 to 64 bits");
        }
        if (self.block_gas_limit > std.math.maxInt(Gas)) {
            @compileError(std.fmt.comptimePrint(
                "block_gas_limit ({d}) must fit in GasType ({s})",
                .{ self.block_gas_limit, @typeName(Gas) },
            ));
        }

        self.validateMemory(Gas);
    }

    /// Compile errors for a memory configuration the frame cannot run with.
    fn validateMemory(self: Self, comptime Gas: type) void {
        if (!memoryLimitIsAddressable(self.memory_limit)) {
            @compileError(std.fmt.comptimePrint("memory_limit ({d}) must fit in u32 (max {d})", .{
                self.memory_limit,
                std.math.maxInt(u32),
            }));
        }
        // An in-bounds memory charge is at most `memoryLimitGas()`. When that does
        // not fit in GasType the charge must refuse it for a frame holding the most
        // gas there is; evaluating the refusal here also fails the build if the
        // charge ever narrows the cost before it compares it.
        if (!memoryLimitGasFits(Gas, self.memory_limit) and !memoryLimitGasIsRefused(Gas, self.memory_limit)) {
            const msg = "the gas to fill memory_limit ({d}) does not fit in GasType ({s}) and is not refused";
            @compileError(std.fmt.comptimePrint(msg, .{ self.memory_limit, @typeName(Gas) }));
        }

        const min_memory_for_stack = self.get_requested_alloc();
        if (self.memory_limit < min_memory_for_stack) {
            const msg = "memory_limit ({d}) is too small for stack_size ({d}) * WordType ({d} bytes) = {d} bytes";
            @compileError(std.fmt.comptimePrint(msg, .{
                self.memory_limit,
                self.stack_size,
                @sizeOf(self.WordType),
                min_memory_for_stack,
            }));
        }

        if (self.memory_initial_capacity > self.memory_limit) {
            @compileError(std.fmt.comptimePrint("memory_initial_capacity ({d}) cannot exceed memory_limit ({d})", .{
                self.memory_initial_capacity,
                self.memory_limit,
            }));
        }

        // Ensure memory limit is reasonable for initcode size
        const min_memory_for_initcode = self.max_initcode_size * 2; // Account for code + potential memory expansion
        if (self.memory_limit < min_memory_for_initcode) {
            const msg = "memory_limit ({d}) may be insufficient for max_initcode_size ({d}); need >= {d} bytes";
            @compileError(std.fmt.comptimePrint(msg, .{
                self.memory_limit,
                self.max_initcode_size,
                min_memory_for_initcode,
            }));
        }
    }
    // Below are derived properties that are derived from other config options

    /// PcType: the bytecode analyzer's program counter type for this configuration
    /// (`BytecodeConfig.PcType`), so frame and analyzer cannot disagree.
    pub fn PcType(self: Self) type {
        return (@import("../bytecode/bytecode_config.zig").BytecodeConfig{
            .hardfork = self.hardfork,
            .max_bytecode_size = self.max_bytecode_size,
            .max_initcode_size = self.max_initcode_size,
        }).PcType();
    }

    /// StackIndexType: minimal integer type to index the configured stack
    pub fn StackIndexType(self: Self) type {
        return if (self.stack_size <= std.math.maxInt(u4))
            u4
        else if (self.stack_size <= std.math.maxInt(u8))
            u8
        else if (self.stack_size <= std.math.maxInt(u12))
            u12
        else
            @compileError("FrameConfig stack_size is too large! It must fit in a u12 bytes");
    }
    /// GasType: signed integer type to track gas remaining.
    /// 64-bit targets always use i64: it is the native word, and a transaction gas
    /// limit is a u64 that can exceed i32 even when the configured block limit fits.
    /// 32-bit targets keep i32 when `block_gas_limit` fits in it.
    pub fn GasType(self: Self) type {
        return if (@sizeOf(usize) < 8 and self.block_gas_limit <= std.math.maxInt(i32))
            i32
        else
            i64;
    }

    /// Whether memory offsets up to `memory_limit` fit the `u32` sizes of `Memory`.
    /// Within this bound `memoryExpansionGas` is exact in `u64`.
    pub fn memoryLimitIsAddressable(memory_limit: u64) bool {
        return memory_limit <= std.math.maxInt(u32);
    }

    /// Gas that expands an empty memory to `bytes` bytes: `3 * words + words^2 / 512`.
    /// It is the cost `Memory.get_expansion_cost` charges, including its
    /// `maxInt(u64)` (unpayable) result above `max_priced_memory_words`.
    pub fn memoryExpansionGas(bytes: u64) u64 {
        const words = (bytes >> 5) + @intFromBool(bytes & 31 != 0);
        if (words > max_priced_memory_words) return std.math.maxInt(u64);
        return verified_ops.memoryGasCost(words);
    }

    /// Gas that fills memory up to `memory_limit`: the largest memory charge a
    /// frame of this configuration can be asked to pay for an in-bounds expansion.
    pub fn memoryLimitGas(self: Self) u64 {
        return memoryExpansionGas(self.memory_limit);
    }

    /// Whether the gas to fill `memory_limit` is a value of `Gas`, so that every
    /// in-bounds memory charge narrows to `Gas` without loss.
    pub fn memoryLimitGasFits(comptime Gas: type, memory_limit: u64) bool {
        return memoryExpansionGas(memory_limit) <= std.math.maxInt(Gas);
    }

    /// Whether a frame holding `maxInt(Gas)` gas is refused the gas to fill
    /// `memory_limit`. Holds whenever that gas does not fit in `Gas`: the frame
    /// then halts out of gas before its memory reaches the limit.
    pub fn memoryLimitGasIsRefused(comptime Gas: type, memory_limit: u64) bool {
        const cost = memoryExpansionGas(memory_limit);
        return verified_ops.chargeGasChecked(Gas, std.math.maxInt(Gas), cost) == null;
    }

    /// Whether `memory_limit` stops memory growth before gas does for a frame
    /// holding `block_gas_limit` gas. False for a configuration that follows
    /// Ethereum exactly; see `memory_limit`.
    pub fn memoryLimitBindsBeforeGas(self: Self) bool {
        return self.memoryLimitGas() <= self.block_gas_limit;
    }

    /// The amount of data the frame plans on allocating based on config
    pub fn get_requested_alloc(self: Self) u32 {
        return @as(u32, self.stack_size) * @as(u32, @intCast(@sizeOf(self.WordType)));
    }

    /// Create a loop safety counter based on the configuration
    /// Returns either an enabled or disabled counter depending on loop_quota
    /// Automatically selects the smallest type that can hold the quota
    pub fn createLoopSafetyCounter(self: Self) type {
        const mode: Mode = if (self.loop_quota != null) .enabled else .disabled;
        const limit = self.loop_quota orelse 0;

        // Choose the smallest type that can hold the limit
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
};

test "GasType is i64 on 64-bit targets and i32 only for small limits on 32-bit targets" {
    const Db = struct {};
    const small = FrameConfig{ .DatabaseType = Db, .block_gas_limit = 30_000_000 };
    const large = FrameConfig{ .DatabaseType = Db, .block_gas_limit = @as(u64, std.math.maxInt(i32)) + 1 };
    try std.testing.expectEqual(i64, large.GasType());
    if (@sizeOf(usize) >= 8) {
        try std.testing.expectEqual(i64, small.GasType());
    } else {
        try std.testing.expectEqual(i32, small.GasType());
    }
}

test "memoryExpansionGas is the cost Memory charges to grow an empty memory" {
    const allocator = std.testing.allocator;
    const Memory = @import("../memory/memory.zig").Memory;
    const Mem = Memory(.{ .initial_capacity = 0, .memory_limit = std.math.maxInt(u32) });
    var memory = try Mem.init(allocator);
    defer memory.deinit(allocator);
    const top = FrameConfig.max_priced_memory_words * 32;
    const sizes = [_]u64{
        0,       1,       31,      32,      33,  64,      0x10000,              0xFFFFFF,
        1 << 24, 1 << 26, top - 1, 1 << 27, top, top + 1, std.math.maxInt(u32),
    };
    for (sizes) |bytes| {
        try std.testing.expectEqual(memory.get_expansion_cost(@intCast(bytes)), FrameConfig.memoryExpansionGas(bytes));
    }
    try std.testing.expectEqual(@as(u64, 0), FrameConfig.memoryExpansionGas(0));
    try std.testing.expectEqual(@as(u64, 3), FrameConfig.memoryExpansionGas(1));
    try std.testing.expectEqual(@as(u64, 538_443_776), FrameConfig.memoryExpansionGas(0xFFFFFF));
    try std.testing.expectEqual(@as(u64, 35_184_774_217_725), FrameConfig.memoryExpansionGas(top));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), FrameConfig.memoryExpansionGas(top + 1));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), FrameConfig.memoryExpansionGas(std.math.maxInt(u64)));
}

test "memoryExpansionGas is monotonic and exact in u64 up to the addressable limit" {
    var prng = std.Random.DefaultPrng.init(0x6d656d);
    const random = prng.random();
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const low = random.int(u32);
        const high = low +| random.uintAtMost(u32, 1 << 20);
        try std.testing.expect(FrameConfig.memoryExpansionGas(low) <= FrameConfig.memoryExpansionGas(high));
        const words: u128 = (@as(u128, low) + 31) / 32;
        if (words > FrameConfig.max_priced_memory_words) continue;
        const exact: u128 = 3 * words + words * words / 512;
        try std.testing.expectEqual(exact, @as(u128, FrameConfig.memoryExpansionGas(low)));
    }
}

test "memoryLimitIsAddressable accepts u32 limits and rejects wider ones" {
    try std.testing.expect(FrameConfig.memoryLimitIsAddressable(0));
    try std.testing.expect(FrameConfig.memoryLimitIsAddressable(0xFFFFFF));
    try std.testing.expect(FrameConfig.memoryLimitIsAddressable(std.math.maxInt(u32)));
    try std.testing.expect(!FrameConfig.memoryLimitIsAddressable(@as(u64, std.math.maxInt(u32)) + 1));
    try std.testing.expect(!FrameConfig.memoryLimitIsAddressable(std.math.maxInt(u64)));
}

test "memoryLimitGasFits: the default limit fits i32 and i64, larger limits leave i32 first" {
    // 1_047_808 words cost 2_147_482_496 and 1_047_809 words cost 2_147_486_592: maxInt(i32) lies between.
    const last_i32_limit: u64 = 1_047_808 * 32;
    try std.testing.expect(FrameConfig.memoryLimitGasFits(i32, 0xFFFFFF));
    try std.testing.expect(FrameConfig.memoryLimitGasFits(i64, 0xFFFFFF));
    try std.testing.expect(FrameConfig.memoryLimitGasFits(i32, last_i32_limit));
    try std.testing.expect(!FrameConfig.memoryLimitGasFits(i32, last_i32_limit + 1));
    try std.testing.expect(!FrameConfig.memoryLimitGasFits(i32, 64 * 1024 * 1024));
    try std.testing.expect(FrameConfig.memoryLimitGasFits(i64, 64 * 1024 * 1024));
    const last_priced_limit = FrameConfig.max_priced_memory_words * 32;
    try std.testing.expect(FrameConfig.memoryLimitGasFits(i64, last_priced_limit));
    try std.testing.expect(!FrameConfig.memoryLimitGasFits(i64, last_priced_limit + 1));
    try std.testing.expect(!FrameConfig.memoryLimitGasFits(i64, std.math.maxInt(u32)));
}

test "memoryLimitGasIsRefused: a limit whose gas does not fit GasType is never payable" {
    var prng = std.Random.DefaultPrng.init(0x676173);
    const random = prng.random();
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const limit: u64 = random.int(u32);
        inline for (.{ i32, i64 }) |Gas| {
            const fits = FrameConfig.memoryLimitGasFits(Gas, limit);
            const refused = FrameConfig.memoryLimitGasIsRefused(Gas, limit);
            try std.testing.expectEqual(!fits, refused);
        }
    }
    try std.testing.expect(!FrameConfig.memoryLimitGasIsRefused(i32, 0xFFFFFF));
    try std.testing.expect(FrameConfig.memoryLimitGasIsRefused(i32, 64 * 1024 * 1024));
    try std.testing.expect(FrameConfig.memoryLimitGasIsRefused(i64, std.math.maxInt(u32)));
}

test "memoryLimitBindsBeforeGas: gas binds first by default, the limit binds under a large block gas limit" {
    const Db = struct {};
    const default = FrameConfig{ .DatabaseType = Db };
    try std.testing.expectEqual(@as(u64, 538_443_776), default.memoryLimitGas());
    try std.testing.expect(!default.memoryLimitBindsBeforeGas());
    const boundary = FrameConfig{ .DatabaseType = Db, .block_gas_limit = 538_443_775 };
    try std.testing.expect(!boundary.memoryLimitBindsBeforeGas());
    const payable = FrameConfig{ .DatabaseType = Db, .block_gas_limit = 538_443_776 };
    try std.testing.expect(payable.memoryLimitBindsBeforeGas());
    const small = FrameConfig{ .DatabaseType = Db, .block_gas_limit = 1_000_000, .memory_limit = 98_304 };
    try std.testing.expect(small.memoryLimitBindsBeforeGas());
}

test "validate accepts gas-bound, limit-bound and unpayable memory limits" {
    const Db = struct {};
    comptime {
        (FrameConfig{ .DatabaseType = Db }).validate();
        (FrameConfig{ .DatabaseType = Db, .block_gas_limit = 1_000_000, .memory_limit = 98_304 }).validate();
        (FrameConfig{ .DatabaseType = Db, .block_gas_limit = 3_000_000_000 }).validate();
        (FrameConfig{ .DatabaseType = Db, .block_gas_limit = std.math.maxInt(i64) }).validate();
        (FrameConfig{ .DatabaseType = Db, .memory_limit = 64 * 1024 * 1024 }).validate();
        (FrameConfig{ .DatabaseType = Db, .memory_limit = 128 * 1024 * 1024 }).validate();
        (FrameConfig{ .DatabaseType = Db, .memory_limit = std.math.maxInt(u32) }).validate();
        // Polygon PoS Ahmedabad+ (32 KiB) and Monad (128 KiB / 256 KiB initcode).
        (FrameConfig{ .DatabaseType = Db, .max_bytecode_size = 32_768, .max_initcode_size = 49_152 }).validate();
        (FrameConfig{ .DatabaseType = Db, .max_bytecode_size = 131_072, .max_initcode_size = 262_144 }).validate();
    }
}
