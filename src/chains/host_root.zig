//! Aggregator for real-EVM chain hosts owned by `src/chains_package.zig`.

pub const evm_profiles = @import("evm_profiles.zig");
pub const tx_types = @import("tx_types.zig");
pub const host_common = @import("host_common.zig");
pub const gnosis = @import("gnosis/host.zig");
pub const cronos = @import("cronos/host.zig");
pub const mantle = @import("mantle/host.zig");
pub const robinhood = @import("robinhood/host.zig");
pub const polygon = @import("polygon/host.zig");
pub const hyperevm = @import("hyperevm/host.zig");
const hyperevm_e2e = @import("hyperevm/host_e2e.zig");
pub const avalanche = @import("avalanche/host.zig");
pub const flare = @import("flare/host.zig");
pub const bsc = @import("bsc/host.zig");
pub const monad = @import("monad/host.zig");
pub const plasma = @import("plasma/host.zig");
const plasma_e2e = @import("plasma/host_e2e.zig");
pub const arc = @import("arc/host.zig");
pub const tempo = @import("tempo/host.zig");
const tempo_support = @import("tempo/host_support.zig");
pub const ink = @import("ink/host.zig");
const ink_e2e = @import("ink/host_e2e.zig");
pub const op_mainnet = @import("op_mainnet/host.zig");
pub const worldchain = @import("worldchain/host.zig");
const worldchain_support = @import("worldchain/host_support.zig");
const worldchain_e2e = @import("worldchain/host_e2e.zig");

test {
    _ = evm_profiles;
    _ = tx_types;
    _ = host_common;
    _ = mantle;
    _ = robinhood;
    _ = polygon;
    _ = hyperevm;
    _ = hyperevm_e2e;
    _ = avalanche;
    _ = flare;
    _ = bsc;
    _ = gnosis;
    _ = monad;
    _ = cronos;
    _ = plasma;
    _ = plasma_e2e;
    _ = arc;
    _ = tempo;
    _ = tempo_support;
    _ = ink;
    _ = ink_e2e;
    _ = op_mainnet;
    _ = worldchain;
    _ = worldchain_support;
    _ = worldchain_e2e;
}
