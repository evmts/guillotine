//! Unit test aggregator for pure chain consensus modules (`zig build test-chains`).

comptime {
    _ = @import("mod.zig");
    _ = @import("chain_spec.zig");
    _ = @import("registry.zig");
    _ = @import("polygon/mod.zig");
    _ = @import("avalanche/mod.zig");
    _ = @import("avalanche/hardforks.zig");
    _ = @import("avalanche/acp176.zig");
    _ = @import("avalanche/precompiles.zig");
    _ = @import("polygon/hardforks.zig");
    _ = @import("polygon/system_contracts.zig");
    _ = @import("polygon/eip1559.zig");
    _ = @import("polygon/fees.zig");
    _ = @import("polygon/precompiles.zig");
    _ = @import("polygon/config.zig");
    _ = @import("hyperevm/mod.zig");
    _ = @import("hyperevm/hardforks.zig");
    _ = @import("hyperevm/dual_block.zig");
    _ = @import("hyperevm/eip1559.zig");
    _ = @import("hyperevm/fees.zig");
    _ = @import("hyperevm/system_contracts.zig");
    _ = @import("hyperevm/core_writer.zig");
    _ = @import("hyperevm/core_state.zig");
    _ = @import("hyperevm/read_abi.zig");
    _ = @import("hyperevm/read_precompiles.zig");
    _ = @import("hyperevm/precompiles.zig");
    _ = @import("hyperevm/config.zig");
}

test {
    @import("std").testing.refAllDecls(@import("mod.zig"));
}
