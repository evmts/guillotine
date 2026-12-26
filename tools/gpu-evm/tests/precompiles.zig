//! Device tests of the precompiles (shaders/precompile*.h).
//!
//!     dev.sh test tests/precompiles.zig shaders/precompile_unit.metal
test {
    _ = @import("precompiles_hash.zig");
    _ = @import("precompiles_ecdsa.zig");
    _ = @import("precompiles_modexp.zig");
}
