//! Multi-chain EVM support module re-exported by `src/root.zig` as `evm.chains`.

pub const chain_spec = @import("chain_spec.zig");
pub const registry = @import("registry.zig");
pub const gnosis = @import("gnosis/mod.zig");
pub const cronos = @import("cronos/mod.zig");
pub const mantle = @import("mantle/mod.zig");
pub const polygon = @import("polygon/mod.zig");
pub const robinhood = @import("robinhood/mod.zig");
pub const hyperevm = @import("hyperevm/mod.zig");
pub const avalanche = @import("avalanche/mod.zig");
pub const flare = @import("flare/mod.zig");
pub const bsc = @import("bsc/mod.zig");
pub const monad = @import("monad/mod.zig");
pub const plasma = @import("plasma/mod.zig");
pub const arc = @import("arc/mod.zig");
pub const tempo = @import("tempo/mod.zig");
pub const ink = @import("ink/mod.zig");
pub const op_mainnet = @import("op_mainnet/mod.zig");
pub const worldchain = @import("worldchain/mod.zig");
pub const xlayer = @import("xlayer/mod.zig");

pub const ChainId = registry.ChainId;
pub const ChainSpec = chain_spec.ChainSpec;
pub const ChainFamily = chain_spec.ChainFamily;
pub const BaseFeeSink = chain_spec.BaseFeeSink;
pub const GasAccountingModel = chain_spec.GasAccountingModel;
pub const EvmProfile = chain_spec.EvmProfile;

test "chains mod exports registry and bsc" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 56), bsc.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.bsc, ChainId.fromNumericId(56).?);
    try std.testing.expectEqual(ChainId.bsc_chapel, ChainId.fromNumericId(97).?);
}

test "chains mod exports registry and polygon" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 137), polygon.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.polygon, ChainId.fromNumericId(137).?);
}

test "chains mod exports HyperEvm" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 999), hyperevm.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.hyperevm, ChainId.fromNumericId(999).?);
}
test "chains mod exports Plasma" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 9745), plasma.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.plasma, ChainId.fromNumericId(9745).?);
    try std.testing.expectEqual(ChainId.plasma_testnet, ChainId.fromNumericId(9746).?);
}

test "chains mod exports registry and arc" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 5_042), arc.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.arc, ChainId.fromNumericId(5_042).?);
    try std.testing.expectEqual(ChainId.arc_testnet, ChainId.fromNumericId(5_042_002).?);
}

test "chains mod exports registry and tempo" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 4_217), tempo.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.tempo, ChainId.fromNumericId(4_217).?);
    try std.testing.expectEqual(ChainId.tempo_moderato, ChainId.fromNumericId(42_431).?);
}

test "chains mod exports registry and ink" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 57_073), ink.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.ink, ChainId.fromNumericId(57_073).?);
    try std.testing.expectEqual(ChainId.ink_sepolia, ChainId.fromNumericId(763_373).?);
}

test "chains mod exports registry and op_mainnet" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 10), op_mainnet.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.op_mainnet, ChainId.fromNumericId(10).?);
    try std.testing.expectEqual(ChainId.op_sepolia, ChainId.fromNumericId(11_155_420).?);
}

test "chains mod exports registry and worldchain" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 480), worldchain.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.worldchain, ChainId.fromNumericId(480).?);
    try std.testing.expectEqual(ChainId.worldchain_sepolia, ChainId.fromNumericId(4_801).?);
}

test "chains mod exports registry and xlayer" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u64, 196), xlayer.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(ChainId.xlayer, ChainId.fromNumericId(196).?);
    try std.testing.expectEqual(ChainId.xlayer_testnet, ChainId.fromNumericId(1_952).?);
}
