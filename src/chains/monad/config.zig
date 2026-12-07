//! Monad `ChainSpec` builder and configuration presets.
//!
//! Combines Monad revision rules: 128 KiB code and 256 KiB initcode limits,
//! gas-limit charging, pricing version 1 cold access and precompile prices, the
//! 30M transaction gas cap, the staking precompile, and dispatch/JIT cache budgets
//! sized for 150M to 200M gas blocks.
//!
//! `chainSpec` builds only revisions whose execution rules Guillotine implements:
//! the Prague-based MONAD_FOUR through MONAD_EIGHT. Earlier revisions predate the
//! staking contract (and MONAD_TWO and MONAD_THREE allow 128 KiB code under a
//! 48 KiB initcode limit, which `ChainSpec.validate` rejects). MONAD_NINE (MIP-3
//! linear memory cost and 8 MiB memory bound, MIP-4 reserve balance precompile)
//! and MONAD_TEN (MIP-8 page-based storage pricing) change
//! opcode gas inside the interpreter and the JIT; they are a compile error here
//! until the EVM core implements them, so no caller gets a spec that prices gas
//! differently from the chain.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const fees = @import("fees.zig");
const monad_precompiles = @import("precompiles.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const EipOverrideSpec = chain_spec.EipOverrideSpec;
pub const MonadChain = hardforks.MonadChain;
pub const MonadRevision = hardforks.MonadRevision;

/// Latest revision whose execution rules `chainSpec` builds.
pub const LATEST_SUPPORTED = MonadRevision.MONAD_EIGHT;

/// Earliest revision `chainSpec` builds (Prague, EIP-7702, staking, reserve balance).
pub const EARLIEST_SUPPORTED = MonadRevision.MONAD_FOUR;

/// True when `chainSpec` builds `rev`.
pub fn isSupported(rev: MonadRevision) bool {
    return rev.isAtLeast(EARLIEST_SUPPORTED) and !rev.mip3Active() and !rev.mip8Active();
}

/// Comptime-friendly Monad configuration: network + revision.
pub const MonadConfig = struct {
    chain: MonadChain = .mainnet,
    revision: MonadRevision = LATEST_SUPPORTED,

    pub const MAINNET = MonadConfig{ .chain = .mainnet, .revision = LATEST_SUPPORTED };
    pub const TESTNET = MonadConfig{ .chain = .testnet, .revision = LATEST_SUPPORTED };
    pub const DEFAULT = MAINNET;

    /// Configuration of the block with `timestamp`, or an error when the chain ran a
    /// revision at that time that `chainSpec` does not build.
    pub fn atTimestamp(chain: MonadChain, timestamp: u64) error{UnsupportedRevision}!MonadConfig {
        const rev = chain.schedule().revisionAt(timestamp);
        if (!isSupported(rev)) return error.UnsupportedRevision;
        return .{ .chain = chain, .revision = rev };
    }

    pub fn chainId(self: MonadConfig) u64 {
        return self.chain.chainId();
    }
};

fn eipOverrides(comptime rev: MonadRevision) []const EipOverrideSpec {
    // Monad has no blob transactions (`eip_4844_active` is false); the blob opcodes
    // and the point evaluation precompile stay. Before Prague there is nothing else
    // to turn off.
    _ = rev;
    return &.{};
}

/// Build the canonical, comptime-validated `ChainSpec` for Monad `chain` at `rev`.
pub fn chainSpec(comptime chain: MonadChain, comptime rev: MonadRevision) ChainSpec {
    if (rev.isBefore(EARLIEST_SUPPORTED)) {
        @compileError("Monad " ++ @tagName(rev) ++ " predates MONAD_FOUR, the earliest revision built here");
    }
    if (rev.mip3Active()) {
        @compileError("Monad " ++ @tagName(rev) ++ " needs MIP-3 (linear memory cost, 8 MiB memory " ++
            "bound) and MIP-4 (reserve balance precompile), which the EVM core does not implement");
    }
    if (rev.mip8Active()) {
        @compileError("Monad " ++ @tagName(rev) ++ " needs MIP-8 (page-based storage pricing), " ++
            "which the EVM core does not implement");
    }
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "MON",
        .family = .custom_l1,
        .hardfork = rev.toEthHardfork(),
        .eip_overrides = eipOverrides(rev),
        .max_bytecode_size = rev.maxCodeSize(),
        .max_initcode_size = rev.maxInitCodeSize(),
        .block_gas_limit = rev.blockGasLimit(),
        .tx_gas_limit_cap = hardforks.TX_GAS_LIMIT_CAP,
        .block_time_ms = rev.blockTimeMs(),
        .base_fee_sink = .burn,
        .gas_accounting = if (rev.chargesGasLimit()) .gas_limit_upfront else .gas_used,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .precompile_entries = monad_precompiles.entries(rev),
        .warm_addresses = monad_precompiles.statefulPrecompiles(rev),
        .cold_account_access_cost = fees.coldAccountAccessCost(rev),
        .cold_sload_cost = fees.coldSloadCost(rev),
        .forbid_create_in_delegated = true,
        // Monad does not accept EIP-4844 blob transactions (zero blob schedule).
        .blob_schedule = .{ .target = 0, .max = 0, .base_fee_update_fraction = 1 },
        // 128 KiB contracts and 150M to 200M gas blocks every 400 ms: large schedules
        // and a broad set of hot contracts per block.
        .recommended_dispatch_entries = 16_384,
        .recommended_dispatch_bytes = 1024 * 1024 * 1024,
        .recommended_jit_capacity = 8_192,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (`LATEST_SUPPORTED`).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, LATEST_SUPPORTED);
/// Default Testnet `ChainSpec` (`LATEST_SUPPORTED`).
pub const TESTNET_SPEC: ChainSpec = chainSpec(.testnet, LATEST_SUPPORTED);

const testing = std.testing;

test "Monad chainSpec: every supported revision validates on Mainnet and Testnet" {
    @setEvalBranchQuota(20_000);
    inline for (MonadRevision.ALL) |rev| {
        if (comptime !isSupported(rev)) continue;
        const m = comptime chainSpec(.mainnet, rev);
        try testing.expectEqual(@as(u64, 143), m.chain_id);
        try testing.expectEqualStrings("MON", m.native_symbol);
        try testing.expectEqual(rev.maxCodeSize(), m.max_bytecode_size);
        try testing.expectEqual(rev.maxInitCodeSize(), m.max_initcode_size);
        try testing.expectEqual(rev.blockGasLimit(), m.block_gas_limit);
        try testing.expectEqual(@as(?u64, 30_000_000), m.tx_gas_limit_cap);
        try testing.expect(!m.enable_beacon_roots);
        const t = comptime chainSpec(.testnet, rev);
        try testing.expectEqual(@as(u64, 10_143), t.chain_id);
    }
}

test "Monad chainSpec: MONAD_EIGHT carries the published Monad divergences" {
    const spec = MAINNET_SPEC;
    try testing.expectEqualStrings("monad", spec.name);
    try testing.expectEqual(@as(u32, 131_072), spec.max_bytecode_size);
    try testing.expectEqual(@as(u32, 262_144), spec.max_initcode_size);
    try testing.expectEqual(chain_spec.GasAccountingModel.gas_limit_upfront, spec.gas_accounting);
    try testing.expectEqual(@as(u64, 10_100), spec.cold_account_access_cost);
    try testing.expectEqual(@as(u64, 8_100), spec.cold_sload_cost);
    try testing.expectEqual(@as(u64, 200_000_000), spec.block_gas_limit);
    try testing.expectEqual(@as(usize, 7), spec.precompile_entries.len);
    try testing.expectEqual(@as(usize, 1), spec.warm_addresses.len);
    try testing.expect(spec.warm_addresses[0].equals(monad_precompiles.STAKING_ADDRESS));
    try testing.expect(spec.base_fee_sink == .burn);
    try spec.validateTxGasLimit(30_000_000);
    try testing.expectError(error.GasLimitExceedsCap, spec.validateTxGasLimit(30_000_001));

    const six = comptime chainSpec(.mainnet, .MONAD_SIX);
    try testing.expectEqual(@as(u64, 2_600), six.cold_account_access_cost);
    try testing.expectEqual(@as(u64, 2_100), six.cold_sload_cost);
    try testing.expectEqual(@as(usize, 1), six.precompile_entries.len);
    const four = comptime chainSpec(.testnet, .MONAD_FOUR);
    try testing.expectEqual(chain_spec.GasAccountingModel.gas_limit_upfront, four.gas_accounting);
    try testing.expectEqual(@as(u64, 150_000_000), four.block_gas_limit);
}

test "Monad config: atTimestamp resolves supported revisions and rejects MIP-3 and MIP-8 eras" {
    const seven = try MonadConfig.atTimestamp(.mainnet, 1_762_525_800);
    try testing.expectEqual(MonadRevision.MONAD_SEVEN, seven.revision);
    try testing.expectEqual(@as(u64, 143), seven.chainId());
    const eight = try MonadConfig.atTimestamp(.testnet, 1_763_562_600);
    try testing.expectEqual(MonadRevision.MONAD_EIGHT, eight.revision);
    try testing.expectError(error.UnsupportedRevision, MonadConfig.atTimestamp(.mainnet, 1_773_930_600));
    try testing.expectError(error.UnsupportedRevision, MonadConfig.atTimestamp(.mainnet, 1_788_359_400));
    try testing.expectError(error.UnsupportedRevision, MonadConfig.atTimestamp(.mainnet, 0));
    try testing.expect(isSupported(.MONAD_FOUR) and !isSupported(.MONAD_THREE));
    try testing.expect(isSupported(.MONAD_EIGHT) and !isSupported(.MONAD_NINE) and !isSupported(.MONAD_TEN));
    try testing.expectEqual(MonadRevision.MONAD_EIGHT, LATEST_SUPPORTED);
}
