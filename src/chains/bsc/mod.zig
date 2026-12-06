//! BNB Smart Chain (`56` Mainnet, `97` Chapel) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const blobs = @import("blobs.zig");
pub const fees = @import("fees.zig");
pub const outcome = @import("outcome.zig");
pub const rlp_view = @import("rlp_view.zig");
pub const secp256k1 = @import("secp256k1.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const BscChain = hardforks.BscChain;
pub const BscSpecId = hardforks.BscSpecId;
pub const BscConfig = config.BscConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const CHAPEL_SPEC = config.CHAPEL_SPEC;

test "bsc mod re-exports canonical BscChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 56), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 97), CHAPEL_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 140_000_000), MAINNET_SPEC.block_gas_limit);
}
