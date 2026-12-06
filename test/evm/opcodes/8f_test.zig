const std = @import("std");
const common = @import("common.zig");

test "opcode 0x8f differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x8f, .{
        .expected_success = true,
        .expected_word = 1,
    });
}
