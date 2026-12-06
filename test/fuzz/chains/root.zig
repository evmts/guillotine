//! Multi-chain fuzz target aggregator imported by `test/fuzz/root.zig`.

pub const gnosis = @import("gnosis_fuzz.zig");
pub const cronos_fuzz = @import("cronos_fuzz.zig");
pub const mantle = @import("mantle_fuzz.zig");
pub const polygon_fuzz = @import("polygon_fuzz.zig");
pub const robinhood = @import("robinhood_fuzz.zig");
pub const hyperevm_fuzz = @import("hyperevm_fuzz.zig");
pub const avalanche_fuzz = @import("avalanche_fuzz.zig");
pub const flare_fuzz = @import("flare_fuzz.zig");
pub const bsc_fuzz = @import("bsc_fuzz.zig");
pub const monad_fuzz = @import("monad_fuzz.zig");
pub const plasma_fuzz = @import("plasma_fuzz.zig");
pub const arc_fuzz = @import("arc_fuzz.zig");
pub const tempo_fuzz = @import("tempo_fuzz.zig");
pub const ink_fuzz = @import("ink_fuzz.zig");
pub const op_mainnet_fuzz = @import("op_mainnet_fuzz.zig");
pub const builtins_fuzz = @import("builtins_fuzz.zig");
pub const worldchain_fuzz = @import("worldchain_fuzz.zig");
pub const xlayer_fuzz = @import("xlayer_fuzz.zig");

test {
    _ = mantle;
    _ = polygon_fuzz;
    _ = robinhood;
    _ = hyperevm_fuzz;
    _ = avalanche_fuzz;
    _ = flare_fuzz;
    _ = bsc_fuzz;
    _ = gnosis;
    _ = monad_fuzz;
    _ = cronos_fuzz;
    _ = plasma_fuzz;
    _ = arc_fuzz;
    _ = tempo_fuzz;
    _ = ink_fuzz;
    _ = op_mainnet_fuzz;
    _ = builtins_fuzz;
    _ = worldchain_fuzz;
    _ = xlayer_fuzz;
}
