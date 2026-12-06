const std = @import("std");
const common = @import("common.zig");

test "opcode 0x1d differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x1d, .{
        .expected_success = true,
        .expected_word = std.math.maxInt(u256) - 1,
    });
}
