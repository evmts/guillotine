const std = @import("std");
const common = @import("common.zig");

test "opcode 0x50 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x50, .{
        .expected_success = true,
    });
}
