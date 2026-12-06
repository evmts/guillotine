//! OP Mainnet `ChainSpec` builder, chain EIP-1559 constants, and configuration presets.
//!
//! Sources: superchain-registry @ 864c1508 `[optimism]` tables (EIP-1559 constants);
//! OP Mainnet headers 147,200,612 and 160,478,296 (`gasLimit = 0x2625a00`).
//!
//! `ChainSpec.precompile_entries` is empty here: the OP precompile set (P256VERIFY
//! from Fjord, BN254 and BLS12-381 input limits) lives in `src/layer2/optimism/`,
//! which this file cannot import. `host.zig` installs it. Build an OP Mainnet EVM
//! through `OpMainnetHost` or `precompiles.evmConfig`, never from this spec alone.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const system_contracts = @import("system_contracts.zig");

pub const ChainSpec = chain_spec.ChainSpec;
pub const OpChain = hardforks.OpChain;
pub const OpFork = hardforks.OpFork;

/// Block gas limit set by `SystemConfig` on both chains at the Jovian tip.
/// The registry genesis value is 30,000,000; governance has raised it since.
pub const BLOCK_GAS_LIMIT: u64 = 40_000_000;
/// L2 block time in milliseconds.
pub const BLOCK_TIME_MS: u64 = hardforks.BLOCK_TIME_SECONDS * 1_000;

/// Chain EIP-1559 constants used before Holocene. From Holocene on the parent
/// header's `extraData` carries the parameters.
pub const Eip1559Constants = struct {
    elasticity: u64,
    denominator: u64,
    denominator_canyon: u64,
};

/// `eip1559_elasticity = 6`, `eip1559_denominator = 50`, `eip1559_denominator_canyon = 250`
/// on OP Mainnet and OP Sepolia alike.
pub const EIP1559_CONSTANTS = Eip1559Constants{
    .elasticity = 6,
    .denominator = 50,
    .denominator_canyon = 250,
};

pub fn eip1559Constants(chain: OpChain) Eip1559Constants {
    return switch (chain) {
        .mainnet, .sepolia => EIP1559_CONSTANTS,
    };
}

/// Comptime-friendly configuration: network and spec.
pub const OpMainnetConfig = struct {
    chain: OpChain = .mainnet,
    fork: OpFork = OpFork.LATEST,

    pub const MAINNET = OpMainnetConfig{ .chain = .mainnet };
    pub const SEPOLIA = OpMainnetConfig{ .chain = .sepolia };
    pub const DEFAULT = MAINNET;

    /// Configuration of the block with `timestamp`.
    pub fn atTimestamp(chain: OpChain, timestamp: u64) hardforks.ScheduleError!OpMainnetConfig {
        return .{ .chain = chain, .fork = try chain.schedule().specAt(timestamp) };
    }

    pub fn chainId(self: OpMainnetConfig) u64 {
        return self.chain.chainId();
    }
};

/// Build the comptime-validated `ChainSpec` of `chain` at `fork`.
pub fn chainSpec(comptime chain: OpChain, comptime fork: OpFork) ChainSpec {
    const built = ChainSpec{
        .name = chain.name(),
        .chain_id = chain.chainId(),
        .native_symbol = "ETH",
        .family = .op_stack,
        .hardfork = fork.ethHardfork(),
        .max_bytecode_size = 24_576,
        .max_initcode_size = 49_152,
        .block_gas_limit = BLOCK_GAS_LIMIT,
        .block_time_ms = BLOCK_TIME_MS,
        .base_fee_sink = .{ .collector = system_contracts.BASE_FEE_VAULT },
        .priority_fee_collector = system_contracts.SEQUENCER_FEE_VAULT,
        .gas_accounting = .op_stack_l1_da,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .recommended_dispatch_entries = 16_384,
        .recommended_dispatch_bytes = 512 * 1024 * 1024,
        .recommended_jit_capacity = 8_192,
    };
    comptime built.validate();
    return built;
}

/// OP Mainnet at the Jovian tip.
pub const MAINNET_SPEC: ChainSpec = chainSpec(.mainnet, OpFork.LATEST);
/// OP Sepolia at the Jovian tip.
pub const SEPOLIA_SPEC: ChainSpec = chainSpec(.sepolia, OpFork.LATEST);

const testing = std.testing;

test "OP Mainnet chainSpec validates for every fork on both networks" {
    inline for (OpFork.ALL) |fork| {
        const mainnet = comptime chainSpec(.mainnet, fork);
        try testing.expectEqual(@as(u64, 10), mainnet.chain_id);
        try testing.expectEqual(fork.ethHardfork(), mainnet.hardfork);
        try testing.expectEqual(chain_spec.ChainFamily.op_stack, mainnet.family);
        try testing.expectEqual(chain_spec.GasAccountingModel.op_stack_l1_da, mainnet.gas_accounting);
        try testing.expect(!mainnet.enable_beacon_roots);
        const sepolia = comptime chainSpec(.sepolia, fork);
        try testing.expectEqual(@as(u64, 11_155_420), sepolia.chain_id);
    }
    try testing.expectEqualStrings("op-mainnet", MAINNET_SPEC.name);
    try testing.expectEqualStrings("op-sepolia", SEPOLIA_SPEC.name);
    try testing.expectEqual(@as(u64, 40_000_000), MAINNET_SPEC.block_gas_limit);
    try testing.expectEqual(@as(u64, 2_000), MAINNET_SPEC.block_time_ms);
    try testing.expect(MAINNET_SPEC.base_fee_sink.collector.equals(system_contracts.BASE_FEE_VAULT));
    try testing.expect(MAINNET_SPEC.priority_fee_collector.?.equals(system_contracts.SEQUENCER_FEE_VAULT));
}

test "OpMainnetConfig resolves the fork from a timestamp and fails closed at Karst" {
    const jovian = try OpMainnetConfig.atTimestamp(.mainnet, 1_770_000_001);
    try testing.expectEqual(OpFork.JOVIAN, jovian.fork);
    try testing.expectEqual(@as(u64, 10), jovian.chainId());
    const fjord = try OpMainnetConfig.atTimestamp(.sepolia, hardforks.SEPOLIA.fjord);
    try testing.expectEqual(OpFork.FJORD, fjord.fork);
    try testing.expectEqual(@as(u64, 11_155_420), fjord.chainId());
    try testing.expectError(
        error.UnmodeledOpUpgrade,
        OpMainnetConfig.atTimestamp(.mainnet, hardforks.MAINNET.karst.?),
    );
    try testing.expectEqual(OpFork.JOVIAN, OpMainnetConfig.DEFAULT.fork);
}

test "EIP-1559 constants match the superchain registry" {
    for (OpChain.ALL) |chain| {
        const constants = eip1559Constants(chain);
        try testing.expectEqual(@as(u64, 6), constants.elasticity);
        try testing.expectEqual(@as(u64, 50), constants.denominator);
        try testing.expectEqual(@as(u64, 250), constants.denominator_canyon);
    }
}
