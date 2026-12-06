const std = @import("std");
const common = @import("common.zig");

test "opcode 0x9b differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x9b, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
