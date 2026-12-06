const std = @import("std");
const common = @import("common.zig");

test "opcode 0xf7 differential test" {
    const out = try common.expectOpcodeDifferential(std.testing.allocator, 0xf7, .{
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), out.gas_left);
}
