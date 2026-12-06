const std = @import("std");
const common = @import("common.zig");

test "opcode 0x41 differential test" {
    var expected: u256 = 0;
    for (common.default_coinbase.bytes) |b| expected = (expected << 8) | b;
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x41, .{
        .expected_success = true,
        .expected_word = expected,
    });
}
