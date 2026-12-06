const std = @import("std");
const common = @import("common.zig");

test "opcode 0x30 ADDRESS differential test" {
    var expected: u256 = 0;
    for (common.default_contract.bytes) |b| expected = (expected << 8) | b;
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x30, .{
        .expected_success = true,
        .expected_word = expected,
    });
}
