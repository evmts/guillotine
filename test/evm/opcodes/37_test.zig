const std = @import("std");
const common = @import("common.zig");

test "opcode 0x37 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x37, .{
        .expected_success = true,
    });
    // Copy 4 bytes of calldata to memory[0] and return 32 bytes to verify contents.
    const code = [_]u8{
        0x60, 0x04, 0x5f, 0x5f, 0x37, // PUSH1 4, PUSH0, PUSH0, CALLDATACOPY
        0x60, 0x20, 0x5f, 0xf3, // PUSH1 32, PUSH0, RETURN
    };
    const input = [_]u8{ 0xca, 0xfe, 0xba, 0xbe };
    _ = try common.expectDifferential(std.testing.allocator, &code, .{
        .input = &input,
        .compare_minimal_gas = false,
        .expected_success = true,
        .expected_word = @as(u256, 0xcafebabe) << (28 * 8),
    });
}
