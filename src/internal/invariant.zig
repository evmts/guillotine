//! Internal invariant checks for code that has no `Tracer` pointer.
//!
//! `invariant.assert` has the same contract as `Tracer.assert`: a development aid
//! for internal programmer invariants, never a security mechanism. Validation that
//! guards memory safety and untrusted input still happens before the code that
//! asserts, and returns typed errors.
//!
//! - In Debug, ReleaseSafe and every test binary a failed check logs at error
//!   level. Execution continues, so an embedded EVM never aborts its host. Zig's
//!   test runner fails any test that logs an error, so a violation fails CI.
//! - In ReleaseFast and ReleaseSmall the call is an empty inline function. The
//!   caller still evaluates the condition, so write it free of side effects (a
//!   comparison of loaded values) and the optimizer deletes it with the call.
//!
//! Code that can reach a `Tracer` (Evm, Frame, opcode handlers) uses
//! `tracer.assert` instead, which also records the failure in `failed_checks`.

const builtin = @import("builtin");
const log = @import("../log.zig");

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

test "invariant.assert accepts a true condition without logging" {
    assert(true, "a true condition never logs");
}

test "invariant.enabled is on in every test binary" {
    try @import("std").testing.expect(enabled);
}
