//! EVM arithmetic on constants. Operands are in stack order, first popped first.
const std = @import("std");
const Op = @import("op.zig").Op;

/// Result of an opcode without side effects; null for every other opcode.
pub fn apply(op: Op, a: u256, b: u256, c: u256) ?u256 {
    return switch (op) {
        .add => a +% b,
        .mul => a *% b,
        .sub => a -% b,
        .div => if (b == 0) 0 else a / b,
        .sdiv => sdiv(a, b),
        .mod => if (b == 0) 0 else a % b,
        .smod => smod(a, b),
        .addmod => if (c == 0) 0 else @intCast((@as(u512, a) + b) % c),
        .mulmod => if (c == 0) 0 else @intCast((@as(u512, a) * b) % c),
        .exp => power(a, b),
        .signextend => signextend(a, b),
        .lt => @intFromBool(a < b),
        .gt => @intFromBool(a > b),
        .slt => @intFromBool(signed(a) < signed(b)),
        .sgt => @intFromBool(signed(a) > signed(b)),
        .eq => @intFromBool(a == b),
        .iszero => @intFromBool(a == 0),
        .@"and" => a & b,
        .@"or" => a | b,
        .xor => a ^ b,
        .not => ~a,
        .byte => if (a > 31) 0 else (b >> @intCast(248 - 8 * a)) & 0xff,
        .shl => if (a > 255) 0 else b << @intCast(a),
        .shr => if (a > 255) 0 else b >> @intCast(a),
        .sar => @bitCast(signed(b) >> @intCast(@min(a, 255))),
        .clz => @clz(a),
        else => null,
    };
}

pub fn signed(x: u256) i256 {
    return @bitCast(x);
}

/// Bit length, 0 for zero.
pub fn bits(x: u256) u16 {
    return 256 - @as(u16, @clz(x));
}

/// Number of trailing one bits when `x` is 2^n - 1.
pub fn maskBits(x: u256) ?u16 {
    return if (x & (x +% 1) == 0) bits(x) else null;
}

/// Exponent when `x` is a power of two.
pub fn log2(x: u256) ?u16 {
    return if (x != 0 and x & (x - 1) == 0) @ctz(x) else null;
}

fn power(base: u256, exponent: u256) u256 {
    var r: u256 = 1;
    var b = base;
    var e = exponent;
    while (e != 0) : (e >>= 1) {
        if (e & 1 == 1) r *%= b;
        b *%= b;
    }
    return r;
}

fn sdiv(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    if (signed(b) == -1) return 0 -% a;
    return @bitCast(@divTrunc(signed(a), signed(b)));
}

fn smod(a: u256, b: u256) u256 {
    if (b == 0 or signed(b) == -1) return 0;
    const m = @abs(signed(a)) % @abs(signed(b));
    return if (signed(a) < 0) 0 -% m else m;
}

fn signextend(index: u256, x: u256) u256 {
    if (index > 30) return x;
    const pad: u8 = @intCast(248 - 8 * index);
    return @bitCast(signed(x << pad) >> pad);
}

test "constant arithmetic at the edges" {
    const expectEqual = std.testing.expectEqual;
    const max = std.math.maxInt(u256);
    const low = @as(u256, 1) << 255;
    try expectEqual(low, apply(.sdiv, low, max, 0).?);
    try expectEqual(@as(u256, 0), apply(.smod, low, max, 0).?);
    try expectEqual(max, apply(.smod, max - 3, 3, 0).?);
    try expectEqual(max, apply(.sar, 1000, low, 0).?);
    try expectEqual(@as(u256, 0), apply(.shl, 256, 1, 0).?);
    try expectEqual(max - 0x7f, apply(.signextend, 0, 0x180, 0).?);
    try expectEqual(@as(u256, 0x180), apply(.signextend, 31, 0x180, 0).?);
    try expectEqual(@as(u256, 1), apply(.addmod, max, max, max - 1).? -% 1);
    try expectEqual(@as(u256, 0xab), apply(.byte, 31, 0x12ab, 0).?);
    try expectEqual(@as(u256, 256), apply(.clz, 0, 0, 0).?);
    try expectEqual(@as(?u256, null), apply(.sload, 0, 0, 0));
    try expectEqual(@as(?u16, 8), maskBits(255));
    try expectEqual(@as(?u16, null), maskBits(254));
    try expectEqual(@as(?u16, 256), maskBits(max));
    try expectEqual(@as(?u16, 0), log2(1));
    try expectEqual(@as(?u16, null), log2(0));
}
