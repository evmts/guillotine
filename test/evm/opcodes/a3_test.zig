const std = @import("std");
const common = @import("common.zig");

test "opcode 0xa3 differential test" {
    const out = try common.expectOpcodeDifferential(std.testing.allocator, 0xa3, .{
        .expected_success = true,
    });
    try std.testing.expectEqual(@as(usize, 1), out.logs_len);
}
