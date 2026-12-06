const std = @import("std");
const common = @import("common.zig");

test "opcode 0x49 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x49, .{
        .expected_success = true,
        .expected_word = std.mem.readInt(u256, &common.default_blob_hashes[0], .big),
    });
}
