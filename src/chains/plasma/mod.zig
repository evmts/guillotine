//! Plasma (`9745` Mainnet, `9746` Testnet) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const paymaster = @import("paymaster.zig");
pub const gas_token = @import("gas_token.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const PlasmaChain = hardforks.PlasmaChain;
pub const PlasmaSpecId = hardforks.PlasmaSpecId;
pub const PlasmaConfig = config.PlasmaConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const TESTNET_SPEC = config.TESTNET_SPEC;

test "plasma mod re-exports canonical PlasmaChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 9_745), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 9_746), TESTNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 36_000_000), MAINNET_SPEC.block_gas_limit);
}
