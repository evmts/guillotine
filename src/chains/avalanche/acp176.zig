//! Integer port of AvalancheGo df4a8e531761 vms/evm/acp176 and vms/components/gas.
const std = @import("std");
const max = std.math.maxInt(u64);

test "Avalanche ACP-176 upstream current_target and saturation" {
    var state = State{ .target_excess = 13_605_152, .excess = 2_704_386_192 };
    try std.testing.expectEqual(1_500_000, state.target());
    try std.testing.expectEqual(1_000_000_002, state.gasPrice());
    state.advanceMilliseconds(500);
    try std.testing.expectEqual(1_500_000, state.capacity);
    try std.testing.expectEqual(2_703_636_192, state.excess);
    try std.testing.expectError(error.InsufficientCapacity, state.consume(1_500_000, 1));
    try std.testing.expectEqual(1_500_000, state.capacity);
    try std.testing.expectEqual(max, fakeExponential(1, max, 1));
    try std.testing.expectEqualDeep(state, try State.parse(&state.bytes()));
}

test "Avalanche ACP-176 bounded vote rescales excess and clamps capacity" {
    var s = State{ .capacity = 10_000_000, .excess = 1_000_000 };
    s.updateTargetExcess(max);
    try std.testing.expectEqual(32768, s.target_excess);
    try std.testing.expectEqual(1_000_977, s.excess);
    s.advanceSeconds(max);
    try std.testing.expectEqual(10_009_770, s.capacity);
    s.updateTargetExcess(0);
    try std.testing.expectEqual(10_000_000, s.capacity);
    try std.testing.expectEqual(0, s.excess);
}

/// Positive denominator on both protocol paths. The saturation threshold bounds
/// each term before multiplication to < 2^128, so 192 product bits suffice.
pub fn fakeExponential(factor: u64, numerator: u64, denominator: u64) u64 {
    if (denominator == 0) return max;
    var term: u256 = @as(u256, factor) * denominator;
    var sum: u256 = 0;
    var i: u256 = 1;
    while (term != 0) : (i += 1) {
        sum += term;
        if (sum >= @as(u256, max) * denominator) return max;
        term = term * numerator / denominator / i;
    }
    return @intCast(sum / denominator);
}

pub const State = struct {
    capacity: u64 = 0,
    excess: u64 = 0,
    target_excess: u64 = 0,

    pub fn parse(extra: []const u8) !State {
        if (extra.len < 24) return error.ShortFeeState;
        return .{
            .capacity = std.mem.readInt(u64, extra[0..8], .big),
            .excess = std.mem.readInt(u64, extra[8..16], .big),
            .target_excess = std.mem.readInt(u64, extra[16..24], .big),
        };
    }
    pub fn bytes(s: State) [24]u8 {
        var out: [24]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], s.capacity, .big);
        std.mem.writeInt(u64, out[8..16], s.excess, .big);
        std.mem.writeInt(u64, out[16..24], s.target_excess, .big);
        return out;
    }
    pub fn target(s: State) u64 {
        return fakeExponential(1_000_000, s.target_excess, 1 << 25);
    }
    pub fn maxRate(s: State) u64 {
        return s.target() *| 2;
    }
    pub fn maxCapacity(s: State) u64 {
        return s.maxRate() *| 5;
    }
    pub fn gasPrice(s: State) u64 {
        return fakeExponential(1, s.excess, s.target() *| 87);
    }
    pub fn advanceSeconds(s: *State, seconds: u64) void {
        s.advance(seconds, s.target());
    }
    pub fn advanceMilliseconds(s: *State, ms: u64) void {
        s.advance(ms, s.target() / 1000);
    }
    fn advance(s: *State, elapsed: u64, rate: u64) void {
        s.capacity = @min(s.maxCapacity(), s.capacity +| (rate *| 2 *| elapsed));
        s.excess -|= rate *| elapsed;
    }
    pub fn consume(s: *State, used: u64, atomic: u64) !void {
        if (used > s.capacity or atomic > s.capacity - used) return error.InsufficientCapacity;
        s.capacity -= used + atomic;
        s.excess +|= used + atomic;
    }
    pub fn updateTargetExcess(s: *State, desired: u64) void {
        const old = s.target();
        s.target_excess = std.math.clamp(desired, s.target_excess -| 32768, s.target_excess +| 32768);
        const next = s.target();
        s.excess = @intCast(@min(max, @as(u128, s.excess) * next / old));
        s.capacity = @min(s.capacity, next *| 10);
    }
};

pub fn desiredTargetExcess(rate: u64) u64 {
    var low: u64 = 0;
    var high: u64 = 1_024_950_627;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if ((State{ .target_excess = mid }).target() < rate) low = mid + 1 else high = mid;
    }
    return low;
}

const Network = @import("hardforks.zig").Network;
pub const Parent = struct { number: u64, time_ms: u64, extra: []const u8 };

/// As in Coreth customheader/dynamic_fee_state.go, the first Fortuna block
/// starts empty. Granite truncates the target to gas/ms before multiplication.
pub fn beforeBlock(net: Network, parent: Parent, time_ms: u64) !State {
    if (time_ms < parent.time_ms) return error.InvalidTimestamp;
    const fork = net.forkAt(time_ms / 1000);
    if (!fork.active(.Fortuna)) return error.BeforeFortuna;
    var state = if (parent.number != 0 and net.forkAt(parent.time_ms / 1000).active(.Fortuna))
        try State.parse(parent.extra)
    else
        State{};
    if (fork.active(.Granite)) {
        state.advanceMilliseconds(time_ms - parent.time_ms);
    } else {
        state.advanceSeconds(time_ms / 1000 - parent.time_ms / 1000);
    }
    return state;
}

/// The header exposes maximum capacity. Actual consumption is bounded by
/// available capacity, including atomic gas, before applying the proposer vote.
pub fn afterBlock(initial: State, limit: u64, price: u64, used: u64, atomic: u64, desired: ?u64) !State {
    if (limit != initial.maxCapacity()) return error.InvalidGasLimit;
    if (price != initial.gasPrice()) return error.InvalidBaseFee;
    var state = initial;
    try state.consume(used, atomic);
    if (desired) |vote| state.updateTargetExcess(vote);
    return state;
}

test "Avalanche first Fortuna header and subsecond Granite block" {
    const t = Network.mainnet.activation(.Fortuna) * 1000;
    const s = try beforeBlock(.mainnet, .{ .number = 1, .time_ms = t - 1000, .extra = &.{} }, t);
    try std.testing.expectEqual(2_000_000, s.capacity);
    try std.testing.expectError(error.InvalidGasLimit, afterBlock(s, s.capacity, 1, 1, 0, null));
    const next = try afterBlock(s, 10_000_000, 1, 1_000_000, 500_000, 32768);
    const g = Network.mainnet.activation(.Granite) * 1000;
    const advanced = try beforeBlock(.mainnet, .{ .number = 2, .time_ms = g, .extra = &next.bytes() }, g + 123);
    try std.testing.expectEqual(746_000, advanced.capacity);
    try std.testing.expectEqual(next.excess - 123000, advanced.excess);
    try std.testing.expectEqual(13_605_152, desiredTargetExcess(1_500_000));
}
