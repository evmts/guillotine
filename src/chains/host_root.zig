//! Aggregator for real-EVM chain hosts owned by `src/chains_package.zig`.

pub const evm_profiles = @import("evm_profiles.zig");
pub const tx_types = @import("tx_types.zig");
pub const host_common = @import("host_common.zig");
pub const op_host_common = @import("op_host_common.zig");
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
pub const worldchain_support = @import("worldchain/host_support.zig");
const worldchain_e2e = @import("worldchain/host_e2e.zig");
pub const xlayer = @import("xlayer/host.zig");
const xlayer_e2e = @import("xlayer/host_e2e.zig");

// Seven bulk chain hosts (gnosis, cronos, mantle, polygon, avalanche, flare,
// monad) are tested via chains_secondary_host_tests.zig to reduce peak compile memory.
test {
    _ = evm_profiles;
    _ = tx_types;
    _ = host_common;
    _ = op_host_common;
    _ = robinhood;
    _ = hyperevm;
    _ = hyperevm_e2e;
    _ = bsc;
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
    _ = xlayer;
    _ = xlayer_e2e;
}
