//! Arc (Circle) (`5042` Mainnet, `5042002` Testnet) public exports.

pub const hardforks = @import("hardforks.zig");
pub const system_contracts = @import("system_contracts.zig");
pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const usdc = @import("usdc.zig");
pub const abi = @import("abi.zig");
pub const genesis = @import("genesis.zig");
pub const precompile_state = @import("precompile_state.zig");
/// Allocation-free in-memory precompile state for unit and fuzz tests.
pub const precompile_mock = @import("precompile_mock.zig");
pub const native_coin_authority = @import("native_coin_authority.zig");
pub const native_coin_control = @import("native_coin_control.zig");
pub const system_accounting = @import("system_accounting.zig");
pub const precompiles = @import("precompiles.zig");
pub const config = @import("config.zig");

pub const ArcChain = hardforks.ArcChain;
pub const ArcSpecId = hardforks.ArcSpecId;
pub const ArcConfig = config.ArcConfig;
pub const FeeParams = eip1559.FeeParams;
pub const GasValues = eip1559.GasValues;
pub const chainSpec = config.chainSpec;
pub const MAINNET_SPEC = config.MAINNET_SPEC;
pub const TESTNET_SPEC = config.TESTNET_SPEC;

test "arc mod re-exports canonical ArcChain and MAINNET_SPEC" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 5_042), MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 5_042_002), TESTNET_SPEC.chain_id);
    try std.testing.expectEqual(ArcSpecId.ZERO8, ArcConfig.DEFAULT.spec);
}
