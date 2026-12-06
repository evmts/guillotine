const std = @import("std");
const common = @import("common.zig");

test "opcode 0x3a GASPRICE differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x3a, .{
        .gas_price = 42_000_000_000,
        .expected_success = true,
        .expected_word = 42_000_000_000,
    });
}
