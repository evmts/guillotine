const std = @import("std");
const common = @import("common.zig");

test "opcode 0x3c EXTCODECOPY differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x3c, .{
        .expected_success = true,
    });
    // Copy first 4 bytes of own code to memory[0] and return 32 bytes.
    const code = [_]u8{
        0x60, 0x04, 0x5f, 0x5f, 0x30, 0x3c, // size=4, codeOffset=0, destOffset=0, addr=ADDRESS, EXTCODECOPY
        0x60, 0x20, 0x5f, 0xf3,
    };
    const first4: u256 = (@as(u256, code[0]) << 24) | (@as(u256, code[1]) << 16) | (@as(u256, code[2]) << 8) | code[3];
    _ = try common.expectDifferential(std.testing.allocator, &code, .{
        .expected_success = true,
        .expected_word = first4 << (28 * 8),
    });
}
