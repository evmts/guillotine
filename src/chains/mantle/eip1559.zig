//! The parent block selects frozen BaseFee or the Arsia Jovian header algorithm.
const std = @import("std");
const op = @import("../../layer2/optimism/eip1559.zig");
const Fork = @import("hardforks.zig").Fork;

pub const Parent = op.Parent;
const constants = op.Constants{ .elasticity = 2, .denominator = 8, .denominator_canyon = 8 };

pub fn next(fork: Fork, parent: Parent) !u256 {
    return switch (fork) {
        .bedrock => op.nextBaseFee(constants, .REGOLITH, .REGOLITH, parent),
        .arsia => op.nextBaseFee(constants, .JOVIAN, .JOVIAN, parent),
        else => parent.base_fee,
    };
}

test "Mantle requires the DA footprint in Arsia parent headers" {
    var extra: [17]u8 = undefined;
    const parent = Parent{
        .base_fee = 50,
        .gas_limit = 100,
        .gas_used = 0,
        .extra_data = op.encodeExtraData(&extra, .{ .elasticity = 2, .denominator = 8, .min_base_fee = 42 }),
    };
    try std.testing.expectEqual(@as(u256, 50), try next(.limb, parent));
    try std.testing.expectError(error.MissingBlobGasUsed, next(.arsia, parent));
}
