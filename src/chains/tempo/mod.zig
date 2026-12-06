//! Tempo (`4217` Mainnet, `42431` Moderato) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const storage = @import("storage.zig");
pub const abi = @import("abi.zig");
pub const tip20 = @import("tip20.zig");
pub const fee_manager = @import("fee_manager.zig");
pub const fee_amm = @import("fee_amm.zig");
pub const nonce = @import("nonce.zig");
pub const signature = @import("signature.zig");
pub const tx = @import("tx.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const TempoChain = hardforks.TempoChain;
pub const TempoSpecId = hardforks.TempoSpecId;
pub const TempoConfig = config.TempoConfig;
pub const TempoTx = tx.TempoTx;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const MODERATO_SPEC = config.MODERATO_SPEC;

test "tempo mod re-exports canonical TempoChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 4_217), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 500_000_000), MAINNET_SPEC.block_gas_limit);
    try std.testing.expectEqual(TempoSpecId.T0, TempoSpecId.HOST);
}
