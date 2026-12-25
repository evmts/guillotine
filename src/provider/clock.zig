//! Monotonic clock and sleep for the provider module.
//!
//! Zig 0.17 moved time and sleep behind `std.Io`. The provider has no `Io`
//! parameter in its public API, so it reads the `.awake` monotonic clock
//! through the process-wide single-threaded `Io` instance (the same pattern
//! as `src/native_stack.zig`). Both calls are plain syscalls and are safe to
//! use from any thread.

const std = @import("std");
const posix = std.posix;

/// The process-wide `Io` the provider uses for clocks, sleeps and HTTP clients.
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Guards the first use of `network_threaded`.
var network_mutex: std.Io.Mutex = .init;
var network_threaded: ?std.Io.Threaded = null;

/// The process-wide `Io` for requests that must stop at a deadline.
///
/// `io()` runs every task inline, so it cannot interrupt a blocked socket call. This
/// instance runs tasks on worker threads, where they can be canceled. The workers and the
/// signal handlers it installs live until the process exits.
pub fn networkIo() std.Io {
    std.Io.Threaded.mutexLockUncancelable(&network_mutex);
    defer std.Io.Threaded.mutexUnlock(&network_mutex);
    if (network_threaded == null) network_threaded = .init(std.heap.page_allocator, .{});
    // Operations can signal a worker before an explicit task cancellation.
    ensureInterruptHandler();
    return network_threaded.?.io();
}

/// Whether canceling a task of `networkIo` interrupts its system call with SIGIO.
pub const has_sigio = posix.Sigaction != void and posix.SIG != void and @hasField(posix.SIG, "IO");

/// Make sure SIGIO interrupts a system call. Call this before canceling a task of `networkIo`.
///
/// The default action of SIGIO ends the process on Linux. `std.Io.Threaded.deinit` puts back
/// the action its `init` found, so another instance can remove the handler `networkIo` needs.
pub fn ensureInterruptHandler() void {
    if (comptime !has_sigio) return;
    var action: posix.Sigaction = undefined;
    posix.sigaction(.IO, null, &action);
    const handler = action.handler.handler;
    if (handler != posix.SIG.DFL and handler != posix.SIG.IGN) return;
    action = .{ .handler = .{ .handler = interrupt }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.IO, &action, null);
}

fn interrupt(_: posix.SIG) callconv(.c) void {}

/// Nanoseconds on the monotonic clock. Only differences are meaningful.
pub fn nanoTimestamp() i96 {
    return std.Io.Timestamp.now(io(), .awake).nanoseconds;
}

/// Milliseconds on the monotonic clock. Only differences are meaningful.
pub fn milliTimestamp() i64 {
    return @intCast(@divFloor(nanoTimestamp(), std.time.ns_per_ms));
}

/// Block the calling thread for `ns` nanoseconds.
pub fn sleep(ns: u64) std.Io.Cancelable!void {
    return io().sleep(.fromNanoseconds(ns), .awake);
}

test "clock is monotonic across a sleep" {
    const start = nanoTimestamp();
    try sleep(2 * std.time.ns_per_ms);
    const elapsed = nanoTimestamp() - start;
    try std.testing.expect(elapsed >= 2 * std.time.ns_per_ms);
}
