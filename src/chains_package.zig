//! Root of the public `chains` package module (`dep.module("chains")`).
//!
//! Mirrors `src/layer2_package.zig`: `evm` owns `src/chains/mod.zig` (pure chain
//! specs, hardforks, fees, precompiles), while this package root re-exports
//! `evm.chains` and owns the real-EVM `evm_profiles` and execution hosts
//! (`src/chains/host_root.zig`) so there is no circular module ownership.

const chains = @import("evm").chains;

pub const chain_spec = chains.chain_spec;
pub const registry = chains.registry;
pub const gnosis = chains.gnosis;
pub const GnosisHost = hosts.gnosis.GnosisHost;
pub const cronos = chains.cronos;
pub const mantle = chains.mantle;
pub const MantleHost = hosts.mantle.MantleHost;
pub const robinhood = chains.robinhood;
pub const polygon = chains.polygon;
pub const hyperevm = chains.hyperevm;
pub const avalanche = chains.avalanche;
pub const flare = chains.flare;
pub const bsc = chains.bsc;
pub const monad = chains.monad;
pub const plasma = chains.plasma;
pub const arc = chains.arc;
pub const tempo = chains.tempo;
pub const ink = chains.ink;
pub const op_mainnet = chains.op_mainnet;
pub const worldchain = chains.worldchain;
pub const xlayer = chains.xlayer;
pub const ChainId = chains.ChainId;
pub const ChainSpec = chains.ChainSpec;
pub const ChainFamily = chains.ChainFamily;
pub const BaseFeeSink = chains.BaseFeeSink;
pub const GasAccountingModel = chains.GasAccountingModel;
pub const EvmProfile = chains.EvmProfile;

pub const hosts = @import("chains/host_root.zig");
pub const evm_profiles = hosts.evm_profiles;
pub const host_common = hosts.host_common;
pub const CronosHost = hosts.cronos.CronosHost;
pub const RobinhoodHost = hosts.robinhood.RobinhoodHost;
pub const RobinhoodFeeState = hosts.robinhood.FeeState;
pub const PolygonHost = hosts.polygon.PolygonHost;
pub const HyperEvmHost = hosts.hyperevm.HyperEvmHost;
pub const AvalancheHost = hosts.avalanche.AvalancheHost;
pub const FlareHost = hosts.flare.FlareHost;
pub const BscHost = hosts.bsc.BscHost;
pub const MonadHost = hosts.monad.MonadHost;
pub const PlasmaHost = hosts.plasma.PlasmaHost;
pub const ArcHost = hosts.arc.ArcHost;
pub const TempoHost = hosts.tempo.TempoHost;
pub const InkHost = hosts.ink.InkHost;
pub const OpMainnetHost = hosts.op_mainnet.OpMainnetHost;
pub const WorldChainHost = hosts.worldchain.WorldChainHost;
pub const XLayerHost = hosts.xlayer.XLayerHost;

test {
    _ = hosts;
}

test "chains_package re-exports registry, evm_profiles, and PolygonHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(polygon.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u32, 32_768), cfg.max_bytecode_size);
    try std.testing.expectEqual(@as(u64, 60_000_000), cfg.block_gas_limit);
}

test "chains_package re-exports HyperEvmHost and the HyperEvm chain spec" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(hyperevm.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 30_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(usize, 28), cfg.precompile_overrides.len);
    try std.testing.expect(@hasDecl(HyperEvmHost(.mainnet, .V2, .optimized), "Spec"));
}

test "chains_package re-exports bsc and BscHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(bsc.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 140_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(u64, 56), BscHost(.mainnet, .PASTEUR, .optimized).Spec.chain_id);
}
test "chains_package re-exports plasma and PlasmaHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(plasma.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 36_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(u64, 9745), PlasmaHost(.mainnet, .optimized).Spec.chain_id);
}

test "chains_package re-exports arc and ArcHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(arc.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 30_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(usize, 0), cfg.disabled_precompiles.len);
    try std.testing.expectEqual(@as(u64, 5_042), ArcHost(.mainnet, .ZERO8, .optimized).Spec.chain_id);
}

test "chains_package re-exports tempo and TempoHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(tempo.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 500_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(usize, 1), cfg.precompile_overrides.len);
    try std.testing.expectEqual(@as(u64, 4_217), TempoHost(.mainnet, .T0, .optimized).Spec.chain_id);
}

test "chains_package re-exports ink and InkHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(ink.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 30_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(usize, 5), cfg.precompile_overrides.len);
    try std.testing.expectEqual(@as(u64, 57_073), InkHost(.mainnet, .JOVIAN, .optimized).Spec.chain_id);
}

test "chains_package re-exports op_mainnet and OpMainnetHost" {
    const std = @import("std");
    const cfg = comptime hosts.op_mainnet.precompiles.evmConfig(.mainnet, .JOVIAN, .optimized);
    try std.testing.expectEqual(@as(usize, 5), cfg.precompile_overrides.len);
    try std.testing.expectEqual(@as(u64, 10), OpMainnetHost(.mainnet, .JOVIAN, .optimized).Spec.chain_id);
    try std.testing.expectEqual(@as(u64, 40_000_000), op_mainnet.MAINNET_SPEC.block_gas_limit);
}

test "chains_package re-exports worldchain and WorldChainHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(worldchain.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 100_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(usize, 5), cfg.precompile_overrides.len);
    try std.testing.expectEqual(@as(u64, 480), WorldChainHost(.mainnet, .JOVIAN, .optimized).Spec.chain_id);
}

test "chains_package re-exports xlayer and XLayerHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(xlayer.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u64, 210_000_000), cfg.block_gas_limit);
    try std.testing.expectEqual(@as(usize, 5), cfg.precompile_overrides.len);
    try std.testing.expectEqual(@as(u64, 196), XLayerHost(.mainnet, .JOVIAN, .optimized).Spec.chain_id);
}

test "chains_package re-exports robinhood and RobinhoodHost" {
    const std = @import("std");
    const cfg = comptime evm_profiles.buildEvmConfig(robinhood.MAINNET_SPEC, .optimized);
    try std.testing.expectEqual(@as(u32, 98_304), cfg.max_bytecode_size);
    try std.testing.expectEqual(@as(u64, 4_663), RobinhoodHost(.mainnet, .optimized).Spec.chain_id);
}
