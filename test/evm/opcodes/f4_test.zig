const std = @import("std");
const common = @import("common.zig");

test "opcode 0xf4 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0xf4, .{});
}
