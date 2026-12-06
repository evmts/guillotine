const std = @import("std");
const common = @import("common.zig");

test "opcode 0x45 GASLIMIT differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x45, .{
        .block_gas_limit = 60_000_000,
        .expected_success = true,
        .expected_word = 60_000_000,
    });
}
