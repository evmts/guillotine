const std = @import("std");
const common = @import("common.zig");

test "opcode 0x89 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x89, .{
        .expected_success = true,
        .expected_word = 1,
    });
}
