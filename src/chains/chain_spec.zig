//! Comptime chain specification types for multi-chain EVM support and tuning.
//!
//! Pure data and validation helpers with no dependency on `evm.zig`, so both
//! the `evm` module (`evm.chains`) and the `chains` package module
//! (`src/chains_package.zig`) can share a single canonical `ChainSpec`.

const std = @import("std");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");

pub const BlobScheduleParams = @import("blob_schedule.zig").BlobScheduleParams;
pub const FusionProfile = @import("../opcodes/fusion_profile.zig").FusionProfile;
pub const Address = primitives.Address;
pub const Hardfork = primitives.Hardfork;

/// Raw precompile function signature shared by voltaire precompiles.
pub const RawPrecompileFn = fn (
    std.mem.Allocator,
    []const u8,
    u64,
) precompiles.PrecompileError!precompiles.PrecompileResult;

/// One chain-specific precompile addition or replacement.
pub const PrecompileEntry = struct {
    address: Address,
    execute: *const RawPrecompileFn,
};

/// Single EIP override decoupled from `src/eips_and_hardforks/eips.zig`.
pub const EipOverrideSpec = struct {
    eip: u16,
    enabled: bool,
};

/// Execution architecture family of an EVM chain.
pub const ChainFamily = enum {
    ethereum_l1,
    op_stack,
    arbitrum_orbit,
    custom_l1,
};

/// Where the EIP-1559 base fee (`gas_used * base_fee`) goes at transaction settlement.
pub const BaseFeeSink = union(enum) {
    /// Standard Ethereum EIP-1559: base fee is permanently burned from supply.
    burn,
    /// Fee-collector / burn-contract routing (e.g. Polygon PoS BurntContract, Gnosis 0x1559).
    collector: Address,
    /// Protocol-sponsored zero-fee transfer lane (e.g. Plasma USDT paymaster).
    sponsored_zero,
};

/// How gas fees are accounted against the sender at transaction settlement.
pub const GasAccountingModel = enum {
    /// Standard Ethereum: charge `gas_used * effective_gas_price`, refund unused gas.
    gas_used,
    /// Async execution DoS model (e.g. Monad): charge full `gas_limit * effective_gas_price`.
    gas_limit_upfront,
    /// OP Stack L2 model: execution fee + L1 DA fee + operator fee.
    op_stack_l1_da,
    /// Ethermint bills the larger of pre-refund EVM gas and its per-transaction gas floor.
    cosmos_ethermint,
    /// Arbitrum Nitro 2D gas model: L2 execution gas + L1 poster gas.
    arbitrum_2d,
};

/// Named EVM optimization profiles benchmarked and shipped for every chain.
pub const EvmProfile = enum {
    /// Default portable configuration matching standard `EvmConfig{}` knobs.
    portable,
    /// Chain-tuned interpreter: `track_state_dump = false`, chain-sized dispatch cache,
    /// unused L1 beacon/deposit/withdrawal system contracts disabled at comptime.
    optimized,
    /// `optimized` + bounded thread-local Keccak-256 cache (`enable_keccak_cache = true`).
    keccak_cached,
    /// `optimized` + Tier 2 native JIT with balanced admission (`tier_policy.call_threshold = 16`).
    jit_balanced,
    /// `optimized` + Tier 2 native JIT with aggressive admission (`tier_policy.call_threshold = 2`).
    jit_aggressive,
    /// Ablation profile: `optimized` with Tier 0 cold baseline disabled (`enable_cold_tier0 = false`).
    tier1_only,
    /// Ablation profile: `optimized` with superinstruction fusion disabled (`enable_fusion = false`).
    no_fusion,

    pub const ALL = [_]EvmProfile{
        .portable,
        .optimized,
        .keccak_cached,
        .jit_balanced,
        .jit_aggressive,
        .tier1_only,
        .no_fusion,
    };

    pub fn slug(self: EvmProfile) []const u8 {
        return switch (self) {
            .portable => "portable",
            .optimized => "optimized",
            .keccak_cached => "keccak-cached",
            .jit_balanced => "jit-balanced",
            .jit_aggressive => "jit-aggressive",
            .tier1_only => "tier1-only",
            .no_fusion => "no-fusion",
        };
    }
};

