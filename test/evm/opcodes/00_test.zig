const std = @import("std");
const common = @import("common.zig");

test "opcode 0x00 differential test" {
    const out = try common.expectOpcodeDifferential(std.testing.allocator, 0x00, .{
        .expected_success = true,
    });
    try std.testing.expectEqual(@as(usize, 0), out.output_len);
}
