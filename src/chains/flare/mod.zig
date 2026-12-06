//! Flare chain module exports (hardforks, EIP-1559, fees, precompiles, system contracts).
pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const Fork = hardforks.Fork;
pub const Network = hardforks.Network;
pub const FlareConfig = config.FlareConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const DECIMALS = 18;
test "Flare chain ID and native asset" {
    const std = @import("std");
    try std.testing.expectEqual(14, MAINNET_SPEC.chain_id);
    try std.testing.expectEqualStrings("FLR", MAINNET_SPEC.native_symbol);
}
