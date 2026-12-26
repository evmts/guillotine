//! Follows the function selector through the dispatcher of a contract, so that the graph holds only the
//! functions that are wanted.
//!
//! A set of calls is a u128: bit i stands for calls of `selectors[i]`, the last bit for calls with
//! fewer than four bytes of calldata.
const std = @import("std");
const opcode = @import("op.zig");
const eval = @import("eval.zig");
const Abs = @import("flow.zig").Abs;

const Op = opcode.Op;

const short_bit: u128 = 1 << 127;

/// All calls that are compiled.
pub fn all(selectors: []const u32) u128 {
    if (selectors.len == 0) return ~@as(u128, 0);
    return short_bit | every(selectors);
}

fn every(selectors: []const u32) u128 {
    return (@as(u128, 1) << @intCast(selectors.len)) - 1;
}

/// What the result of an opcode says about the selector.
pub fn follow(selectors: []const u32, op: Op, a: Abs, b: Abs) Abs {
    const word: u256 = 1 << 224;
    switch (op) {
        .calldatasize => return .{ .kind = .size },
        .calldataload => if (a.kind == .constant and a.value == 0) return .{ .kind = .word0 },
        .shr => if (a.kind == .constant and a.value == 224 and b.kind == .word0) return .{ .kind = .selector },
        .div => if (a.kind == .word0 and b.kind == .constant and b.value == word) return .{ .kind = .selector },
        .@"and" => {
            const other = if (a.kind == .selector) b else a;
            const uses = a.kind == .selector or b.kind == .selector;
            if (uses and other.kind == .constant and other.value == 0xffff_ffff) return .{ .kind = .selector };
        },
        .iszero => switch (a.kind) {
            .truth => return .{ .kind = .truth, .value = a.value << 128 | a.value >> 128 },
            .size => return sized(selectors, .eq, 0),
            else => {},
        },
        .lt, .gt, .eq => {
            if (a.kind == .size and b.kind == .constant) return sized(selectors, op, b.value);
            if (a.kind == .selector and b.kind == .constant) return compared(selectors, op, b.value);
            if (b.kind == .selector and a.kind == .constant) {
                const flipped: Op = switch (op) {
                    .lt => .gt,
                    .gt => .lt,
                    else => .eq,
                };
                return compared(selectors, flipped, a.value);
            }
        },
        else => {},
    }
    return .{};
}

/// Comparison of the selector with a constant, per selector.
fn compared(selectors: []const u32, op: Op, value: u256) Abs {
    var yes: u128 = short_bit;
    var no: u128 = short_bit;
    for (selectors, 0..) |selector, i| {
        const bit = @as(u128, 1) << @intCast(i);
        if (eval.apply(op, selector, value, 0).? != 0) yes |= bit else no |= bit;
    }
    return .{ .kind = .truth, .value = @as(u256, no) << 128 | yes };
}

/// Comparison of the calldata size with a constant. Calls with a selector have four bytes or more.
fn sized(selectors: []const u32, op: Op, value: u256) Abs {
    var yes: u128 = 0;
    var no: u128 = 0;
    for (0..4) |size| {
        if (eval.apply(op, size, value, 0).? != 0) yes |= short_bit else no |= short_bit;
    }
    const never = switch (op) {
        .lt => value <= 4,
        .eq => value < 4,
        else => false,
    };
    const always = op == .gt and value < 4;
    if (!never) yes |= every(selectors);
    if (!always) no |= every(selectors);
    return .{ .kind = .truth, .value = @as(u256, no) << 128 | yes };
}
