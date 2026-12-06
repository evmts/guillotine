//! Polygon PoS (`137` Mainnet, `80002` Amoy) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const PolygonChain = hardforks.PolygonChain;
pub const BorSpecId = hardforks.BorSpecId;
pub const PolygonConfig = config.PolygonConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const AMOY_SPEC = config.AMOY_SPEC;

test "polygon mod re-exports canonical PolygonChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 137), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u32, 32_768), MAINNET_SPEC.max_bytecode_size);
}
