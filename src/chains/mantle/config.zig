//! Mantle V2 profile configuration. The block header supplies the actual gas limit.
const std = @import("std");
const ChainSpec = @import("../chain_spec.zig").ChainSpec;
const forks = @import("hardforks.zig");
const contracts = @import("system_contracts.zig");
const precompiles = @import("precompiles.zig");

pub fn chainSpec(comptime network: forks.Network, comptime fork: forks.Fork) ChainSpec {
    const spec = ChainSpec{
        .name = if (network == .mainnet) "mantle" else "mantle-sepolia",
        .chain_id = network.id(),
        .family = .op_stack,
        .native_symbol = "MNT",
        .hardfork = fork.ethereum(),
        .base_fee_sink = .{ .collector = contracts.BASE },
        .gas_accounting = .op_stack_l1_da,
        .block_time_ms = 2000,
        .block_gas_limit = if (network == .mainnet) 200_000_000_000 else 1 << 50,
        .enable_beacon_roots = fork.ethereum().isAtLeast(.CANCUN),
        .enable_historical_block_hashes = fork.ethereum().isAtLeast(.PRAGUE),
        .precompile_entries = precompiles.entries(fork),
    };
    comptime spec.validate();
    return spec;
}

test "Mantle and Sepolia use MNT and the same Arsia execution rules" {
    const main = comptime chainSpec(.mainnet, .arsia);
    const testnet = comptime chainSpec(.sepolia, .arsia);
    try std.testing.expectEqualStrings("MNT", main.native_symbol);
    try std.testing.expectEqual(main.hardfork, testnet.hardfork);
}
