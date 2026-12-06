const std = @import("std");
const common = @import("common.zig");

test "opcode 0x38 differential test" {
    const code = try common.build_bytecode(std.testing.allocator, 0x38);
    defer std.testing.allocator.free(code);
    _ = try common.expectDifferential(std.testing.allocator, code, .{
        .expected_success = true,
        .expected_word = code.len,
    });
}
