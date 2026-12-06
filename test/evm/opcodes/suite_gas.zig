test {
    _ = @import("gas_accounting.zig");
    _ = @import("eip7623_floor.zig");
    _ = @import("gas_sweep.zig");
    _ = @import("error_precedence_test.zig");
    _ = @import("osaka_eips.zig");
    _ = @import("static_jump_invalid.zig");
    _ = @import("calldatacopy_e2e.zig");
    _ = @import("create_nonce.zig");
    _ = @import("handler_bounds_regression.zig");
    _ = @import("build_config.zig");
}
