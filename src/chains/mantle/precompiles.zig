//! Everest and Skadi add RIP-7212. Limb and Arsia use the Osaka table unchanged.
const std = @import("std");
const op = @import("../../layer2/optimism/precompiles.zig");
const Entry = @import("../chain_spec.zig").PrecompileEntry;
const Fork = @import("hardforks.zig").Fork;

pub fn entries(fork: Fork) []const Entry {
    return switch (fork) {
        .everest, .skadi => &.{.{ .address = op.P256_VERIFY_ADDRESS, .execute = op.p256Verify }},
        else => &.{},
    };
}

test "Mantle P256 moves from override to Osaka builtin at Limb" {
    try std.testing.expectEqual(@as(usize, 1), entries(.everest).len);
    try std.testing.expectEqual(@as(usize, 0), entries(.limb).len);
    try std.testing.expectEqual(@as(u64, 3450), op.P256_VERIFY_GAS);
}
