//! Ink (`57073` Mainnet, `763373` Sepolia) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const InkChain = hardforks.InkChain;
pub const OpSpecId = hardforks.OpSpecId;
pub const InkConfig = config.InkConfig;
pub const L1Attributes = fees.L1Attributes;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const SEPOLIA_SPEC = config.SEPOLIA_SPEC;

test "ink mod re-exports canonical InkChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 57_073), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 763_373), SEPOLIA_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 1_000), MAINNET_SPEC.block_time_ms);
    try std.testing.expectEqual(InkChain.mainnet, InkChain.fromChainId(MAINNET_SPEC.chain_id).?);
}
