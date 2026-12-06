const std = @import("std");
const common = @import("common.zig");

test "opcode 0x92 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x92, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
