const std = @import("std");
const common = @import("common.zig");

test "opcode 0x42 TIMESTAMP differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x42, .{
        .block_timestamp = 1_765_432_100,
        .expected_success = true,
        .expected_word = 1_765_432_100,
    });
}
