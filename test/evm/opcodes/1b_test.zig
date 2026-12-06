const std = @import("std");
const common = @import("common.zig");

test "opcode 0x1b differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x1b, .{
        .expected_success = true,
        .expected_word = 12,
    });
}