/// Complete consensus and performance-tuning specification for one EVM chain/fork.
pub const ChainSpec = struct {
    /// Human-readable lowercase slug (e.g. `"polygon"`, `"ethereum"`, `"base"`).
    name: []const u8,
    /// EIP-155 chain ID.
    chain_id: u64,
    /// Native gas currency symbol (e.g. `"ETH"`, `"POL"`, `"BNB"`, `"MON"`).
    native_symbol: []const u8,
    /// Architecture family.
    family: ChainFamily,
    /// Underlying Ethereum execution hardfork.
    hardfork: Hardfork,
    /// EIP overrides applied on top of `hardfork`.
    eip_overrides: []const EipOverrideSpec = &.{},
    /// Maximum deployed runtime bytecode size in bytes (EIP-170 override; default 24 KiB).
    max_bytecode_size: u32 = 24_576,
    /// Maximum initcode size in bytes (EIP-3860 override; default 48 KiB).
    max_initcode_size: u32 = 49_152,
    /// Typical or protocol block gas limit.
    block_gas_limit: u64 = 30_000_000,
    /// Per-transaction gas cap if enforced (e.g. EIP-7825 16,777,216 on Osaka+ / Polygon Madhugiri+).
    tx_gas_limit_cap: ?u64 = null,
    /// Target block time in milliseconds (used for cache/arena sizing and documentation).
    block_time_ms: u64 = 12_000,
    /// Base fee routing rule.
    base_fee_sink: BaseFeeSink = .burn,
    /// Module account receiving priority fees in place of the proposer.
    priority_fee_collector: ?Address = null,
    /// Gas fee accounting rule.
    gas_accounting: GasAccountingModel = .gas_used,
    /// Coreth disables the refund counter from Apricot Phase 1 onward.
    disable_refunds: bool = false,
    /// Opcode `0x44` reads the header difficulty at every fork, including forks that map to
    /// the Merge or later: the chain's client never adopted EIP-4399 beacon randomness.
    prevrandao_is_difficulty: bool = false,
    /// Whether EIP-4788 beacon roots run on this chain.
    enable_beacon_roots: bool = false,
    /// Whether EIP-2935 historical block hashes run on this chain.
    enable_historical_block_hashes: bool = false,
    /// Whether EIP-6110 validator deposits run on this chain.
    enable_validator_deposits: bool = false,
    /// Whether EIP-7002 validator withdrawals run on this chain.
    enable_validator_withdrawals: bool = false,
    /// Built-in Ethereum precompiles suppressed on this chain (e.g. KZG 0x0A on non-blob chains).
    disabled_precompiles: []const Address = &.{},
    /// Chain-specific precompile additions or replacements.
    precompile_entries: []const PrecompileEntry = &.{},
    /// Addresses warm at the start of every transaction beyond the fork's precompiles
    /// (e.g. stateful native precompiles such as Monad staking `0x1000`).
    warm_addresses: []const Address = &.{},
    /// Total gas of a cold account access (EIP-2929: 2600; Monad pricing version 1: 10_100).
    cold_account_access_cost: u64 = 2_600,
    /// Total gas of a cold storage slot access (EIP-2929: 2100; Monad pricing version 1: 8_100).
    cold_sload_cost: u64 = 2_100,
    /// Halt CREATE and CREATE2 inside an EIP-7702 delegated account (Monad).
    forbid_create_in_delegated: bool = false,
    blob_schedule: ?BlobScheduleParams = null,
    collect_blob_fee: bool = false,
    /// Recommended dispatch cache entry count for `.optimized` / `.jit_*` profiles.
    recommended_dispatch_entries: usize = 8_192,
    /// Recommended dispatch cache byte budget for `.optimized` / `.jit_*` profiles.
    recommended_dispatch_bytes: usize = 256 * 1024 * 1024,
    /// Recommended JIT cache capacity for `.jit_*` profiles.
    recommended_jit_capacity: usize = 4_096,
    /// Tier 1 / Tier 0 superinstruction fusion profile for this chain (defaults to the
    /// empirically optimized universal profile; override only with held-out proof).
    fusion_profile: FusionProfile = .default,

    /// Compile-time structural invariant check for a `ChainSpec`.
    pub fn validate(comptime self: ChainSpec) void {
        if (self.name.len == 0) @compileError("ChainSpec.name must not be empty");
        if (self.chain_id == 0) @compileError("ChainSpec.chain_id must be nonzero");
        if (self.max_bytecode_size == 0) @compileError("ChainSpec.max_bytecode_size must be nonzero");
        if (self.max_bytecode_size > 262_144) @compileError("ChainSpec.max_bytecode_size exceeds 256 KiB");
        if (self.max_initcode_size < self.max_bytecode_size) {
            @compileError("ChainSpec.max_initcode_size must be >= max_bytecode_size");
        }
        if (self.block_gas_limit == 0) @compileError("ChainSpec.block_gas_limit must be nonzero");
        if (self.block_time_ms == 0) @compileError("ChainSpec.block_time_ms must be nonzero");
        if (self.cold_account_access_cost <= 100) @compileError("ChainSpec cold account access must exceed 100");
        if (self.cold_sload_cost <= 100) @compileError("ChainSpec cold storage access must exceed 100");
    }

    /// True when this chain enforces a single-transaction gas cap.
    pub fn validateTxGasLimit(self: ChainSpec, gas_limit: u64) error{GasLimitExceedsCap}!void {
        if (self.tx_gas_limit_cap) |cap| {
            if (gas_limit > cap) return error.GasLimitExceedsCap;
        }
    }

    /// Safe `memory_limit` that never binds before gas for `block_gas_limit`.
    /// Default 0xFFFFFF costs 538,443,776 gas; chains above 500M block gas step up to 64 MiB.
    pub fn safeMemoryLimit(self: ChainSpec) u64 {
        const min_for_init: u64 = @as(u64, self.max_initcode_size) * 2;
        const base: u64 = if (self.block_gas_limit > 500_000_000)
            64 * 1024 * 1024
        else
            0xFFFFFF;
        return @max(base, min_for_init);
    }
};

