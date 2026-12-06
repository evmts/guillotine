const std = @import("std");
const common = @import("common.zig");

test "opcode 0x54 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x54, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
