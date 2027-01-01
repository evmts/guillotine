//! The oracle as a freestanding WebAssembly module: write bytes at `input()`, call `price`.
const std = @import("std");
const poster = @import("poster");

const capacity = 1 << 16;
var bytes: [capacity]u8 = undefined;
var memory: [1_400_000]u8 = undefined;
var arena: std.heap.FixedBufferAllocator = .init(&memory);
var oracle: ?poster.Oracle = null;
var frozen: ?poster.Frozen = null;

export fn input() [*]u8 {
    return &bytes;
}

fn ready() ?*poster.Oracle {
    if (oracle == null) oracle = poster.Oracle.init(arena.allocator(), capacity) catch return null;
    return &oracle.?;
}

/// Compressed size of the first `len` input bytes, or -1 if the length is out of range.
export fn price(len: u32) i32 {
    frozen = null;
    if (len > capacity) return -1;
    const o = ready() orelse return -1;
    return @intCast(o.size(bytes[0..len]) catch return -1);
}

export fn freeze(len: u32, split: u32) i32 {
    frozen = null;
    if (len > capacity) return -1;
    const o = ready() orelse return -1;
    frozen = o.freeze(bytes[0..len], split) catch return -1;
    return 0;
}

/// Like `price` for bytes that changed only from `split` on; -1 asks for a new `freeze`.
export fn variant(len: u32) i32 {
    if (len > capacity) return -1;
    const f = &(frozen orelse return -1);
    return @intCast(f.size(bytes[0..len]) catch return -1);
}
