const std = @import("std");
const common = @import("common.zig");

test "opcode 0x46 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x46, .{
        .chain_id = 11155111,
        .expected_success = true,
        .expected_word = 11155111,
    });
}
