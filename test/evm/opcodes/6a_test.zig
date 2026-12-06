const std = @import("std");
const common = @import("common.zig");

test "opcode 0x6a differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x6a, .{
        .expected_success = true,
        .expected_word = 0xaaabacadaeafb0b1b2b3b4,
    });
}
