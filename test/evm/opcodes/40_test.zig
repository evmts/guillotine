const std = @import("std");
const common = @import("common.zig");

test "opcode 0x40 differential test" {
    // Out-of-window block 1 at block 20_000_000 yields 0.
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x40, .{
        .expected_success = true,
        .expected_word = 0,
    });
    // In-window ancestor block (number - 1) returns its configured hash.
    const parent_hash: [32]u8 = [_]u8{0x42} ++ @as([30]u8, @splat(0x11)) ++ [_]u8{0x99};
    const hashes = [_][32]u8{parent_hash};
    const code = [_]u8{ 0x60, 0x09, 0x40, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    _ = try common.expectDifferential(std.testing.allocator, &code, .{
        .block_number = 10,
        .block_hashes = &hashes,
        .expected_success = true,
        .expected_word = std.mem.readInt(u256, &parent_hash, .big),
    });
}
