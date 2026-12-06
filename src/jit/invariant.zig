//! Internal invariant checks for the JIT compiler.
//!
//! This mirrors `src/internal/invariant.zig` exactly. `src/jit` is also built
//! as its own module rooted at `src/jit/root.zig`, which cannot import files
//! outside its directory, so it keeps this copy.
//!
//! `invariant.assert` is a development aid for internal programmer invariants,
//! never a security mechanism. Validation that guards memory safety and
//! untrusted input still happens before the code that asserts, and returns
//! typed errors.
//!
//! - In Debug, ReleaseSafe and every test binary a failed check logs at error
//!   level. Execution continues, so an embedded EVM never aborts its host. Zig's
//!   test runner fails any test that logs an error, so a violation fails CI.
//! - In ReleaseFast and ReleaseSmall the call is an empty inline function. The
//!   caller still evaluates the condition, so write it free of side effects (a
//!   comparison of loaded values) and the optimizer deletes it with the call.
//!
//! Checks run only in the compiler itself, never inside emitted machine code.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.jit_invariant);

/// True when `assert` evaluates its condition: Debug, ReleaseSafe and tests.
pub const enabled = builtin.mode == .debug or builtin.mode == .safe or builtin.is_test;

/// Check an internal invariant. See the module documentation for the contract.
pub inline fn assert(condition: bool, comptime message: []const u8) void {
    if (comptime !enabled) return;
    if (!condition) {
        @branchHint(.cold);
        fail(message);
    }
}

fn fail(comptime message: []const u8) void {
    @branchHint(.cold);
    log.err("INVARIANT VIOLATED: {s}", .{message});
}

test "jit invariant.assert accepts a true condition without logging" {
    assert(true, "a true condition never logs");
}

test "jit invariant.enabled is on in every test binary" {
    try std.testing.expect(enabled);
}
