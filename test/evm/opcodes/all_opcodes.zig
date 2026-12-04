// Each suite also runs independently in the Linux Debug CI matrix.
test {
    _ = @import("suite_core.zig");
    _ = @import("suite_stack_system.zig");
    _ = @import("suite_forks.zig");
    _ = @import("suite_gas.zig");
    _ = @import("suite_regressions.zig");
}
