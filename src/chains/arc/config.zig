//! Arc `ChainSpec` builder and configuration presets.
//!
//! Combines the Arc hardfork schedule, Osaka EVM rules, beneficiary fee routing, the
//! EIP-7825 transaction gas cap, and dispatch/JIT cache budgets sized for a
//! stablecoin-payment workload.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const arc_precompiles = @import("precompiles.zig");
const system_contracts = @import("system_contracts.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const ArcChain = hardforks.ArcChain;
pub const ArcSpecId = hardforks.ArcSpecId;

/// Comptime-friendly Arc configuration: network + Arc hardfork.
pub const ArcConfig = struct {
    chain: ArcChain = .mainnet,
    spec: ArcSpecId = ArcSpecId.DEFAULT,

    pub const MAINNET = ArcConfig{ .chain = .mainnet, .spec = ArcSpecId.DEFAULT };
    pub const TESTNET = ArcConfig{ .chain = .testnet, .spec = ArcSpecId.DEFAULT };
    pub const DEFAULT = MAINNET;

    pub fn atTimestamp(chain: ArcChain, timestamp: u64) hardforks.ScheduleError!ArcConfig {
        return .{ .chain = chain, .spec = try chain.schedule().specAt(timestamp) };
    }

    pub fn chainId(self: ArcConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the canonical, comptime-validated `ChainSpec` for Arc `chain` at `spec`.
pub fn chainSpec(comptime chain: ArcChain, comptime spec: ArcSpecId) ChainSpec {
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "USDC",
        .family = .custom_l1,
        .hardfork = spec.toEthHardfork(),
        // Osaka opcodes stay complete: blob transactions are rejected by the host, so
        // BLOBHASH returns 0 and BLOBBASEFEE returns 1 as on the live chain.
        .eip_overrides = &.{},
        .max_bytecode_size = 24_576,
        .max_initcode_size = 49_152,
        .block_gas_limit = hardforks.BLOCK_GAS_LIMIT_DEFAULT,
        .tx_gas_limit_cap = hardforks.TX_GAS_LIMIT_CAP,
        .block_time_ms = hardforks.BLOCK_TIME_MS,
        // Base fee and priority fee both go to the block beneficiary. `ArcHost` routes the
        // base fee to each block's `coinbase`; the genesis coinbase is the static default.
        .base_fee_sink = .{ .collector = system_contracts.genesisCoinbase(chain) },
        .gas_accounting = .gas_used,
        .enable_beacon_roots = false,
        // The executor's only Ethereum system call is the EIP-2935 history contract.
        .enable_historical_block_hashes = true,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = arc_precompiles.disabledPrecompiles(spec),
        .warm_addresses = arc_precompiles.warmAddresses(spec),
        // 0.5 s blocks at 30M gas dominated by one hot contract pair (the USDC proxy and
        // implementation) plus payment and FX routers: a small, very hot contract set.
        .recommended_dispatch_entries = 8_192,
        .recommended_dispatch_bytes = 256 * 1024 * 1024,
        .recommended_jit_capacity = 4_096,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (Zero8).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, ArcSpecId.DEFAULT);
/// Default Testnet `ChainSpec` (Zero8).
pub const TESTNET_SPEC: ChainSpec = chainSpec(.testnet, ArcSpecId.DEFAULT);

const testing = std.testing;

test "Arc chainSpec validates for every ArcSpecId on Mainnet and Testnet" {
    @setEvalBranchQuota(20_000);
    inline for (ArcSpecId.ALL) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 5_042), m.chain_id);
        try testing.expectEqualStrings("arc", m.name);
        try testing.expectEqualStrings("USDC", m.native_symbol);
        try testing.expectEqual(chain_spec.Hardfork.OSAKA, m.hardfork);
        try testing.expectEqual(@as(u64, 30_000_000), m.block_gas_limit);
        try testing.expectEqual(@as(?u64, 16_777_216), m.tx_gas_limit_cap);
        try testing.expectEqual(@as(u64, 500), m.block_time_ms);
        try testing.expect(!m.enable_beacon_roots);
        try testing.expect(m.enable_historical_block_hashes);
        try testing.expectEqual(@as(usize, 0), m.disabled_precompiles.len);
        try testing.expect(m.base_fee_sink.collector.equals(system_contracts.MAINNET_GENESIS_COINBASE));

        const t = comptime chainSpec(.testnet, spec);
        try testing.expectEqual(@as(u64, 5_042_002), t.chain_id);
        try testing.expectEqualStrings("arc-testnet", t.name);
    }
    const cfg = try ArcConfig.atTimestamp(.mainnet, hardforks.MAINNET.zero9);
    try testing.expectEqual(ArcSpecId.ZERO9, cfg.spec);
    try testing.expectEqual(@as(u64, 5_042), cfg.chainId());
    try testing.expectError(error.PreZero6Timestamp, ArcConfig.atTimestamp(.testnet, 0));
    try testing.expectEqual(ArcSpecId.ZERO8, ArcConfig.DEFAULT.spec);
}
