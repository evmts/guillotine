//! X Layer (`196` Mainnet, `1952` Testnet) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const XLayerChain = hardforks.XLayerChain;
pub const OpSpecId = hardforks.OpSpecId;
pub const L1FeeParams = fees.L1FeeParams;
pub const XLayerConfig = config.XLayerConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const TESTNET_SPEC = config.TESTNET_SPEC;

test "xlayer mod re-exports canonical XLayerChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 196), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 1_952), TESTNET_SPEC.chain_id);
    try std.testing.expectEqual(OpSpecId.JOVIAN, XLayerConfig.DEFAULT.spec);
    try std.testing.expectEqual(@as(u64, 196), XLayerChain.mainnet.chainId());
}
