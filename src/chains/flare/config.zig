//! Flare network execution configuration (`FlareConfig`) resolved by block timestamp.
const std = @import("std");
const spec = @import("../chain_spec.zig");
const forks = @import("hardforks.zig");
const system = @import("system_contracts.zig");
const pre = @import("precompiles.zig");

pub const FlareConfig = struct {
    fork: forks.Fork = .Helicon,
    pub fn atTimestamp(time: u64) FlareConfig {
        return .{ .fork = forks.Network.mainnet.forkAt(time) };
    }
};

pub fn chainSpec(comptime fork: forks.Fork) spec.ChainSpec {
    return .{
        .name = "flare",
        .chain_id = 14,
        .native_symbol = "FLR",
        .family = .custom_l1,
        .hardfork = if (fork.active(.Etna)) .CANCUN else if (fork.active(.Durango)) .SHANGHAI else .LONDON,
        .base_fee_sink = .{ .collector = system.BURN },
        .priority_fee_collector = system.BURN,
        .disable_refunds = true,
        // Coreth `OverrideNewEVMArgs` sets Random to the header difficulty from Shanghai.
        .prevrandao_is_difficulty = true,
        .block_time_ms = 1800,
        .block_gas_limit = if (fork.active(.Cortina)) 15_000_000 else 8_000_000,
        .precompile_entries = pre.entries(fork),
        .warm_addresses = &.{ pre.GENESIS, pre.BALANCE, pre.CALL },
    };
}
pub const MAINNET_SPEC = chainSpec(.Helicon);

test "Flare mainnet retains Cancun through Helicon" {
    inline for (std.enums.values(forks.Fork)) |fork| comptime chainSpec(fork).validate();
    try std.testing.expectEqual(spec.Hardfork.CANCUN, MAINNET_SPEC.hardfork);
    try std.testing.expectEqual(spec.Hardfork.SHANGHAI, chainSpec(.Durango).hardfork);
}
