const std = @import("std");
const common = @import("common.zig");

test "opcode 0x57 JUMPI differential test" {
    // Tests both false (no jump, invalid dest ignored) and true (jump to JUMPDEST).
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x57, .{
        .expected_success = true,
    });
    // True branch to non-JUMPDEST must halt exceptionally across all 4 engines.
    const bad_jump = [_]u8{ 0x60, 0x01, 0x60, 0x05, 0x57, 0x00 };
    const out = try common.expectDifferential(std.testing.allocator, &bad_jump, .{
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), out.gas_left);
}
