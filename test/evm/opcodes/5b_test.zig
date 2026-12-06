const std = @import("std");
const common = @import("common.zig");

test "opcode 0x5b differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x5b, .{
        .expected_success = true,
    });
}
