//! Multi-chain fuzz target aggregator imported by `test/fuzz/root.zig`.

pub const polygon_fuzz = @import("polygon_fuzz.zig");
pub const hyperevm_fuzz = @import("hyperevm_fuzz.zig");

test {
    _ = polygon_fuzz;
    _ = hyperevm_fuzz;
}
