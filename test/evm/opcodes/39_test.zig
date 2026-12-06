const std = @import("std");
const common = @import("common.zig");

test "opcode 0x39 differential test" {
    const code = try common.build_bytecode(std.testing.allocator, 0x39);
    defer std.testing.allocator.free(code);
    const first4: u256 = (@as(u256, code[0]) << 24) | (@as(u256, code[1]) << 16) | (@as(u256, code[2]) << 8) | code[3];
    _ = try common.expectDifferential(std.testing.allocator, code, .{
        .expected_success = true,
        .expected_word = first4 << (28 * 8),
    });
}
