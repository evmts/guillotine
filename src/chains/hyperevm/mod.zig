//! HyperEVM / Hyperliquid (`999` Mainnet, `998` Testnet) public exports.

pub const hardforks = @import("hardforks.zig");
pub const dual_block = @import("dual_block.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const core_writer = @import("core_writer.zig");
pub const core_state = @import("core_state.zig");
pub const read_abi = @import("read_abi.zig");
pub const read_precompiles = @import("read_precompiles.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const HyperEvmChain = hardforks.HyperEvmChain;
pub const HlSpecId = hardforks.HlSpecId;
pub const DualBlockKind = dual_block.DualBlockKind;
pub const CoreState = core_state.CoreState;
pub const HyperEvmConfig = config.HyperEvmConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const TESTNET_SPEC = config.TESTNET_SPEC;

test "HyperEvm mod re-exports canonical HyperEvmChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 999), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 998), TESTNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 3_000_000), DualBlockKind.small.tipGasLimit());
}
