test {
    _ = @import("r1a_core_regressions_test.zig");
    _ = @import("r1_integration_regressions.zig");
    _ = @import("statepath_regressions_test.zig");
    _ = @import("dispatchpath_regressions_test.zig");
    _ = @import("tier0_differential_test.zig");
    _ = @import("w3tracer_regressions_test.zig");
    _ = @import("w3core_regressions_test.zig");
    _ = @import("state_root.zig");
    _ = @import("limb_fast_paths_test.zig");
    _ = @import("framepool_regressions_test.zig");
    _ = @import("blockguard_regressions_test.zig");
}
