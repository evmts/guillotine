//! JIT execution tests: the machine code of both backends runs in the
//! AArch64 and x86-64 simulators on every host, and natively as well where
//! the host can.

test {
    _ = @import("a64_sim.zig");
    _ = @import("exec_ops_test.zig");
    _ = @import("exec_control_test.zig");
    _ = @import("fallback_test.zig");
    _ = @import("loop_test.zig");
    _ = @import("regalloc_test.zig");
    _ = @import("x86_64_test.zig");
    _ = @import("edge_and_opt_test.zig");
}
