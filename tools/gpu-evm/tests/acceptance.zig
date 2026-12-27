//! Acceptance tests of the engine: the mandatory regressions of DESIGN.md with small programs and
//! results worked out by hand, so they do not depend on the CPU reference. Everything runs on the
//! GPU. The callers reach a shared contract through different doors, which hides the sharing from
//! the scheduler and forces speculative groups.
//!
//!     dev.sh test tests/acceptance.zig shaders/exec_interp.metal shaders/settle.metal
test {
    _ = @import("acceptance_asm.zig");
    _ = @import("acceptance_order.zig");
    _ = @import("acceptance_money.zig");
    _ = @import("acceptance_fees.zig");
    _ = @import("acceptance_compiled.zig");
    _ = @import("acceptance_reuse.zig");
}
