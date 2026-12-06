const std = @import("std");
const common = @import("common.zig");

test "opcode 0xfe differential test" {
    const out = try common.expectOpcodeDifferential(std.testing.allocator, 0xfe, .{
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), out.gas_left);
}
