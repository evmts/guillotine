//! Unsigned intervals of 256-bit values.
const std = @import("std");
const eval = @import("eval.zig");
const Op = @import("op.zig").Op;

pub const max256: u256 = std.math.maxInt(u256);

pub const Range = struct {
    min: u256 = 0,
    max: u256 = max256,

    pub fn one(value: u256) Range {
        return .{ .min = value, .max = value };
    }

    /// Values below 2^n.
    pub fn below(n: u16) Range {
        return .{ .max = mask(n) };
    }

    /// The only value, or null.
    pub fn single(self: Range) ?u256 {
        return if (self.min == self.max) self.min else null;
    }

    /// Bits that are enough for every value.
    pub fn bits(self: Range) u16 {
        return eval.bits(self.max);
    }

    /// Values in both intervals. An empty result means dead code; it keeps min <= max.
    pub fn meet(self: Range, other: Range) Range {
        const min = @max(self.min, other.min);
        return .{ .min = min, .max = @max(min, @min(self.max, other.max)) };
    }

    /// The smallest interval that holds both.
    pub fn join(self: Range, other: Range) Range {
        return .{ .min = @min(self.min, other.min), .max = @max(self.max, other.max) };
    }

    pub fn positive(self: Range) bool {
        return self.max >> 255 == 0;
    }
};

/// 2^n - 1.
pub fn mask(n: u16) u256 {
    return if (n >= 256) max256 else (@as(u256, 1) << @intCast(n)) - 1;
}

/// Interval of the result of an opcode on operands from the given intervals.
pub fn of(op: Op, a: Range, b: Range, c: Range) Range {
    const bit: Range = .{ .max = 1 };
    return switch (op) {
        .add => add(a, b),
        .sub => if (a.min >= b.max) .{ .min = a.min - b.max, .max = a.max - b.min } else .{},
        .mul => product(a, b),
        .div => .{ .min = if (b.min == 0) 0 else a.min / b.max, .max = a.max / @max(b.min, 1) },
        .sdiv => if (a.positive() and b.positive()) of(.div, a, b, c) else .{},
        .mod => .{ .max = @min(a.max, b.max -| 1) },
        .smod => if (a.positive() and b.positive()) of(.mod, a, b, c) else .{},
        .addmod, .mulmod => .{ .max = c.max -| 1 },
        .exp => power(a, b),
        .signextend => extend(a, b),
        .lt, .gt, .slt, .sgt, .eq, .iszero => bit,
        .@"and" => .{ .max = @min(a.max, b.max) },
        .@"or" => .{ .min = @max(a.min, b.min), .max = mask(eval.bits(a.max | b.max)) },
        .xor => .{ .max = mask(eval.bits(a.max | b.max)) },
        .not => .{ .min = ~a.max, .max = ~a.min },
        .byte => .{ .max = 255 },
        .shl => shiftLeft(a, b),
        .shr => shiftRight(a, b),
        .sar => if (b.positive()) shiftRight(a, b) else .{},
        .clz => .{ .min = @clz(a.max), .max = @clz(a.min) },
        else => .{},
    };
}

fn add(a: Range, b: Range) Range {
    const low = @addWithOverflow(a.min, b.min);
    const high = @addWithOverflow(a.max, b.max);
    return if (low[1] == high[1]) .{ .min = low[0], .max = high[0] } else .{};
}

fn product(a: Range, b: Range) Range {
    const high = @mulWithOverflow(a.max, b.max);
    return if (high[1] == 0) .{ .min = a.min * b.min, .max = high[0] } else .{};
}

fn power(a: Range, b: Range) Range {
    if (b.max > 256) return .{};
    var high: u256 = 1;
    for (0..@intCast(b.max)) |_| {
        const next = @mulWithOverflow(high, @max(a.max, 1));
        if (next[1] != 0) return .{};
        high = next[0];
    }
    return .{ .max = high };
}

fn extend(a: Range, b: Range) Range {
    const k = a.single() orelse return .{};
    if (k > 30) return b;
    return if (b.bits() <= 8 * @as(u16, @intCast(k)) + 7) b else .{};
}

fn shiftLeft(a: Range, b: Range) Range {
    const n = a.single() orelse return .{};
    if (n > 255) return .one(0);
    const s: u8 = @intCast(n);
    if (b.bits() + @as(u16, s) > 256) return .{ .max = max256 << s };
    return .{ .min = b.min << s, .max = b.max << s };
}

fn shiftRight(a: Range, b: Range) Range {
    if (a.min > 255) return .one(0);
    const low = b.max >> @intCast(a.min);
    return .{ .min = if (a.max > 255) 0 else b.min >> @intCast(a.max), .max = low };
}

test "results stay inside the interval" {
    var prng = std.Random.DefaultPrng.init(0x72616e67);
    const random = prng.random();
    const ops = [_]Op{
        .add,    .sub,    .mul,   .div, .sdiv, .mod,  .smod, .addmod, .mulmod, .exp, .signextend, .lt, .slt, .eq,
        .iszero, .@"and", .@"or", .xor, .not,  .byte, .shl,  .shr,    .sar,    .clz,
    };
    for (0..200_000) |_| {
        const op = ops[random.uintLessThan(usize, ops.len)];
        var value: [3]u256 = undefined;
        var range: [3]Range = undefined;
        for (&value, &range) |*v, *r| {
            const small = random.uintLessThan(u16, 257);
            v.* = random.int(u256) & mask(small);
            const other = random.int(u256) & mask(random.uintLessThan(u16, 257));
            r.* = if (random.boolean()) .one(v.*) else .{ .min = @min(v.*, other), .max = @max(v.*, other) };
        }
        const result = eval.apply(op, value[0], value[1], value[2]).?;
        const got = of(op, range[0], range[1], range[2]);
        if (got.min <= result and result <= got.max) continue;
        std.debug.print("{t} {any} {any}\n", .{ op, value, range });
        return error.TestUnexpectedResult;
    }
}
