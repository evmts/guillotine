//! Arithmetic, comparison and bitwise opcodes: operand order, results against Zig integers, gas.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");

const max: u256 = std.math.maxInt(u256);
const sign: u256 = 1 << 255;
const edges = [_]u256{
    0,       1,        2,        7,    31,       32,      255, 256,                                                                   1 << 32, (1 << 64) - 1,
    1 << 64, 1 << 128, sign - 1, sign, sign + 1, max - 1, max, 0xfedcba9876543210_0123456789abcdef_1122334455667788_99aabbccddeeff00,
};

const Op = struct { name: []const u8, gas: u64, run: *const fn (u256, u256) u256 };

fn signed(x: u256) i256 {
    return @bitCast(x);
}
fn flag(b: bool) u256 {
    return @intFromBool(b);
}
const ops = struct {
    fn add(a: u256, b: u256) u256 {
        return a +% b;
    }
    fn mul(a: u256, b: u256) u256 {
        return a *% b;
    }
    fn sub(a: u256, b: u256) u256 {
        return a -% b;
    }
    fn div(a: u256, b: u256) u256 {
        return if (b == 0) 0 else a / b;
    }
    fn sdiv(a: u256, b: u256) u256 {
        if (b == 0) return 0;
        const q = @abs(signed(a)) / @abs(signed(b));
        return if ((a ^ b) & sign != 0) 0 -% q else q;
    }
    fn mod(a: u256, b: u256) u256 {
        return if (b == 0) 0 else a % b;
    }
    fn smod(a: u256, b: u256) u256 {
        if (b == 0) return 0;
        const r = @abs(signed(a)) % @abs(signed(b));
        return if (a & sign != 0) 0 -% r else r;
    }
    fn signextend(a: u256, b: u256) u256 {
        if (a >= 31) return b;
        const shift: u8 = @intCast(248 - 8 * a);
        return @bitCast(signed(b << shift) >> shift);
    }
    fn lt(a: u256, b: u256) u256 {
        return flag(a < b);
    }
    fn gt(a: u256, b: u256) u256 {
        return flag(a > b);
    }
    fn slt(a: u256, b: u256) u256 {
        return flag(signed(a) < signed(b));
    }
    fn sgt(a: u256, b: u256) u256 {
        return flag(signed(a) > signed(b));
    }
    fn eq(a: u256, b: u256) u256 {
        return flag(a == b);
    }
    fn band(a: u256, b: u256) u256 {
        return a & b;
    }
    fn bor(a: u256, b: u256) u256 {
        return a | b;
    }
    fn xor(a: u256, b: u256) u256 {
        return a ^ b;
    }
    fn byte(a: u256, b: u256) u256 {
        return if (a > 31) 0 else (b >> @intCast(248 - 8 * a)) & 0xff;
    }
    fn shl(a: u256, b: u256) u256 {
        return if (a > 255) 0 else b << @intCast(a);
    }
    fn shr(a: u256, b: u256) u256 {
        return if (a > 255) 0 else b >> @intCast(a);
    }
    fn sar(a: u256, b: u256) u256 {
        return @bitCast(signed(b) >> @intCast(@min(a, 255)));
    }
};
const binary = [_]Op{
    .{ .name = "ADD", .gas = 3, .run = &ops.add },   .{ .name = "MUL", .gas = 5, .run = &ops.mul },
    .{ .name = "SUB", .gas = 3, .run = &ops.sub },   .{ .name = "DIV", .gas = 5, .run = &ops.div },
    .{ .name = "SDIV", .gas = 5, .run = &ops.sdiv }, .{ .name = "MOD", .gas = 5, .run = &ops.mod },
    .{ .name = "SMOD", .gas = 5, .run = &ops.smod }, .{ .name = "SIGNEXTEND", .gas = 5, .run = &ops.signextend },
    .{ .name = "LT", .gas = 3, .run = &ops.lt },     .{ .name = "GT", .gas = 3, .run = &ops.gt },
    .{ .name = "SLT", .gas = 3, .run = &ops.slt },   .{ .name = "SGT", .gas = 3, .run = &ops.sgt },
    .{ .name = "EQ", .gas = 3, .run = &ops.eq },     .{ .name = "AND", .gas = 3, .run = &ops.band },
    .{ .name = "OR", .gas = 3, .run = &ops.bor },    .{ .name = "XOR", .gas = 3, .run = &ops.xor },
    .{ .name = "BYTE", .gas = 3, .run = &ops.byte }, .{ .name = "SHL", .gas = 3, .run = &ops.shl },
    .{ .name = "SHR", .gas = 3, .run = &ops.shr },   .{ .name = "SAR", .gas = 3, .run = &ops.sar },
};

