const std = @import("std");
const common = @import("common.zig");

test "opcode 0x56 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x56, .{
        .expected_success = true,
    });
}
