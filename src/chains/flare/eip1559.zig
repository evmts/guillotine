//! Coreth AP5 sliding window, ACP-176 and Helicon ACP-283 pricing.
const std = @import("std");
const acp = @import("../avalanche/acp176.zig");
const Fork = @import("hardforks.zig").Fork;
pub const State = acp.State;
pub const INITIAL_BASE_FEE = 225_000_000_000;
pub const GRANITE_MIN = 500_000_000_000;
pub const Window = [10]u64;

pub fn roll(parent: Window, used: u64, atomic: u64, elapsed: u64) Window {
    var result: Window = @splat(0);
    if (elapsed >= 10) return result;
    const offset: usize = @intCast(elapsed);
    @memcpy(result[0 .. 10 - offset], parent[offset..]);
    result[9 - offset] +|= used +| atomic;
    return result;
}

pub fn windowPrice(parent: u256, window: Window, elapsed: u64) u256 {
    const target = 15_000_000;
    var gas: u64 = 0;
    for (window) |value| gas +|= value;
    if (gas == target) return parent;
    const diff = if (gas > target) gas - target else target - gas;
    const delta = @max(1, @as(u384, parent) * diff / target / 36);
    const next = if (gas > target) parent + delta else parent -| delta * @max(1, elapsed / 10);
    return @intCast(std.math.clamp(next, 25_000_000_000, std.math.maxInt(u256)));
}

pub fn capacity(fork: Fork, state: State) !u64 {
    if (fork.active(.Helicon)) return @min(state.maxRate(), std.math.maxInt(u64) / 30) * 10;
    if (fork.active(.Granite)) return state.maxRate() *| 4;
    if (fork.active(.Fortuna)) return state.maxCapacity();
    return if (fork.active(.Cortina)) 15_000_000 else 8_000_000;
}

pub fn minimum(exponent: u64) u64 {
    return acp.fakeExponential(1, exponent, 415_828_534_307_635_077);
}
pub fn toward(current: u64, desired: u64) u64 {
    const step = @divFloor(288_230_376_151_711_744, 3600);
    return std.math.clamp(desired, current -| step, current +| step);
}
pub fn initialExponent() u64 {
    var low: u64 = 0;
    var high: u64 = std.math.maxInt(u64) - 37;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (minimum(mid) < GRANITE_MIN) low = mid + 1 else high = mid;
    }
    return low;
}

/// Helicon consumes excess and target from the settled gas-time state.
pub fn price(fork: Fork, state: State, exponent: u64) !u64 {
    return switch (fork) {
        .Fortuna => state.gasPrice(),
        .Granite => acp.fakeExponential(GRANITE_MIN, state.excess, state.target() *| 87),
        .Helicon => @max(minimum(exponent), state.gasPrice()),
        else => error.RequiresWindow,
    };
}

test "Flare AP5 decay and dynamic fee transitions" {
    const zero: Window = @splat(0);
    try std.testing.expectEqual(37_000_000_000, windowPrice(36_000_000_000, roll(zero, 30_000_000, 0, 1), 1));
    try std.testing.expectEqual(34_000_000_000, windowPrice(36_000_000_000, zero, 20));
    try std.testing.expectEqual(1, try price(.Fortuna, .{}, 0));
    try std.testing.expectEqual(8_000_000, try capacity(.Granite, .{}));
    try std.testing.expectEqual(GRANITE_MIN, try price(.Granite, .{}, 0));
    const seed = initialExponent();
    try std.testing.expectEqual(GRANITE_MIN, try price(.Helicon, .{}, seed));
    try std.testing.expect(minimum(seed - 1) < GRANITE_MIN);
}
