//! The zero bytes that follow every bytecode slice Tier 0 runs in place.
//!
//! Tier 0 dispatches on `code[pc]` and decodes PUSH immediates without comparing
//! `pc` with the code length. The last opcode can be a `PUSH32` whose 32 data
//! bytes are all missing: it reads 32 pad bytes, which are the zeros the EVM
//! defines for truncated push data, and execution resumes at the 33rd pad byte,
//! which is `0x00` (`STOP`), the halt the EVM requires past the end of code. A
//! database that declares `code_has_stop_sentinel` returns code that already
//! carries the pad; other code is copied with it per frame.
const std = @import("std");

/// Number of zero bytes after the last code byte: 32 of push data and one `STOP`.
pub const len: usize = 33;

/// Copy `code` and its pad into an arena. The result has `code.len` bytes; the
/// allocation is `len` bytes longer, so only an arena can release it.
pub fn dupe(arena: std.mem.Allocator, code: []const u8) std.mem.Allocator.Error![]const u8 {
    const padded = try arena.alloc(u8, code.len + len);
    @memcpy(padded[0..code.len], code);
    @memset(padded[code.len..], 0);
    return padded[0..code.len];
}

/// Copy `code` and its pad with a general allocator. Release it with `free`.
pub fn alloc(allocator: std.mem.Allocator, code: []const u8) std.mem.Allocator.Error![:0]const u8 {
    const padded = try allocator.alloc(u8, code.len + len);
    @memcpy(padded[0..code.len], code);
    @memset(padded[code.len..], 0);
    return padded[0..code.len :0];
}

/// Release a slice `alloc` returned.
pub fn free(allocator: std.mem.Allocator, code: [:0]const u8) void {
    allocator.free(code.ptr[0 .. code.len + len]);
}

test "dupe copies the code and zeroes the pad after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code = [_]u8{ 0x60, 0xFF, 0x7F };
    const copy = try dupe(arena.allocator(), &code);
    try std.testing.expectEqualSlices(u8, &code, copy);
    for (copy.ptr[copy.len .. copy.len + len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    const empty = try dupe(arena.allocator(), &.{});
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectEqual(@as(u8, 0), empty.ptr[0]);
}

test "alloc and free pair on the padded length" {
    const code = [_]u8{ 0x7F, 0x01 };
    const copy = try alloc(std.testing.allocator, &code);
    defer free(std.testing.allocator, copy);
    try std.testing.expectEqualSlices(u8, &code, copy);
    for (copy.ptr[copy.len .. copy.len + len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}
