const std = @import("std");
const common = @import("common.zig");

test "opcode 0xfd differential test" {
    const out = try common.expectOpcodeDifferential(std.testing.allocator, 0xfd, .{
        .expected_success = false,
    });
    try std.testing.expect(out.gas_left > 0);
    try std.testing.expectEqual(@as(usize, 32), out.output_len);
    try std.testing.expectEqual(@as(u256, 0xdeadbeef), out.output_word.?);
}
