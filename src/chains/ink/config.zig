//! Ink `ChainSpec` builder and configuration presets.
//!
//! Combines the OP Stack spec's Ethereum fork, Ink's one-second blocks and 30M
//! genesis gas limit, the `BaseFeeVault` base-fee sink, the `SequencerFeeVault`
//! priority-fee recipient, the OP Stack precompile set, and dispatch/JIT cache
//! budgets sized for a DeFi-heavy L2.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const ink_eip1559 = @import("eip1559.zig");
const ink_precompiles = @import("precompiles.zig");
const system_contracts = @import("system_contracts.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const InkChain = hardforks.InkChain;
pub const OpSpecId = hardforks.OpSpecId;

/// Latest OP Stack spec this module models for Ink.
pub const DEFAULT_SPEC: OpSpecId = .JOVIAN;
/// Target block time of both networks in milliseconds.
pub const BLOCK_TIME_MS: u64 = hardforks.BLOCK_TIME_SECONDS * 1_000;

/// Comptime-friendly Ink configuration: network + OP Stack spec.
pub const InkConfig = struct {
    chain: InkChain = .mainnet,
    spec: OpSpecId = DEFAULT_SPEC,

    pub const MAINNET = InkConfig{ .chain = .mainnet, .spec = DEFAULT_SPEC };
    pub const SEPOLIA = InkConfig{ .chain = .sepolia, .spec = DEFAULT_SPEC };
    pub const DEFAULT = MAINNET;

    /// Configuration of the block produced at `timestamp`.
    pub fn atTimestamp(chain: InkChain, timestamp: u64) hardforks.ScheduleError!InkConfig {
        return .{ .chain = chain, .spec = try chain.schedule().specAt(timestamp) };
    }

    pub fn chainId(self: InkConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the canonical, comptime-validated `ChainSpec` for Ink `chain` at `spec`.
pub fn chainSpec(comptime chain: InkChain, comptime spec: OpSpecId) ChainSpec {
    if (!hardforks.isSupported(spec)) @compileError("Ink runs Granite through Jovian only");
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "ETH",
        .family = .op_stack,
        .hardfork = spec.toEthHardfork(),
        .max_bytecode_size = 24_576,
        .max_initcode_size = 49_152,
        .block_gas_limit = ink_eip1559.GENESIS_GAS_LIMIT,
        .tx_gas_limit_cap = null,
        .block_time_ms = BLOCK_TIME_MS,
        .base_fee_sink = .{ .collector = system_contracts.BASE_FEE_VAULT },
        .priority_fee_collector = system_contracts.SEQUENCER_FEE_VAULT,
        .gas_accounting = .op_stack_l1_da,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = ink_precompiles.disabledPrecompiles(spec),
        .precompile_entries = ink_precompiles.entries(spec),
        // Ink carries DEX, lending and perps traffic at one-second blocks: size the
        // dispatch and JIT caches for a broad set of hot contracts.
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

test "Ink chainSpec validates for every supported spec on Mainnet and Sepolia" {
    @setEvalBranchQuota(20_000);
    inline for (hardforks.SUPPORTED_SPECS) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 57_073), m.chain_id);
        try testing.expectEqualStrings("ink", m.name);
        try testing.expectEqualStrings("ETH", m.native_symbol);
        try testing.expectEqual(chain_spec.ChainFamily.op_stack, m.family);
        try testing.expectEqual(spec.toEthHardfork(), m.hardfork);
        try testing.expectEqual(@as(u64, 30_000_000), m.block_gas_limit);
        try testing.expectEqual(@as(u64, 1_000), m.block_time_ms);
        try testing.expectEqual(chain_spec.GasAccountingModel.op_stack_l1_da, m.gas_accounting);
        try testing.expect(m.base_fee_sink.collector.equals(system_contracts.BASE_FEE_VAULT));
        try testing.expect(m.priority_fee_collector.?.equals(system_contracts.SEQUENCER_FEE_VAULT));
        try testing.expect(m.tx_gas_limit_cap == null);
        try testing.expect(!m.enable_beacon_roots);
        try testing.expectEqual(@as(usize, if (spec.isAtLeast(.ISTHMUS)) 5 else 2), m.precompile_entries.len);

        const s = comptime chainSpec(.sepolia, spec);
        try testing.expectEqual(@as(u64, 763_373), s.chain_id);
        try testing.expectEqualStrings("ink-sepolia", s.name);
    }
    try testing.expectEqual(chain_spec.Hardfork.CANCUN, (comptime chainSpec(.mainnet, .GRANITE)).hardfork);
    try testing.expectEqual(chain_spec.Hardfork.PRAGUE, MAINNET_SPEC.hardfork);
}

test "InkConfig resolves the spec from a block timestamp" {
    const holocene = try InkConfig.atTimestamp(.mainnet, hardforks.MAINNET.holocene);
    try testing.expectEqual(OpSpecId.HOLOCENE, holocene.spec);
    try testing.expectEqual(@as(u64, 57_073), holocene.chainId());
    const sepolia = try InkConfig.atTimestamp(.sepolia, hardforks.SEPOLIA.jovian);
    try testing.expectEqual(OpSpecId.JOVIAN, sepolia.spec);
    try testing.expectEqual(@as(u64, 763_373), sepolia.chainId());
    try testing.expectError(error.UnmodeledInkUpgrade, InkConfig.atTimestamp(.mainnet, hardforks.MAINNET.karst));
    try testing.expectError(error.BeforeGenesis, InkConfig.atTimestamp(.sepolia, 0));
    try testing.expectEqual(OpSpecId.JOVIAN, InkConfig.DEFAULT.spec);
    try testing.expectEqual(InkChain.sepolia, InkConfig.SEPOLIA.chain);
}
