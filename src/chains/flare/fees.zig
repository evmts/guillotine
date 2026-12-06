//! Coreth IsPrioritisedContractCall and SAE settleFees. Eligibility depends on successful execution.
const std = @import("std");
const invariant = @import("../../internal/invariant.zig");
const system = @import("system_contracts.zig");
const Address = @import("voltaire").Address;
pub const NOMINAL: u256 = 21_000 * 25_000_000_000;
pub const SUBMISSION_START = 1711454400;
pub const PREFIX_START = 1728572400;

pub fn prioritised(time: u64, to: ?Address, limit: u64, input: []const u8, output: []const u8) bool {
    const target = to orelse return false;
    if (limit > 3_000_000) return false;
    const prefix = if (input.len >= 4) std.mem.readInt(u32, input[0..4], .big) else 0;
    if (target.eql(system.PRICE_SUBMITTER)) return time <= PREFIX_START or prefix == 0x8fc6f667 or prefix == 0xe2db5a52;
    if (!target.eql(system.SUBMISSION) or time <= SUBMISSION_START or std.mem.allEqual(u8, output, 0)) return false;
    if (time <= PREFIX_START) return true;
    return input.len <= 4500 and switch (prefix) {
        0x6c532fae, 0x9d00c9fd, 0xe1b157e7, 0x57eed580, 0x833bf6c0 => true,
        else => false,
    };
}

pub const Settlement = struct { base: u256, tip: u256, refund: u256 };
pub fn settle(limit: u64, used: u64, base: u256, price: u256, priority: bool) !Settlement {
    if (used > limit) return error.InvalidUsage;
    if (price < base) return error.InvalidPrice;
    const upfront = try std.math.mul(u256, limit, price);
    const paid = if (priority) @min(NOMINAL, price * used) else price * used;
    const principal = @min(paid, base * used);
    const tip = paid - principal;
    const refund = upfront - paid;
    invariant.assert(principal +| tip +| refund == upfront, "flare.fees.settle: wei conservation violated");
    return .{ .base = principal, .tip = tip, .refund = refund };
}

test "Flare nominal fee requires valid target, gas, prefix and positive return" {
    var data: [4501]u8 = @splat(0);
    std.mem.writeInt(u32, data[0..4], 0x6c532fae, .big);
    const time = PREFIX_START + 1;
    try std.testing.expect(prioritised(time, system.SUBMISSION, 3_000_000, data[0..4500], "\x01"));
    try std.testing.expect(!prioritised(time, system.SUBMISSION, 3_000_001, data[0..4], "\x01"));
    try std.testing.expect(!prioritised(time, system.SUBMISSION, 1, &data, "\x01"));
    try std.testing.expect(!prioritised(time, system.SUBMISSION, 1, data[0..4], "\x00"));
    try std.testing.expect(!prioritised(SUBMISSION_START, system.SUBMISSION, 1, "", "x"));
    try std.testing.expect(prioritised(PREFIX_START, system.PRICE_SUBMITTER, 1, "", ""));
    try std.testing.expect(!prioritised(time, system.PRICE_SUBMITTER, 1, "", ""));
    try std.testing.expectError(error.Overflow, settle(2, 1, 0, std.math.maxInt(u256), true));
}
