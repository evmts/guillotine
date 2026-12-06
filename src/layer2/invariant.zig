//! Internal invariant checks for `src/layer2/` files.
//!
//! Mirrors `src/internal/invariant.zig` so `layer2-tests` (rooted at
//! `src/layer2/test_root.zig`) can check internal invariants without importing
//! outside its module path.

const builtin = @import("builtin");
const std = @import("std");

/// True when `assert` evaluates its condition: Debug, ReleaseSafe and tests.
pub const enabled = builtin.mode == .debug or builtin.mode == .safe or builtin.is_test;

/// Check an internal invariant. Logs at error level in Debug/ReleaseSafe/test
/// builds and compiles to nothing in ReleaseFast/ReleaseSmall.
pub inline fn assert(condition: bool, comptime message: []const u8) void {
    if (comptime !enabled) return;
    if (!condition) {
        @branchHint(.cold);
        fail(message);
    }
}

fn fail(comptime message: []const u8) void {
    @branchHint(.cold);
    if (builtin.target.cpu.arch != .wasm32 or builtin.target.os.tag != .freestanding) {
        std.log.err("[EVM2] INVARIANT VIOLATED: {s}", .{message});
    }
}

test "layer2 invariant.assert accepts a true condition without logging" {
    assert(true, "a true condition never logs");
}

test "layer2 invariant.enabled is on in every test binary" {
    try std.testing.expect(enabled);
}
