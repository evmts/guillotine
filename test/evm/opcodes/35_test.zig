const std = @import("std");
const common = @import("common.zig");

test "opcode 0x35 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x35, .{
        .expected_success = true,
        .expected_word = 0,
    });
    const input = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x35, .{
        .input = &input,
        .compare_minimal_gas = false,
        .expected_success = true,
        .expected_word = @as(u256, 0xdeadbeef) << (28 * 8),
    });
}
