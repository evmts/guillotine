const std = @import("std");
const common = @import("common.zig");

test "opcode 0x43 NUMBER differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x43, .{
        .block_number = 24_123_456,
        .expected_success = true,
        .expected_word = 24_123_456,
    });
}
