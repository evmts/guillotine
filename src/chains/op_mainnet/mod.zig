//! OP Mainnet (`10`) and OP Sepolia (`11155420`) public exports for `evm.chains.op_mainnet`.
//!
//! These modules are pure data. Fee formulas, deposits, the L1Block model, and the
//! real-EVM host import `src/layer2/optimism/` and are reached through the `chains`
//! package as `chains.hosts.op_mainnet`.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const config = @import("config.zig");

pub const OpChain = hardforks.OpChain;
pub const OpFork = hardforks.OpFork;
pub const Schedule = hardforks.Schedule;
pub const OpMainnetConfig = config.OpMainnetConfig;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const SEPOLIA_SPEC = config.SEPOLIA_SPEC;

test "op_mainnet mod re-exports the schedules and the Jovian tip specs" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 10), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 11_155_420), SEPOLIA_SPEC.chain_id);
    try std.testing.expectEqual(OpFork.JOVIAN, try OpChain.mainnet.schedule().specAt(hardforks.MAINNET.jovian));
    try std.testing.expect(system_contracts.isPredeploy(system_contracts.L1_BLOCK));
}
