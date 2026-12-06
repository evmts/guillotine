//! Unit test aggregator for pure chain consensus modules (`zig build test-chains`).

comptime {
    _ = @import("mod.zig");
    _ = @import("chain_spec.zig");
    _ = @import("registry.zig");
    _ = @import("polygon/mod.zig");
    _ = @import("polygon/hardforks.zig");
    _ = @import("polygon/system_contracts.zig");
    _ = @import("polygon/eip1559.zig");
    _ = @import("polygon/fees.zig");
    _ = @import("polygon/precompiles.zig");
    _ = @import("polygon/config.zig");
}

test {
    @import("std").testing.refAllDecls(@import("mod.zig"));
}
