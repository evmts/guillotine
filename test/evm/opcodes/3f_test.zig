const std = @import("std");
const common = @import("common.zig");

test "opcode 0x3f EXTCODEHASH differential test" {
    const code = try common.build_bytecode(std.testing.allocator, 0x3f);
    defer std.testing.allocator.free(code);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(code, &hash, .{});
    _ = try common.expectDifferential(std.testing.allocator, code, .{
        .expected_success = true,
        .expected_word = std.mem.readInt(u256, &hash, .big),
    });
    // Non-existent cold account has EXTCODEHASH == 0 (EIP-1052).
    const empty_code = [_]u8{ 0x60, 0x77, 0x3f, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    _ = try common.expectDifferential(std.testing.allocator, &empty_code, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
