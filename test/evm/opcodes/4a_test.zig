const std = @import("std");
const common = @import("common.zig");

test "opcode 0x4a BLOBBASEFEE differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x4a, .{
        .blob_base_fee = 7_654_321,
        .expected_success = true,
        .expected_word = 7_654_321,
    });
}
