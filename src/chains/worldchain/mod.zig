//! World Chain (`480` Mainnet, `4801` Sepolia) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");
pub const semaphore = @import("semaphore.zig");
pub const pbh_nullifier = @import("pbh_nullifier.zig");
pub const pbh_abi = @import("pbh_abi.zig");
pub const pbh_encode = @import("pbh_encode.zig");
pub const pbh = @import("pbh.zig");
pub const pbh_builder = @import("pbh_builder.zig");

pub const WorldChain = hardforks.WorldChain;
pub const OpSpecId = hardforks.OpSpecId;
pub const L1Attributes = fees.L1Attributes;
pub const WorldChainConfig = config.WorldChainConfig;
pub const chainSpec = config.chainSpec;
pub const DEFAULT_SPEC = config.DEFAULT_SPEC;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const SEPOLIA_SPEC = config.SEPOLIA_SPEC;

test "worldchain mod re-exports the canonical networks and specs" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 480), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 4_801), SEPOLIA_SPEC.chain_id);
    try std.testing.expectEqual(OpSpecId.JOVIAN, DEFAULT_SPEC);
    try std.testing.expectEqual(@as(u64, 2_000), MAINNET_SPEC.block_time_ms);
    try std.testing.expectEqual(@as(u64, 15_000_000), pbh.Limits.MAINNET.gas_limit);
}
