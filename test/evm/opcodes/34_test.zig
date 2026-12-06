const std = @import("std");
const common = @import("common.zig");

test "opcode 0x34 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x34, .{
        .value = 0x1234_5678,
        .expected_success = true,
        .expected_word = 0x1234_5678,
    });
}
