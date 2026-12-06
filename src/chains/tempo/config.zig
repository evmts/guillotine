//! Tempo `ChainSpec` builder and configuration presets.
//!
//! Combines the Osaka EVM, the fork's Ethereum precompile set, the 500M block gas
//! limit and the per-fork transaction gas cap. Fees are TIP-20 denominated and
//! settled by `TempoHost` through the fee manager, so the native base-fee sink is
//! `.burn` of a balance that is always zero.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const tempo_precompiles = @import("precompiles.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const EipOverrideSpec = chain_spec.EipOverrideSpec;
pub const TempoChain = hardforks.TempoChain;
pub const TempoSpecId = hardforks.TempoSpecId;

/// Comptime-friendly Tempo configuration: network + fork.
pub const TempoConfig = struct {
    chain: TempoChain = .mainnet,
    spec: TempoSpecId = TempoSpecId.HOST,

    pub const MAINNET = TempoConfig{ .chain = .mainnet, .spec = TempoSpecId.HOST };
    pub const MODERATO = TempoConfig{ .chain = .moderato, .spec = TempoSpecId.HOST };
    pub const DEFAULT = MAINNET;

    pub fn atTimestamp(chain: TempoChain, timestamp: u64) TempoConfig {
        return .{ .chain = chain, .spec = chain.schedule().specAt(timestamp) };
    }

    pub fn chainId(self: TempoConfig) u64 {
        return self.chain.chainId();
    }
};

/// Tempo has no blobs: type-3 transactions are not accepted on any fork.
const EIP_OVERRIDES = [_]EipOverrideSpec{.{ .eip = 4844, .enabled = false }};

/// Build the canonical, comptime-validated `ChainSpec` for Tempo `chain` at `spec`.
pub fn chainSpec(comptime chain: TempoChain, comptime spec: TempoSpecId) ChainSpec {
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "USD",
        .family = .custom_l1,
        .hardfork = spec.toEthHardfork(),
        .eip_overrides = &EIP_OVERRIDES,
        .block_gas_limit = hardforks.BLOCK_GAS_LIMIT,
        .tx_gas_limit_cap = spec.txGasLimitCap(),
        .block_time_ms = hardforks.BLOCK_TIME_MS,
        .base_fee_sink = .burn,
        .gas_accounting = .gas_used,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = tempo_precompiles.disabledPrecompiles(spec),
        .precompile_entries = tempo_precompiles.entries(spec),
        // Payments dominate: few distinct contracts, many TIP-20 precompile calls.
        .recommended_dispatch_entries = 16_384,
        .recommended_dispatch_bytes = 512 * 1024 * 1024,
        .recommended_jit_capacity = 8_192,
    };
    comptime built.validate();
    return built;
}

/// Mainnet (Presto) `ChainSpec` at the fork `TempoHost` executes.
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, TempoSpecId.HOST);
/// Moderato testnet `ChainSpec` at the fork `TempoHost` executes.
pub const MODERATO_SPEC: ChainSpec = chainSpec(.moderato, TempoSpecId.HOST);

const testing = std.testing;

test "Tempo chainSpec validates for every fork on Mainnet and Moderato" {
    @setEvalBranchQuota(40_000);
    inline for (TempoSpecId.ALL) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 4_217), m.chain_id);
        try testing.expectEqual(@as(u64, 500_000_000), m.block_gas_limit);
        try testing.expectEqual(@as(?u64, spec.txGasLimitCap()), m.tx_gas_limit_cap);
        try testing.expectEqual(@as(u64, 500), m.block_time_ms);
        try testing.expect(!m.enable_beacon_roots);
        const t = comptime chainSpec(.moderato, spec);
        try testing.expectEqual(@as(u64, 42_431), t.chain_id);
    }
    try testing.expectEqualStrings("tempo", MAINNET_SPEC.name);
    try testing.expectEqualStrings("tempo-moderato", MODERATO_SPEC.name);
    // At exactly 500M the default 0xFFFFFF memory limit already outprices the block
    // (538,443,776 gas), so the 64 MiB step applies only above 500M.
    try testing.expectEqual(@as(u64, 0xFFFFFF), MAINNET_SPEC.safeMemoryLimit());
    try testing.expectEqual(@as(usize, 1), MAINNET_SPEC.disabled_precompiles.len);

    try testing.expectEqual(TempoSpecId.T0, TempoConfig.atTimestamp(.mainnet, 0).spec);
    try testing.expectEqual(TempoSpecId.T2, TempoConfig.atTimestamp(.mainnet, 1_774_965_600).spec);
    try testing.expectEqual(@as(u64, 42_431), TempoConfig.MODERATO.chainId());
}
