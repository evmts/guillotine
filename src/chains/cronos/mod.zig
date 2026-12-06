//! Cronos EVM specifications and Cosmos fee market rules through v1.5.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");

pub const hardforks = @import("hardforks.zig");
pub const fee_market = @import("fee_market.zig");
pub const Network = hardforks.Network;
pub const Hardfork = chain_spec.Hardfork;
pub const native_decimals = 18;
pub const block_gas_limit = 60_000_000;

/// Build an EVM spec for the fork returned by the network's schedule.
pub fn chainSpec(comptime network: Network, comptime fork: Hardfork) chain_spec.ChainSpec {
    return .{
        .name = if (network == .mainnet) "cronos" else "cronos-testnet",
        .chain_id = network.chainId(),
        .native_symbol = if (network == .mainnet) "CRO" else "tCRO",
        .family = .custom_l1,
        .hardfork = fork,
        .block_gas_limit = block_gas_limit,
        .block_time_ms = 1_000,
        .base_fee_sink = .{ .collector = fee_market.collector },
        .priority_fee_collector = fee_market.collector,
        .gas_accounting = .cosmos_ethermint,
    };
}

pub const MAINNET_SPEC = chainSpec(.mainnet, .PRAGUE);
pub const TESTNET_SPEC = chainSpec(.testnet, .PRAGUE);

test "Cronos registers CRO and Cosmos fee accounting" {
    comptime MAINNET_SPEC.validate();
    comptime TESTNET_SPEC.validate();
    try std.testing.expectEqual(@as(u64, 25), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 338), TESTNET_SPEC.chain_id);
    try std.testing.expectEqualStrings("basecro", Network.mainnet.denom());
    try std.testing.expectEqualStrings("basetcro", Network.testnet.denom());
    try std.testing.expectEqualStrings("tCRO", TESTNET_SPEC.native_symbol);
}
