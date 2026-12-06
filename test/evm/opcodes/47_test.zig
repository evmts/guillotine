const std = @import("std");
const common = @import("common.zig");

test "opcode 0x47 SELFBALANCE differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x47, .{
        .contract_balance = 0x1234_5678_9abc_def0,
        .expected_success = true,
        .expected_word = 0x1234_5678_9abc_def0,
    });
}
