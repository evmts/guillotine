//! Test aggregator for the Monad staking precompile port
//! (`category/execution/monad/staking/`). Imported from `src/chains/test_root.zig`.

comptime {
    _ = @import("state.zig");
    _ = @import("memory_state.zig");
    _ = @import("errors.zig");
    _ = @import("constants.zig");
    _ = @import("storage.zig");
    _ = @import("keys.zig");
    _ = @import("validator.zig");
    _ = @import("delegator.zig");
    _ = @import("math.zig");
    _ = @import("abi.zig");
    _ = @import("events.zig");
    _ = @import("crypto.zig");
    _ = @import("rewards.zig");
    _ = @import("linked_list.zig");
    _ = @import("call.zig");
    _ = @import("delegate.zig");
    _ = @import("mutations.zig");
    _ = @import("getters.zig");
    _ = @import("syscalls.zig");
    _ = @import("mod.zig");
    _ = @import("test_support.zig");
    _ = @import("lifecycle_test.zig");
    _ = @import("reverts_test.zig");
    _ = @import("valset_test.zig");
}
