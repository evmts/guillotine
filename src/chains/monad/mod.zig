//! Monad (`143` Mainnet, `10143` Testnet) public exports.

pub const hardforks = @import("hardforks.zig");
pub const base_fee = @import("base_fee.zig");
pub const fees = @import("fees.zig");
pub const precompiles = @import("precompiles.zig");
pub const system = @import("system.zig");
pub const reserve = @import("reserve.zig");
pub const staking = @import("staking/mod.zig");
pub const config = @import("config.zig");

pub const MonadChain = hardforks.MonadChain;
pub const MonadRevision = hardforks.MonadRevision;
pub const MonadConfig = config.MonadConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const TESTNET_SPEC = config.TESTNET_SPEC;

test "Monad mod: re-exports canonical MonadChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 143), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u32, 131_072), MAINNET_SPEC.max_bytecode_size);
    try std.testing.expectEqual(@as(u64, 10_143), TESTNET_SPEC.chain_id);
}
