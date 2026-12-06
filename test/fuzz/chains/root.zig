//! Multi-chain fuzz target aggregator imported by `test/fuzz/root.zig`.

pub const polygon_fuzz = @import("polygon_fuzz.zig");

test {
    _ = polygon_fuzz;
}
