const std = @import("std");
const common = @import("common.zig");

test "opcode 0x36 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x36, .{
        .expected_success = true,
        .expected_word = 0,
    });
    const input = [_]u8{ 1, 2, 3, 4, 5, 6, 7 };
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x36, .{
        .input = &input,
        .compare_minimal_gas = false,
        .expected_success = true,
        .expected_word = 7,
    });
}
