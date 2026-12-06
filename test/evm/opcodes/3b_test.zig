const std = @import("std");
const common = @import("common.zig");

test "opcode 0x3b EXTCODESIZE differential test" {
    const code = try common.build_bytecode(std.testing.allocator, 0x3b);
    defer std.testing.allocator.free(code);
    _ = try common.expectDifferential(std.testing.allocator, code, .{
        .expected_success = true,
        .expected_word = code.len,
    });
    // Cold empty address yields 0.
    const empty_code = [_]u8{ 0x60, 0x77, 0x3b, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    _ = try common.expectDifferential(std.testing.allocator, &empty_code, .{
        .expected_success = true,
        .expected_word = 0,
    });
}
