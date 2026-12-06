const std = @import("std");
const common = @import("common.zig");

test "opcode 0x5a GAS differential test" {
    // 1_000_000 - 21_000 intrinsic - 2 (GAS) = 978_998.
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x5a, .{
        .gas = 1_000_000,
        .expected_success = true,
        .expected_word = 1_000_000 - 21_000 - 2,
    });
}
