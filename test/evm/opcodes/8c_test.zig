const std = @import("std");
const common = @import("common.zig");

test "opcode 0x8c differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x8c, .{
        .expected_success = true,
        .expected_word = 1,
    });
}
