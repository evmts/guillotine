//! Robinhood Orbit network parameters and historical fork lookup.
pub const hardforks = @import("hardforks.zig");
pub const config = @import("config.zig");
pub const fees = @import("fees.zig");
pub const Network = hardforks.Network;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const TESTNET_SPEC = config.TESTNET_SPEC;
pub const chainSpec = config.chainSpec;

test "Robinhood Chain L1 parents" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 1), Network.mainnet.parentChainId());
    try std.testing.expectEqual(@as(u64, 11_155_111), Network.testnet.parentChainId());
}
