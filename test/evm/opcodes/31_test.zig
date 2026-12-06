const std = @import("std");
const common = @import("common.zig");

test "opcode 0x31 BALANCE differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x31, .{
        .contract_balance = 987_654_321,
        .expected_success = true,
        .expected_word = 987_654_321,
    });
    // Cold empty address balance must charge cold access gas and return 0.
    const code = [_]u8{
        0x60, 0x77, 0x31, // PUSH1 0x77; BALANCE
        0x5f, 0x52, 0x60,
        0x20, 0x5f, 0xf3,
    };
    _ = try common.expectDifferential(std.testing.allocator, &code, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
