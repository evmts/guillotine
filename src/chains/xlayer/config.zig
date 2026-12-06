//! X Layer `ChainSpec` builder and configuration presets.
//!
//! Combines the OP Stack spec's Ethereum fork (Prague on both Isthmus and Jovian),
//! one-second blocks, the 210M block gas limit both networks ran when sampled, the
//! `BaseFeeVault` base-fee sink, the `SequencerFeeVault` priority-fee recipient, OKB
//! as the native symbol, the OP Stack precompile set, and dispatch/JIT cache budgets.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const xlayer_precompiles = @import("precompiles.zig");
const system_contracts = @import("system_contracts.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const XLayerChain = hardforks.XLayerChain;
pub const OpSpecId = hardforks.OpSpecId;

/// Latest OP Stack spec X Layer runs.
pub const DEFAULT_SPEC: OpSpecId = hardforks.DEFAULT_SPEC;
/// Target block time of both networks in milliseconds.
pub const BLOCK_TIME_MS: u64 = hardforks.BLOCK_TIME_SECONDS * 1_000;
/// Block gas limit of Mainnet block `77_787_731` and Testnet block `48_098_126`.
/// `SystemConfig` raised it from the genesis values (50M Mainnet, 30M Testnet).
pub const OBSERVED_BLOCK_GAS_LIMIT: u64 = 210_000_000;

/// Comptime-friendly X Layer configuration: network + OP Stack spec.
pub const XLayerConfig = struct {
    chain: XLayerChain = .mainnet,
    spec: OpSpecId = DEFAULT_SPEC,

    pub const MAINNET = XLayerConfig{ .chain = .mainnet, .spec = DEFAULT_SPEC };
    pub const TESTNET = XLayerConfig{ .chain = .testnet, .spec = DEFAULT_SPEC };
    pub const DEFAULT = MAINNET;

    /// Configuration of the block produced at `timestamp`.
    pub fn atTimestamp(chain: XLayerChain, timestamp: u64) hardforks.ScheduleError!XLayerConfig {
        return .{ .chain = chain, .spec = try chain.schedule().specAt(timestamp) };
    }

    pub fn chainId(self: XLayerConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the canonical, comptime-validated `ChainSpec` for X Layer `chain` at `spec`.
pub fn chainSpec(comptime chain: XLayerChain, comptime spec: OpSpecId) ChainSpec {
    if (comptime !hardforks.isSupported(spec)) @compileError("X Layer runs Isthmus and Jovian only");
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = system_contracts.NATIVE_SYMBOL,
        .family = .op_stack,
        .hardfork = spec.toEthHardfork(),
        .max_bytecode_size = 24_576,
        .max_initcode_size = 49_152,
        .block_gas_limit = OBSERVED_BLOCK_GAS_LIMIT,
        // Jovian executes Prague: there is no EIP-7825 transaction gas cap.
        .tx_gas_limit_cap = null,
        .block_time_ms = BLOCK_TIME_MS,
        .base_fee_sink = .{ .collector = system_contracts.BASE_FEE_VAULT },
        .priority_fee_collector = system_contracts.SEQUENCER_FEE_VAULT,
        .gas_accounting = .op_stack_l1_da,
        // EIP-4788 and EIP-2935 run as block-level system calls, outside transaction
        // execution; L1 deposits and withdrawals are not OP Stack execution-layer requests.
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = xlayer_precompiles.disabledPrecompiles(spec),
        .precompile_entries = xlayer_precompiles.entries(spec),
        // One-second blocks at 210M gas carry DEX, payments and exchange-wallet flows:
        // size the dispatch and JIT caches for a broad set of hot contracts.
        .recommended_dispatch_entries = 16_384,
        .recommended_dispatch_bytes = 512 * 1024 * 1024,
        .recommended_jit_capacity = 8_192,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (Jovian).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, DEFAULT_SPEC);
/// Default Testnet `ChainSpec` (Jovian).
pub const TESTNET_SPEC: ChainSpec = chainSpec(.testnet, DEFAULT_SPEC);

const testing = std.testing;

test "X Layer chainSpec validates for every supported spec on Mainnet and Testnet" {
    inline for (hardforks.SUPPORTED) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 196), m.chain_id);
        try testing.expectEqualStrings("xlayer", m.name);
        try testing.expectEqualStrings("OKB", m.native_symbol);
        try testing.expectEqual(chain_spec.ChainFamily.op_stack, m.family);
        try testing.expectEqual(chain_spec.GasAccountingModel.op_stack_l1_da, m.gas_accounting);
        try testing.expectEqual(@as(u64, 210_000_000), m.block_gas_limit);
        try testing.expectEqual(@as(u64, 1_000), m.block_time_ms);
        try testing.expectEqual(@as(?u64, null), m.tx_gas_limit_cap);
        try testing.expectEqual(@as(usize, 5), m.precompile_entries.len);
        try testing.expect(m.base_fee_sink.collector.equals(system_contracts.BASE_FEE_VAULT));
        try testing.expect(m.priority_fee_collector.?.equals(system_contracts.SEQUENCER_FEE_VAULT));
        try testing.expect(m.hardfork == .PRAGUE);

        const t = comptime chainSpec(.testnet, spec);
        try testing.expectEqual(@as(u64, 1_952), t.chain_id);
        try testing.expectEqualStrings("xlayer-testnet", t.name);
    }
}

test "XLayerConfig resolves the spec from a block timestamp" {
    const isthmus = try XLayerConfig.atTimestamp(.mainnet, hardforks.MAINNET.genesis_timestamp);
    try testing.expectEqual(OpSpecId.ISTHMUS, isthmus.spec);
    const jovian = try XLayerConfig.atTimestamp(.mainnet, hardforks.MAINNET.jovian_time);
    try testing.expectEqual(OpSpecId.JOVIAN, jovian.spec);
    try testing.expectEqual(@as(u64, 196), jovian.chainId());
    try testing.expectEqual(@as(u64, 1_952), XLayerConfig.TESTNET.chainId());
    try testing.expectEqual(XLayerConfig.MAINNET, XLayerConfig.DEFAULT);
    try testing.expectError(error.PreOpStackTimestamp, XLayerConfig.atTimestamp(.testnet, 1));
}
