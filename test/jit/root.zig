//! JIT execution tests: the machine code runs in the AArch64 simulator on
//! every host, and natively as well where the host can.

test {
    _ = @import("a64_sim.zig");
    _ = @import("exec_ops_test.zig");
    _ = @import("exec_control_test.zig");
    _ = @import("fallback_test.zig");
    _ = @import("regalloc_test.zig");
}
