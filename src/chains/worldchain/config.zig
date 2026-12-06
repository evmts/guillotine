//! World Chain `ChainSpec` builder and configuration presets.
//!
//! Combines the OP Stack spec's Ethereum fork, World Chain's two-second blocks and
//! 100M genesis gas limit, the `BaseFeeVault` base-fee sink, the `SequencerFeeVault`
//! priority-fee recipient, the OP Stack precompile set, and dispatch/JIT cache
//! budgets sized for World App mini-app, Safe and ERC-4337 bundle traffic.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const wc_eip1559 = @import("eip1559.zig");
const wc_precompiles = @import("precompiles.zig");
const system_contracts = @import("system_contracts.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const WorldChain = hardforks.WorldChain;
pub const OpSpecId = hardforks.OpSpecId;

/// Latest OP Stack spec this module models for World Chain.
pub const DEFAULT_SPEC: OpSpecId = .JOVIAN;
/// Target block time of both networks in milliseconds.
pub const BLOCK_TIME_MS: u64 = hardforks.BLOCK_TIME_SECONDS * 1_000;

/// Comptime-friendly World Chain configuration: network + OP Stack spec.
pub const WorldChainConfig = struct {
    chain: WorldChain = .mainnet,
    spec: OpSpecId = DEFAULT_SPEC,

    pub const MAINNET = WorldChainConfig{ .chain = .mainnet, .spec = DEFAULT_SPEC };
    pub const SEPOLIA = WorldChainConfig{ .chain = .sepolia, .spec = DEFAULT_SPEC };
    pub const DEFAULT = MAINNET;

    /// Configuration of the block produced at `timestamp`.
    pub fn atTimestamp(chain: WorldChain, timestamp: u64) hardforks.ScheduleError!WorldChainConfig {
        return .{ .chain = chain, .spec = try chain.schedule().specAt(timestamp) };
    }

    pub fn chainId(self: WorldChainConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the canonical, comptime-validated `ChainSpec` for World Chain `chain` at `spec`.
pub fn chainSpec(comptime chain: WorldChain, comptime spec: OpSpecId) ChainSpec {
    if (!hardforks.isSupported(spec)) @compileError("World Chain runs Ecotone through Jovian only");
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "ETH",
        .family = .op_stack,
        .hardfork = spec.toEthHardfork(),
        .max_bytecode_size = 24_576,
        .max_initcode_size = 49_152,
        .block_gas_limit = wc_eip1559.GENESIS_GAS_LIMIT,
        .tx_gas_limit_cap = null,
        .block_time_ms = BLOCK_TIME_MS,
        .base_fee_sink = .{ .collector = system_contracts.BASE_FEE_VAULT },
        .priority_fee_collector = system_contracts.SEQUENCER_FEE_VAULT,
        .gas_accounting = .op_stack_l1_da,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = wc_precompiles.disabledPrecompiles(spec),
        .precompile_entries = wc_precompiles.entries(spec),
        // World Chain traffic concentrates on a few hot contracts (PBHEntryPoint,
        // the ERC-4337 EntryPoint, Safe singletons, WLD and USDC) plus a long tail of
        // mini-app contracts: size the dispatch and JIT caches for both.
        .recommended_dispatch_entries = 16_384,
        .recommended_dispatch_bytes = 512 * 1024 * 1024,
        .recommended_jit_capacity = 8_192,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (Jovian).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, DEFAULT_SPEC);
/// Default Sepolia `ChainSpec` (Jovian).
pub const SEPOLIA_SPEC: ChainSpec = chainSpec(.sepolia, DEFAULT_SPEC);

const testing = std.testing;

test "World Chain chainSpec validates for every supported spec on Mainnet and Sepolia" {
    @setEvalBranchQuota(20_000);
    inline for (hardforks.SUPPORTED_SPECS) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 480), m.chain_id);
        try testing.expectEqualStrings("worldchain", m.name);
        try testing.expectEqualStrings("ETH", m.native_symbol);
        try testing.expectEqual(chain_spec.ChainFamily.op_stack, m.family);
        try testing.expectEqual(spec.toEthHardfork(), m.hardfork);
        try testing.expectEqual(@as(u64, 100_000_000), m.block_gas_limit);
        try testing.expectEqual(@as(u64, 2_000), m.block_time_ms);
        try testing.expectEqual(chain_spec.GasAccountingModel.op_stack_l1_da, m.gas_accounting);
        try testing.expect(m.base_fee_sink.collector.equals(system_contracts.BASE_FEE_VAULT));
        try testing.expect(m.priority_fee_collector.?.equals(system_contracts.SEQUENCER_FEE_VAULT));
        try testing.expect(m.tx_gas_limit_cap == null);
        try testing.expect(!m.enable_beacon_roots);
        try testing.expectEqual((comptime wc_precompiles.entries(spec)).len, m.precompile_entries.len);

        const s = comptime chainSpec(.sepolia, spec);
        try testing.expectEqual(@as(u64, 4_801), s.chain_id);
        try testing.expectEqualStrings("worldchain-sepolia", s.name);
    }
    try testing.expectEqual(chain_spec.Hardfork.CANCUN, (comptime chainSpec(.mainnet, .ECOTONE)).hardfork);
    try testing.expectEqual(chain_spec.Hardfork.CANCUN, (comptime chainSpec(.mainnet, .HOLOCENE)).hardfork);
    try testing.expectEqual(chain_spec.Hardfork.PRAGUE, MAINNET_SPEC.hardfork);
    try testing.expectEqual(@as(usize, 5), MAINNET_SPEC.precompile_entries.len);
}

test "WorldChainConfig resolves the spec from a block timestamp" {
    const genesis = try WorldChainConfig.atTimestamp(.mainnet, hardforks.MAINNET.genesis_time);
    try testing.expectEqual(OpSpecId.ECOTONE, genesis.spec);
    const holocene = try WorldChainConfig.atTimestamp(.mainnet, hardforks.MAINNET.holocene);
    try testing.expectEqual(OpSpecId.HOLOCENE, holocene.spec);
    try testing.expectEqual(@as(u64, 480), holocene.chainId());
    const sepolia = try WorldChainConfig.atTimestamp(.sepolia, hardforks.SEPOLIA.jovian);
    try testing.expectEqual(OpSpecId.JOVIAN, sepolia.spec);
    try testing.expectEqual(@as(u64, 4_801), sepolia.chainId());
    try testing.expectError(
        error.UnmodeledKarstUpgrade,
        WorldChainConfig.atTimestamp(.mainnet, hardforks.MAINNET.karst),
    );
    try testing.expectError(error.BeforeGenesis, WorldChainConfig.atTimestamp(.sepolia, 0));
    try testing.expectEqual(OpSpecId.JOVIAN, WorldChainConfig.DEFAULT.spec);
    try testing.expectEqual(WorldChain.sepolia, WorldChainConfig.SEPOLIA.chain);
}
