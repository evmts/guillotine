const std = @import("std");
const common = @import("common.zig");

test "opcode 0xff differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0xff, .{
        .expected_success = true,
    });
}
