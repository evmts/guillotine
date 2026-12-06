const std = @import("std");
const common = @import("common.zig");

test "opcode 0x5f differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x5f, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
