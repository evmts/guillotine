//! JIT differential tests against Guillotine's Frame and MinimalEvm.

test {
    _ = @import("differential_test.zig");
    _ = @import("differential_random_test.zig");
    _ = @import("stateful_test.zig");
}
