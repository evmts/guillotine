//! Arbitrum Nitro support: chain configs, ArbOS state, ArbOS precompiles, gas model, tx types.
pub const chain_config = @import("chain_config.zig");
pub const abi = @import("abi.zig");
pub const arbos_state = @import("arbos_state.zig");
pub const storage_layout = @import("storage_layout.zig");
pub const gas_model = @import("gas_model.zig");
pub const precompiles = @import("precompiles.zig");
pub const precompiles_sys = @import("precompiles_sys.zig");
pub const precompiles_ops = @import("precompiles_ops.zig");
pub const precompiles_table = @import("precompiles_table.zig");
pub const arbos_types = @import("arbos_types.zig");
pub const transactions = @import("transactions.zig");

pub const ArbitrumConfig = chain_config.ArbitrumConfig;
pub const ArbitrumChain = chain_config.ArbitrumChain;
pub const ArbOsVersion = chain_config.ArbOsVersion;
pub const ArbOsState = arbos_state.ArbOsState;
pub const ArbTxType = transactions.ArbTxType;
pub const PrecompileContext = precompiles.PrecompileContext;
pub const applyL1ToL2Alias = chain_config.applyL1ToL2Alias;
pub const undoL1ToL2Alias = chain_config.undoL1ToL2Alias;

test "arbitrum module exposes the three canonical chains and the alias helpers" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 42_161), ArbitrumConfig.ARBITRUM_ONE.chainId());
    try std.testing.expectEqual(@as(u64, 421_614), ArbitrumConfig.ARBITRUM_SEPOLIA.chainId());
    try std.testing.expectEqual(@as(u64, 42_170), ArbitrumConfig.ARBITRUM_NOVA.chainId());
    const l1 = @import("voltaire").Address.fromU256(0xC0FFEE);
    try std.testing.expect(undoL1ToL2Alias(applyL1ToL2Alias(l1)).equals(l1));
    try std.testing.expectEqual(ArbTxType.retry, try ArbTxType.decode(&.{0x68}));
}
