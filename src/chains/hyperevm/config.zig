//! HyperEVM `ChainSpec` builder and configuration presets.
//!
//! Combines the Cancun-without-blobs rule set, burned base fees, MRB precompile repricing,
//! the warm HyperCore read precompile range, and dispatch/JIT cache budgets.
//!
//! The dual-block kind is a per-block runtime property (`Block.gas_limit`), not a comptime
//! one: both kinds share one EVM configuration, so the spec carries the big-block limit as the
//! frame gas capacity and `HyperEvmHost` enforces each block's own limit.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const dual_block = @import("dual_block.zig");
const hardforks = @import("hardforks.zig");
const hyper_precompiles = @import("precompiles.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const HyperEvmChain = hardforks.HyperEvmChain;
pub const HlSpecId = hardforks.HlSpecId;
pub const DualBlockKind = dual_block.DualBlockKind;

/// Comptime-friendly HyperEVM configuration: network + HL spec.
pub const HyperEvmConfig = struct {
    chain: HyperEvmChain = .mainnet,
    spec: HlSpecId = HlSpecId.DEFAULT,

    pub const MAINNET = HyperEvmConfig{ .chain = .mainnet, .spec = HlSpecId.DEFAULT };
    pub const TESTNET = HyperEvmConfig{ .chain = .testnet, .spec = HlSpecId.DEFAULT };
    pub const DEFAULT = MAINNET;

    pub fn atBlock(chain: HyperEvmChain, block_number: u64) HyperEvmConfig {
        return .{ .chain = chain, .spec = chain.schedule().specAt(block_number) };
    }

    pub fn chainId(self: HyperEvmConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the canonical, comptime-validated `ChainSpec` for HyperEVM `chain` at `spec`.
pub fn chainSpec(comptime chain: HyperEvmChain, comptime spec: HlSpecId) ChainSpec {
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "HYPE",
        .family = .custom_l1,
        .hardfork = spec.toEthHardfork(),
        // Cancun opcodes stay complete: BLOBHASH returns 0 and BLOBBASEFEE returns 1 on the
        // live chain, and blob transactions simply never occur.
        .eip_overrides = &.{},
        .max_bytecode_size = 24_576,
        .max_initcode_size = 49_152,
        .block_gas_limit = dual_block.BIG_BLOCK_GAS_LIMIT,
        .tx_gas_limit_cap = null,
        .block_time_ms = dual_block.SMALL_BLOCK_TIME_MS,
        .base_fee_sink = .burn,
        .gas_accounting = .gas_used,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = &.{},
        .precompile_entries = hyper_precompiles.entries(spec),
        // HyperEVM does not accept EIP-4844 blob transactions (zero blob schedule).
        .blob_schedule = .{ .target = 0, .max = 0, .base_fee_update_fraction = 1 },
        // 1 s small blocks at 3M gas plus 30M big blocks for deployments: a moderate active
        // contract set dominated by DeFi routers reading HyperCore prices.
        .recommended_dispatch_entries = 8_192,
        .recommended_dispatch_bytes = 256 * 1024 * 1024,
        .recommended_jit_capacity = 4_096,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (MRB / `HlSpecId.V2` tip).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, HlSpecId.DEFAULT);
/// Default Testnet `ChainSpec` (MRB / `HlSpecId.V2` tip).
pub const TESTNET_SPEC: ChainSpec = chainSpec(.testnet, HlSpecId.DEFAULT);

const testing = std.testing;

test "HyperEvm chainSpec validates for every HlSpecId on Mainnet and Testnet" {
    inline for (HlSpecId.ALL) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 999), m.chain_id);
        try testing.expectEqualStrings("HYPE", m.native_symbol);
        try testing.expectEqual(spec.toEthHardfork(), m.hardfork);
        try testing.expectEqual(@as(u64, 30_000_000), m.block_gas_limit);
        try testing.expect(m.base_fee_sink == .burn);
        try testing.expect(m.tx_gas_limit_cap == null);
        try testing.expect(!m.enable_beacon_roots);
        try testing.expectEqual(@as(usize, 0), m.disabled_precompiles.len);

        const t = comptime chainSpec(.testnet, spec);
        try testing.expectEqual(@as(u64, 998), t.chain_id);
    }
    try testing.expectEqual(@as(usize, 21), comptime chainSpec(.mainnet, .V1).precompile_entries.len);
    try testing.expectEqual(@as(usize, 28), MAINNET_SPEC.precompile_entries.len);
    try testing.expectEqualStrings("hyperevm-testnet", TESTNET_SPEC.name);
}

test "HyperEvm HyperEvmConfig.atBlock selects the HL spec by height" {
    const before = HyperEvmConfig.atBlock(.mainnet, hardforks.MAINNET.mrb - 1);
    try testing.expectEqual(HlSpecId.V1, before.spec);
    const after = HyperEvmConfig.atBlock(.mainnet, hardforks.MAINNET.mrb);
    try testing.expectEqual(HlSpecId.V2, after.spec);
    try testing.expectEqual(@as(u64, 999), after.chainId());
    try testing.expectEqual(@as(u64, 998), HyperEvmConfig.TESTNET.chainId());
    try testing.expectEqual(DualBlockKind.small, DualBlockKind.fromGasLimit(3_000_000).?);
}
