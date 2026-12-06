//! Plasma `ChainSpec` builder and configuration presets.
//!
//! Combines Prague rules, the zero blob schedule from the genesis files, burned
//! EIP-1559 base fees, the 36M block gas limit, and dispatch/JIT cache budgets
//! sized for a stablecoin-payment workload.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const plasma_precompiles = @import("precompiles.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const BaseFeeSink = chain_spec.BaseFeeSink;
pub const BlobScheduleParams = chain_spec.BlobScheduleParams;
pub const PlasmaChain = hardforks.PlasmaChain;
pub const PlasmaSpecId = hardforks.PlasmaSpecId;

/// Genesis `blobSchedule`: `target = 0`, `max = 0`, so every blob transaction is invalid.
pub const BLOB_SCHEDULE = BlobScheduleParams{
    .target = 0,
    .max = 0,
    .base_fee_update_fraction = 5_007_716,
};

/// Sink tag of the sponsored zero-fee USDT0 lane (the sender pays zero XPL).
pub const SPONSORED_LANE_SINK: BaseFeeSink = .sponsored_zero;

/// Comptime-friendly Plasma configuration: network + execution spec.
pub const PlasmaConfig = struct {
    chain: PlasmaChain = .mainnet,
    spec: PlasmaSpecId = PlasmaSpecId.DEFAULT,

    pub const MAINNET = PlasmaConfig{ .chain = .mainnet, .spec = PlasmaSpecId.DEFAULT };
    pub const TESTNET = PlasmaConfig{ .chain = .testnet, .spec = PlasmaSpecId.DEFAULT };
    pub const DEFAULT = MAINNET;

    pub fn atBlock(chain: PlasmaChain, block_number: u64, timestamp: u64) error{PrePragueBlock}!PlasmaConfig {
        const spec = chain.schedule().specAt(block_number, timestamp) orelse return error.PrePragueBlock;
        return .{ .chain = chain, .spec = spec };
    }

    pub fn chainId(self: PlasmaConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the canonical, comptime-validated `ChainSpec` for Plasma `chain` at `spec`.
pub fn chainSpec(comptime chain: PlasmaChain, comptime spec: PlasmaSpecId) ChainSpec {
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "XPL",
        .family = .custom_l1,
        .hardfork = spec.toEthHardfork(),
        .max_bytecode_size = spec.maxCodeSize(),
        .max_initcode_size = spec.maxInitCodeSize(),
        .block_gas_limit = hardforks.BLOCK_GAS_LIMIT,
        .tx_gas_limit_cap = spec.txGasLimitCap(),
        .block_time_ms = hardforks.BLOCK_TIME_MS,
        // Standard lane: the XPL base fee is burned. The sponsored lane is `SPONSORED_LANE_SINK`.
        .base_fee_sink = .burn,
        .gas_accounting = .gas_used,
        // Stock Reth Prague: the genesis allocs carry all four system contracts.
        .enable_beacon_roots = true,
        .enable_historical_block_hashes = true,
        .enable_validator_deposits = true,
        .enable_validator_withdrawals = true,
        .disabled_precompiles = plasma_precompiles.disabledPrecompiles(spec),
        .precompile_entries = plasma_precompiles.entries(spec),
        .blob_schedule = BLOB_SCHEDULE,
        // Payment traffic concentrates on a few hot token and router contracts at 1s blocks.
        .recommended_dispatch_entries = 8_192,
        .recommended_dispatch_bytes = 256 * 1024 * 1024,
        .recommended_jit_capacity = 4_096,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (Prague).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, PlasmaSpecId.DEFAULT);
/// Default Testnet `ChainSpec` (Prague).
pub const TESTNET_SPEC: ChainSpec = chainSpec(.testnet, PlasmaSpecId.DEFAULT);

const testing = std.testing;

test "Plasma chainSpec validates for every spec on Mainnet and Testnet" {
    inline for (PlasmaSpecId.ALL) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 9_745), m.chain_id);
        try testing.expectEqualStrings("XPL", m.native_symbol);
        try testing.expectEqual(@as(u64, 36_000_000), m.block_gas_limit);
        try testing.expectEqual(@as(u64, 1_000), m.block_time_ms);
        try testing.expect(m.base_fee_sink == .burn);
        try testing.expect(m.tx_gas_limit_cap == null);
        try testing.expectEqual(@as(u64, 0), m.blob_schedule.?.max);
        try testing.expect(m.enable_historical_block_hashes);

        const t = comptime chainSpec(.testnet, spec);
        try testing.expectEqual(@as(u64, 9_746), t.chain_id);
    }
    try testing.expect(SPONSORED_LANE_SINK == .sponsored_zero);
    const cfg = try PlasmaConfig.atBlock(.mainnet, 33_300_000, 1_790_000_000);
    try testing.expectEqual(PlasmaSpecId.PRAGUE, cfg.spec);
    try testing.expectEqual(@as(u64, 9_745), cfg.chainId());
}
