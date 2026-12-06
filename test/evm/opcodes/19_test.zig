const std = @import("std");
const common = @import("common.zig");

test "opcode 0x19 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x19, .{
        .expected_success = true,
        .expected_word = std.math.maxInt(u256),
    });
}
