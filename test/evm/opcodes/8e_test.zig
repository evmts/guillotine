const std = @import("std");
const common = @import("common.zig");

test "opcode 0x8e differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x8e, .{
        .expected_success = true,
        .expected_word = 1,
    });
}
