//! Mantle V2 pure consensus rules.
pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const fees = @import("fees.zig");
pub const eip1559 = @import("eip1559.zig");
pub const precompiles = @import("precompiles.zig");
pub const rollup = @import("rollup.zig");
pub const meta = @import("meta.zig");
pub const config = @import("config.zig");
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = chainSpec(.mainnet, .arsia);
pub const SEPOLIA_SPEC = chainSpec(.sepolia, .arsia);

test "Mantle chain IDs" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 5000), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 5003), SEPOLIA_SPEC.chain_id);
}