test "binary opcodes on every pair of edge values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var wants: std.ArrayList(c.Want) = .empty;
    for (binary) |op| for (edges) |a| for (edges) |b| try wants.append(arena, .{
        .code = try std.fmt.allocPrint(arena, "PUSH32 {d} PUSH32 {d} {s} RET", .{ b, a, op.name }),
        .word = op.run(a, b),
        .gas = 6 + op.gas + c.ret,
    });
    try c.checkWith(.osaka, &.{}, wants.items, .{ .caps = .{ .lanes = 1024 }, .reference = false });
}

test "binary opcodes against the CPU" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0x0b5e55ed);
    const r = prng.random();
    for (c.all_forks) |fork| {
        var wants: std.ArrayList(c.Want) = .empty;
        for (binary) |op| for (0..6) |_| {
            const a = gpu.fuzz.words.word(r);
            const b = gpu.fuzz.words.word(r);
            try wants.append(arena, .{
                .code = try std.fmt.allocPrint(arena, "{d} {d} {s} RET", .{ b, a, op.name }),
                .word = op.run(a, b),
            });
        };
        try c.check(fork, &.{}, wants.items);
    }
}

test "ISZERO, NOT and CLZ" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var wants: std.ArrayList(c.Want) = .empty;
    for (edges) |a| {
        try wants.append(arena, .{
            .code = try std.fmt.allocPrint(arena, "PUSH32 {d} ISZERO RET", .{a}),
            .word = flag(a == 0),
            .gas = 3 + 3 + c.ret,
        });
        try wants.append(arena, .{
            .code = try std.fmt.allocPrint(arena, "PUSH32 {d} NOT RET", .{a}),
            .word = ~a,
            .gas = 3 + 3 + c.ret,
        });
        try wants.append(arena, .{
            .code = try std.fmt.allocPrint(arena, "PUSH32 {d} CLZ RET", .{a}),
            .word = @clz(a),
            .gas = 3 + 5 + c.ret,
        });
    }
    try c.check(.osaka, &.{}, wants.items);
    const before = [_]c.Want{.{ .code = "1 CLZ RET", .status = .invalid_opcode }};
    try c.check(.cancun, &.{}, &before);
    try c.check(.prague, &.{}, &before);
}

test "ADDMOD and MULMOD" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const values = [_]u256{ 0, 1, 3, sign, max, max - 1, 0x123456789abcdef << 130 | 0x99 };
    var wants: std.ArrayList(c.Want) = .empty;
    for (values) |a| for (values) |b| for (values) |n| {
        const sum = if (n == 0) 0 else (@as(u512, a) + b) % n;
        const product = if (n == 0) 0 else @as(u512, a) * b % n;
        for ([_]struct { []const u8, u512 }{ .{ "ADDMOD", sum }, .{ "MULMOD", product } }) |op| {
            try wants.append(arena, .{
                .code = try std.fmt.allocPrint(arena, "PUSH32 {d} PUSH32 {d} PUSH32 {d} {s} RET", .{ n, b, a, op[0] }),
                .word = @intCast(op[1]),
                .gas = 9 + 8 + c.ret,
            });
        }
    };
    try c.check(.osaka, &.{}, wants.items);
}

fn power(base: u256, exponent: u256) u256 {
    var result: u256 = 1;
    var square = base;
    var left = exponent;
    while (left != 0) : (left >>= 1) {
        if (left & 1 != 0) result *%= square;
        square *%= square;
    }
    return result;
}

test "EXP costs 50 gas per byte of the exponent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exponents = [_]u256{ 0, 1, 2, 255, 256, 65535, 65536, 1 << 64, sign - 1, max };
    var wants: std.ArrayList(c.Want) = .empty;
    for ([_]u256{ 0, 1, 2, 3, 10, max, sign, 0xdeadbeef }) |base| for (exponents) |e| {
        const bytes = (256 - @as(u64, @clz(e)) + 7) / 8;
        try wants.append(arena, .{
            .code = try std.fmt.allocPrint(arena, "PUSH32 {d} PUSH32 {d} EXP RET", .{ e, base }),
            .word = power(base, e),
            .gas = 6 + 10 + 50 * bytes + c.ret,
        });
    };
    try c.check(.osaka, &.{}, wants.items);
}
