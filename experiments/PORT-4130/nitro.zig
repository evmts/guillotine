//! Drop-in stand-in for `lib/nitro-brotli/encoder.zig`, used to run Guillotine's unmodified
//! consumers on the oracle. Levels and sizes outside the slice go to the vendored encoder.
const std = @import("std");
const vendored = @import("vendored");
const poster = @import("poster");

pub fn compressedSize(allocator: std.mem.Allocator, input: []const u8, level: u32) !usize {
    if (level != 1 or input.len > poster.max_input) return vendored.compressedSize(allocator, input, level);
    var oracle = try poster.Oracle.init(allocator, input.len);
    defer oracle.deinit();
    return oracle.size(input);
}
