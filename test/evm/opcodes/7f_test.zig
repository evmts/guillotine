const std = @import("std");
const common = @import("common.zig");

test "opcode 0x7f differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x7f, .{
        .expected_success = true,
        .expected_word = 0xaaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4c5c6c7c8c9,
    });
}
