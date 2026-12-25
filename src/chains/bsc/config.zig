//! BSC `ChainSpec` builder and configuration presets.
//!
//! Combines the BSC fork schedule, BEP-226 zero base fee, the BSC precompile set,
//! EIP-2935 history storage (run by BSC from Prague), and dispatch/JIT cache budgets.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const bsc_precompiles = @import("precompiles.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const EipOverrideSpec = chain_spec.EipOverrideSpec;
pub const BscChain = hardforks.BscChain;
pub const BscSpecId = hardforks.BscSpecId;

/// Comptime-friendly BSC configuration: network + spec.
pub const BscConfig = struct {
    chain: BscChain = .mainnet,
    spec: BscSpecId = BscSpecId.DEFAULT,

    pub const MAINNET = BscConfig{ .chain = .mainnet, .spec = BscSpecId.DEFAULT };
    pub const CHAPEL = BscConfig{ .chain = .chapel, .spec = BscSpecId.DEFAULT };
    pub const DEFAULT = MAINNET;

    pub fn atTimestamp(chain: BscChain, timestamp: u64) hardforks.SpecError!BscConfig {
        return .{ .chain = chain, .spec = try chain.schedule().specAt(timestamp) };
    }

    pub fn chainId(self: BscConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the canonical, comptime-validated `ChainSpec` for BSC `chain` at `spec`.
///
/// System-contract flags follow `core/state_processor.go`: BSC runs the EIP-2935
/// parent-hash call from Prague, skips EIP-4788 (the beacon root is always zero under
/// Parlia), and never processes EIP-6110/7002/7251 requests (`IsNotInBSC`).
pub fn chainSpec(comptime chain: BscChain, comptime spec: BscSpecId) ChainSpec {
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "BNB",
        .family = .custom_l1,
        .hardfork = spec.toEthHardfork(),
        .eip_overrides = &.{},
        .max_bytecode_size = spec.maxCodeSize(),
        .max_initcode_size = spec.maxInitCodeSize(),
        .block_gas_limit = spec.blockGasLimit(),
        .tx_gas_limit_cap = spec.txGasLimitCap(),
        .block_time_ms = spec.blockIntervalMs(),
        // BEP-226: the base fee is always zero, so nothing burns here. Both execution
        // priority fees and Cancun+ blob fees route to `SystemAddress` via `fee_recipient_override`.
        .base_fee_sink = .burn,
        .collect_blob_fee = true,
        .gas_accounting = .gas_used,
        // bnb-chain/bsc `opDifficulty`: Parlia headers carry a nonzero difficulty (2 in turn,
        // 1 out of turn) and no randomness, so 0x44 stays DIFFICULTY.
        .prevrandao_is_difficulty = true,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = true,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = bsc_precompiles.disabledPrecompiles(spec),
        .precompile_entries = bsc_precompiles.entries(spec),
        // BSC runs sub-second blocks over a very wide DeFi contract set: size the
        // dispatch and JIT caches for broad active-contract diversity.
        .recommended_dispatch_entries = 24_576,
        .recommended_dispatch_bytes = 1024 * 1024 * 1024,
        .recommended_jit_capacity = 16_384,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (Pasteur tip).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, BscSpecId.DEFAULT);
/// Default Chapel Testnet `ChainSpec` (Pasteur tip).
pub const CHAPEL_SPEC: ChainSpec = chainSpec(.chapel, BscSpecId.DEFAULT);

const testing = std.testing;

test "BSC chainSpec validates for every BscSpecId on Mainnet and Chapel" {
    @setEvalBranchQuota(20_000);
    inline for (BscSpecId.ALL) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 56), m.chain_id);
        try testing.expectEqualStrings("BNB", m.native_symbol);
        try testing.expectEqual(@as(u64, 140_000_000), m.block_gas_limit);
        try testing.expectEqual(@as(u32, 24_576), m.max_bytecode_size);
        try testing.expectEqual(spec.toEthHardfork(), m.hardfork);
        try testing.expectEqual(spec.txGasLimitCap(), m.tx_gas_limit_cap);
        try testing.expect(!m.enable_beacon_roots);
        try testing.expect(m.enable_historical_block_hashes);
        try testing.expectEqual(@as(usize, 0), m.disabled_precompiles.len);

        const c = comptime chainSpec(.chapel, spec);
        try testing.expectEqual(@as(u64, 97), c.chain_id);
        try testing.expectEqualStrings("bsc-chapel", c.name);
    }
    const cfg = try BscConfig.atTimestamp(.mainnet, hardforks.MAINNET.fermi_time);
    try testing.expectEqual(BscSpecId.FERMI, cfg.spec);
    try testing.expectEqual(@as(u64, 56), cfg.chainId());
    try testing.expectError(error.PrePascalTimestamp, BscConfig.atTimestamp(.chapel, 0));
    try testing.expectEqual(@as(u64, 97), BscConfig.CHAPEL.chainId());
}
