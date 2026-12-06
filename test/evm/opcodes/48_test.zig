const std = @import("std");
const common = @import("common.zig");

test "opcode 0x48 BASEFEE differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x48, .{
        .base_fee = 25_000_000_000,
        .expected_success = true,
        .expected_word = 25_000_000_000,
    });
}