const testing = std.testing;

test "ChainSpec validate and safeMemoryLimit" {
    const eth = ChainSpec{
        .name = "ethereum",
        .chain_id = 1,
        .native_symbol = "ETH",
        .family = .ethereum_l1,
        .hardfork = .OSAKA,
        .tx_gas_limit_cap = 16_777_216,
        .enable_beacon_roots = true,
        .enable_historical_block_hashes = true,
        .enable_validator_deposits = true,
        .enable_validator_withdrawals = true,
    };
    comptime eth.validate();
    try testing.expectEqual(@as(u64, 0xFFFFFF), eth.safeMemoryLimit());
    try eth.validateTxGasLimit(16_777_216);
    try testing.expectError(error.GasLimitExceedsCap, eth.validateTxGasLimit(16_777_217));

    const mega_gas = ChainSpec{
        .name = "high-gas",
        .chain_id = 4217,
        .native_symbol = "USD",
        .family = .custom_l1,
        .hardfork = .OSAKA,
        .block_gas_limit = 600_000_000,
    };
    comptime mega_gas.validate();
    try testing.expectEqual(@as(u64, 64 * 1024 * 1024), mega_gas.safeMemoryLimit());
}

test "EvmProfile ALL covers every enum tag with distinct slugs" {
    try testing.expectEqual(@typeInfo(EvmProfile).@"enum".field_names.len, EvmProfile.ALL.len);
    for (EvmProfile.ALL, 0..) |a, i| {
        try testing.expect(a.slug().len > 0);
        for (EvmProfile.ALL[i + 1 ..]) |b| {
            try testing.expect(!std.mem.eql(u8, a.slug(), b.slug()));
        }
    }
}
