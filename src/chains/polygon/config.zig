//! Polygon PoS `ChainSpec` builder and configuration presets.
//!
//! Combines Bor hardfork rules, `BurntContract` fee routing, Ahmedabad 32 KiB
//! bytecode limits, non-blob EIP overrides, and tuned dispatch/JIT cache budgets.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const poly_precompiles = @import("precompiles.zig");
const system_contracts = @import("system_contracts.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const EipOverrideSpec = chain_spec.EipOverrideSpec;
pub const PolygonChain = hardforks.PolygonChain;
pub const BorSpecId = hardforks.BorSpecId;

/// Comptime-friendly Polygon PoS configuration: network + Bor spec.
pub const PolygonConfig = struct {
    chain: PolygonChain = .mainnet,
    spec: BorSpecId = BorSpecId.DEFAULT,

    pub const MAINNET = PolygonConfig{ .chain = .mainnet, .spec = BorSpecId.DEFAULT };
    pub const AMOY = PolygonConfig{ .chain = .amoy, .spec = BorSpecId.DEFAULT };
    pub const DEFAULT = MAINNET;

    pub fn atBlock(chain: PolygonChain, block_number: u64) error{PreLondonBlock}!PolygonConfig {
        return .{ .chain = chain, .spec = try chain.schedule().specAt(block_number) };
    }

    pub fn chainId(self: PolygonConfig) u64 {
        return self.chain.chainId();
    }
};

fn eipOverrides(comptime spec: BorSpecId) []const EipOverrideSpec {
    // Polygon PoS has no EIP-4844 blobs on Bor. On Madhugiri/Dandeli (pre-Lisovo),
    // CLZ (EIP-7939) is not yet enabled even though underlying fork is Osaka for
    // EIP-7825 / EIP-7883.
    if (spec.isAtLeast(.MADHUGIRI) and spec.isBefore(.LISOVO)) {
        return &.{
            .{ .eip = 4844, .enabled = false },
            .{ .eip = 7939, .enabled = false },
        };
    }
    if (spec.isAtLeast(.NAPOLI)) {
        return &.{
            .{ .eip = 4844, .enabled = false },
        };
    }
    return &.{};
}

/// Build the canonical, comptime-validated `ChainSpec` for Polygon PoS `chain` at `spec`.
pub fn chainSpec(comptime chain: PolygonChain, comptime spec: BorSpecId) ChainSpec {
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "POL",
        .family = .custom_l1,
        .hardfork = spec.toEthHardfork(),
        .eip_overrides = eipOverrides(spec),
        .max_bytecode_size = spec.maxCodeSize(),
        .max_initcode_size = spec.maxInitCodeSize(),
        .block_gas_limit = spec.blockGasLimit(),
        .tx_gas_limit_cap = spec.txGasLimitCap(),
        .block_time_ms = spec.blockTimeMs(),
        .base_fee_sink = .{ .collector = system_contracts.burntContractForSpec(chain, spec) },
        .gas_accounting = .gas_used,
        // 0xPolygon/bor `newMergeInstructionSet` leaves 0x44 as DIFFICULTY.
        .prevrandao_is_difficulty = true,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .disabled_precompiles = poly_precompiles.disabledPrecompiles(spec),
        .precompile_entries = poly_precompiles.entries(spec),
        // Polygon PoS runs high-frequency retail/gaming/stablecoin contracts at 1s-2s
        // blocks and 45M-60M gas: size dispatch + JIT caches for broad active contract sets.
        .recommended_dispatch_entries = 16_384,
        .recommended_dispatch_bytes = 512 * 1024 * 1024,
        .recommended_jit_capacity = 8_192,
    };
    comptime built.validate();
    return built;
}

/// Default Mainnet `ChainSpec` (LisovoPro+ tip).
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, BorSpecId.DEFAULT);
/// Default Amoy Testnet `ChainSpec` (LisovoPro+ tip).
pub const AMOY_SPEC: ChainSpec = chainSpec(.amoy, BorSpecId.DEFAULT);

const testing = std.testing;

test "Polygon chainSpec validates for every BorSpecId on Mainnet and Amoy" {
    @setEvalBranchQuota(20_000);
    inline for (BorSpecId.ALL) |spec| {
        const m = comptime chainSpec(.mainnet, spec);
        try testing.expectEqual(@as(u64, 137), m.chain_id);
        try testing.expectEqual(spec.maxCodeSize(), m.max_bytecode_size);
        try testing.expectEqual(spec.blockGasLimit(), m.block_gas_limit);
        try testing.expect(!m.enable_beacon_roots);

        const a = comptime chainSpec(.amoy, spec);
        try testing.expectEqual(@as(u64, 80_002), a.chain_id);
    }
    const cfg = try PolygonConfig.atBlock(.mainnet, hardforks.MAINNET.bhilai);
    try testing.expectEqual(BorSpecId.BHILAI, cfg.spec);
    try testing.expectEqual(@as(u64, 137), cfg.chainId());
}
