//! Growth of buffers that the host and the kernels share.
const std = @import("std");
const device = @import("device.zig");

/// Replaces `buffer` by one of `bytes` bytes and keeps the first `keep` bytes. The GPU must not
/// use the buffer, and address tables that name it must be written again.
pub fn resize(dev: *device.Device, buffer: *device.Buffer, keep: usize, bytes: usize) !void {
    var bigger = try dev.buffer(bytes);
    const count = @min(keep, @min(bytes, buffer.len));
    @memcpy(bigger.ptr[0..count], buffer.ptr[0..count]);
    buffer.deinit();
    buffer.* = bigger;
}

/// The capacity for `need` entries: the next power of two, at least twice the old capacity, at
/// most `limit`.
pub fn capacity(old: u32, need: usize, limit: u32) error{TableFull}!u32 {
    if (need <= old) return old;
    if (need > limit) return error.TableFull;
    const wanted: u64 = @max(need, @as(usize, old) * 2);
    const size = std.math.ceilPowerOfTwo(u64, wanted) catch return error.TableFull;
    return @intCast(@min(size, limit));
}

test "capacities are powers of two up to the limit" {
    try std.testing.expectEqual(@as(u32, 16), try capacity(16, 16, 1000));
    try std.testing.expectEqual(@as(u32, 32), try capacity(16, 17, 1000));
    try std.testing.expectEqual(@as(u32, 128), try capacity(16, 100, 1000));
    try std.testing.expectEqual(@as(u32, 1000), try capacity(16, 1000, 1000));
    try std.testing.expectError(error.TableFull, capacity(16, 1001, 1000));
}
