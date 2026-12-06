const std = @import("std");
const common = @import("common.zig");

test "opcode 0xf2 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0xf2, .{});
}
