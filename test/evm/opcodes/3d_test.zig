const std = @import("std");
const common = @import("common.zig");

test "opcode 0x3d differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x3d, .{
        .expected_success = true,
    });
    const code = [_]u8{ 0x3d, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    _ = try common.expectDifferential(std.testing.allocator, &code, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
