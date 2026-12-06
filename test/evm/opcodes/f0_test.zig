const std = @import("std");
const common = @import("common.zig");

test "opcode 0xf0 differential test" {
    const out = try common.expectOpcodeDifferential(std.testing.allocator, 0xf0, .{
        .expected_success = true,
    });
    try std.testing.expectEqual(@as(usize, 32), out.output_len);
    try std.testing.expect(out.output_word.? != 0);
}
