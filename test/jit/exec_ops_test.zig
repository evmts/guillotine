const std = @import("std");
const jit = @import("jit");
const support = @import("support.zig").Support(jit);

const testing = std.testing;
const ExitCode = jit.ExitCode;
const Options = jit.Options;
const Frame = jit.Frame;

test "native arithmetic, comparison, and bitwise ops match u256 math" {
    var prng = std.Random.DefaultPrng.init(0x6A17);
    const random = prng.random();
    const edges = [_]u256{ 0, 1, 2, support.max_u256, support.max_u256 - 1, support.min_i256, support.min_i256 - 1, 1 << 64, (1 << 64) - 1, 1 << 128, (1 << 192) - 1 };
    for (0..400) |round| {
        var a = random.int(u256);
        var b = random.int(u256);
        if (round < edges.len * edges.len) {
            a = edges[round % edges.len];
            b = edges[round / edges.len];
        } else if (round % 3 == 0) {
            a >>= random.int(u8);
            b >>= random.int(u8);
        }
        const sa: i256 = @bitCast(a);
        const sb: i256 = @bitCast(b);
        try testing.expectEqual(a +% b, try support.evalOp(0x01, &.{ a, b }, .{}));
        try testing.expectEqual(a *% b, try support.evalOp(0x02, &.{ a, b }, .{}));
        try testing.expectEqual(a -% b, try support.evalOp(0x03, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a < b)), try support.evalOp(0x10, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a > b)), try support.evalOp(0x11, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(sa < sb)), try support.evalOp(0x12, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(sa > sb)), try support.evalOp(0x13, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a == b)), try support.evalOp(0x14, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a == a)), try support.evalOp(0x14, &.{ a, a }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a == 0)), try support.evalOp(0x15, &.{a}, .{}));
        try testing.expectEqual(a & b, try support.evalOp(0x16, &.{ a, b }, .{}));
        try testing.expectEqual(a | b, try support.evalOp(0x17, &.{ a, b }, .{}));
        try testing.expectEqual(a ^ b, try support.evalOp(0x18, &.{ a, b }, .{}));
        try testing.expectEqual(~a, try support.evalOp(0x19, &.{a}, .{}));
    }
}

test "helper-backed ops produce spec values" {
    const clz_on = Options{ .clz = true };
    try testing.expectEqual(@as(u256, 3), try support.evalOp(0x04, &.{ 10, 3 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x04, &.{ 10, 0 }, .{}));
    try testing.expectEqual(support.neg(3), try support.evalOp(0x05, &.{ support.neg(10), 3 }, .{}));
    try testing.expectEqual(support.min_i256, try support.evalOp(0x05, &.{ support.min_i256, support.max_u256 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x05, &.{ 7, 0 }, .{}));
    try testing.expectEqual(@as(u256, 1), try support.evalOp(0x06, &.{ 10, 3 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x06, &.{ 10, 0 }, .{}));
    try testing.expectEqual(support.neg(1), try support.evalOp(0x07, &.{ support.neg(10), 3 }, .{}));
    try testing.expectEqual(@as(u256, 1), try support.evalOp(0x07, &.{ 10, support.neg(3) }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x07, &.{ support.min_i256, support.max_u256 }, .{}));
    try testing.expectEqual(@as(u256, 7), try support.evalOp(0x08, &.{ support.max_u256, 2, 10 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x08, &.{ 5, 6, 0 }, .{}));
    try testing.expectEqual(@as(u256, 9), try support.evalOp(0x09, &.{ support.max_u256, support.max_u256, 12 }, .{}));
    try testing.expectEqual(@as(u256, 1) << 255, try support.evalOp(0x0A, &.{ 2, 255 }, .{}));
    try testing.expectEqual(@as(u256, 1), try support.evalOp(0x0A, &.{ 3, 0 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x0A, &.{ 2, 256 }, .{}));
    try testing.expectEqual(support.max_u256, try support.evalOp(0x0B, &.{ 0, 0xFF }, .{}));
    try testing.expectEqual(@as(u256, 0x7F), try support.evalOp(0x0B, &.{ 0, 0x7F }, .{}));
    try testing.expectEqual(@as(u256, 0x12FF), try support.evalOp(0x0B, &.{ 31, 0x12FF }, .{}));
    try testing.expectEqual(@as(u256, 0x34), try support.evalOp(0x1A, &.{ 31, 0x1234 }, .{}));
    try testing.expectEqual(@as(u256, 0x12), try support.evalOp(0x1A, &.{ 30, 0x1234 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x1A, &.{ 32, support.max_u256 }, .{}));
    try testing.expectEqual(@as(u256, 16), try support.evalOp(0x1B, &.{ 4, 1 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x1B, &.{ 256, 1 }, .{}));
    try testing.expectEqual(@as(u256, 16), try support.evalOp(0x1C, &.{ 4, 256 }, .{}));
    try testing.expectEqual(support.max_u256, try support.evalOp(0x1D, &.{ 4, support.neg(16) }, .{}));
    try testing.expectEqual(support.max_u256, try support.evalOp(0x1D, &.{ 300, support.min_i256 }, .{}));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x1D, &.{ 300, 5 }, .{}));
    try testing.expectEqual(@as(u256, 255), try support.evalOp(0x1E, &.{1}, clz_on));
    try testing.expectEqual(@as(u256, 256), try support.evalOp(0x1E, &.{0}, clz_on));
    try testing.expectEqual(@as(u256, 0), try support.evalOp(0x1E, &.{support.max_u256}, clz_on));
    const empty_hash: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    try testing.expectEqual(empty_hash, try support.evalOp(0x20, &.{ 0, 0 }, .{}));
}

test "static gas is exact" {
    const allocator = testing.allocator;
    // PUSH1 1 PUSH1 2 ADD STOP: 3 + 3 + 3
    var out = try support.expectSame(allocator, &.{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 }, 100, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(@as(i64, 91), out.gas);
    try testing.expectEqualSlices(u256, &.{3}, out.stack);
}

test "GAS reads exact remaining gas mid-block" {
    const allocator = testing.allocator;
    // PUSH1 1 POP GAS PUSH1 1 ADD STOP: GAS sees 100 - 3 - 2 - 2 = 93
    var out = try support.expectSame(allocator, &.{ 0x60, 0x01, 0x50, 0x5A, 0x60, 0x01, 0x01, 0x00 }, 100, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqualSlices(u256, &.{94}, out.stack);
    try testing.expectEqual(@as(i64, 87), out.gas);
}

test "EXP charges dynamic gas" {
    const allocator = testing.allocator;
    // PUSH2 0x0100 PUSH1 2 EXP STOP: 3 + 3 + 10 + 50*2
    var out = try support.expectSame(allocator, &.{ 0x61, 0x01, 0x00, 0x60, 0x02, 0x0A, 0x00 }, 1000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqualSlices(u256, &.{0}, out.stack);
    try testing.expectEqual(@as(i64, 1000 - 116), out.gas);
}

test "PUSH0, PUSH sizes, truncated PUSH, PC, DUP16, SWAP16" {
    const allocator = testing.allocator;
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    for (1..17) |v| try code.appendSlice(allocator, &.{ 0x60, @intCast(v) }); // 16 items, top = 16
    try code.appendSlice(allocator, &.{ 0x60, 0x63, 0x9F, 0x8F, 0x5F, 0x58 }); // PUSH1 99 SWAP16 DUP16 PUSH0 PC
    try code.appendSlice(allocator, &.{ 0x67, 1, 2, 3, 4, 5, 6, 7, 8 }); // PUSH8
    try code.appendSlice(allocator, &.{ 0x6B, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }); // PUSH12
    try code.appendSlice(allocator, &.{ 0x7F, 0xAB, 0xCD }); // truncated PUSH32
    var out = try support.expectSame(allocator, code.items, 10_000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, out.code);
    try testing.expectEqual(@as(u256, 0xABCD) << 240, out.stack[0]);
    try testing.expectEqual(@as(u256, 0x0102030405060708090A0B0C), out.stack[1]);
    try testing.expectEqual(@as(u256, 0x0102030405060708), out.stack[2]);
    try testing.expectEqual(@as(u256, 37), out.stack[3]); // PC
    try testing.expectEqual(@as(u256, 0), out.stack[4]); // PUSH0
    try testing.expectEqual(@as(u256, 2), out.stack[5]); // DUP16 copy of the 16th item
    try testing.expectEqual(@as(u256, 1), out.stack[6]); // SWAP16 moved the bottom 1 up
    try testing.expectEqual(@as(u256, 16), out.stack[7]);
    try testing.expectEqual(@as(u256, 99), out.stack[22]); // SWAP16 moved 99 down
    try testing.expectEqual(@as(usize, 23), out.stack.len);
}

test "memory ops, MSIZE, MCOPY, MSTORE8, RETURN and REVERT output" {
    const allocator = testing.allocator;
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    try a.push(0x1122334455);
    try a.push(0);
    try a.op(&.{0x52}); // MSTORE at 0
    try a.push(0xEE);
    try a.push(40);
    try a.op(&.{0x53}); // MSTORE8 at 40
    try a.push(64);
    try a.push(0);
    try a.push(64);
    try a.op(&.{0x5E}); // MCOPY dest 64 src 0 size 64
    try a.push(64);
    try a.op(&.{ 0x51, 0x59 }); // MLOAD 64, MSIZE
    try a.push(128);
    try a.push(0);
    try a.op(&.{0xF3}); // RETURN 0..128
    var out = try support.expectSame(allocator, try a.finish(), 100_000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.return_ok, out.code);
    try testing.expectEqualSlices(u256, &.{ 128, 0x1122334455 }, out.stack);
    try testing.expectEqual(@as(usize, 128), out.output.len);
    try testing.expectEqual(@as(u8, 0xEE), out.output[104]);
    try testing.expectEqual(@as(u8, 0x55), out.output[95]);

    // PUSH1 7 PUSH1 0 MSTORE PUSH1 32 PUSH1 0 REVERT
    var rev = try support.expectSame(allocator, &.{ 0x60, 0x07, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xFD }, 1000, &.{}, .{});
    defer rev.deinit(allocator);
    try testing.expectEqual(ExitCode.revert, rev.code);
    try testing.expectEqual(@as(u8, 7), rev.output[31]);
    // 3+3+3 static, 3 memory, 3+3 static, 0 return
    try testing.expectEqual(@as(i64, 1000 - 18), rev.gas);
}

test "CALLDATALOAD and CALLDATASIZE" {
    const allocator = testing.allocator;
    const calldata = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x01 };
    // A large offset, including all high limbs set, reads a zero word.
    var out = try support.expectSame(allocator, &.{ 0x36, 0x60, 0x01, 0x35, 0x60, 0xC8, 0x35, 0x5f, 0x19, 0x35, 0x00 }, 1000, &calldata, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(@as(u256, 0), out.stack[0]);
    try testing.expectEqual(@as(u256, 0), out.stack[1]);
    try testing.expectEqual(@as(u256, 0xADBEEF01) << 224, out.stack[2]);
    try testing.expectEqual(@as(u256, 5), out.stack[3]);
}

test "Fibonacci(32) with static jumps" {
    const allocator = testing.allocator;
    const code = [_]u8{
        0x60, 0x00, 0x60, 0x01, 0x60, 0x20, // a=0 b=1 n=32
        0x5B, 0x80, 0x15, 0x60, 0x18, 0x57, // loop: DUP1 ISZERO PUSH1 end JUMPI
        0x60, 0x01, 0x90, 0x03, // n - 1
        0x91, 0x81, 0x01, 0x90, 0x91, // (a, b) = (b, a + b)
        0x60, 0x06, 0x56, // PUSH1 loop JUMP
        0x5B, 0x50, 0x50, // end: POP POP
        0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3, // return a
    };
    var out = try support.expectSame(allocator, &code, 1_000_000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.return_ok, out.code);
    try testing.expectEqual(@as(u256, 2178309), std.mem.readInt(u256, out.output[0..32], .big));
    // setup 9, 32 loop iterations of 55, exit check 20, POPs 5, MSTORE+RETURN 15
    try testing.expectEqual(@as(i64, 1_000_000 - (9 + 32 * 55 + 20 + 5 + 15)), out.gas);
}

test "Factorial(20) and Factorial(60) mod 2^256" {
    const allocator = testing.allocator;
    for ([_]u8{ 20, 60 }) |n| {
        const code = [_]u8{
            0x60, 0x01, 0x60, n, // acc=1, n
            0x5B, 0x80, 0x15, 0x60, 0x15, 0x57, // loop: DUP1 ISZERO PUSH1 end JUMPI
            0x80, 0x91, 0x02, 0x90, // acc *= n
            0x60, 0x01, 0x90, 0x03, // n - 1
            0x60, 0x04, 0x56, // PUSH1 loop JUMP
            0x5B, 0x50, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3, // Discard n and return the accumulator.
        };
        var out = try support.expectSame(allocator, &code, 1_000_000, &.{}, .{});
        defer out.deinit(allocator);
        var want: u256 = 1;
        for (1..@as(usize, n) + 1) |k| want *%= k;
        try testing.expectEqual(want, std.mem.readInt(u256, out.output[0..32], .big));
    }
}

test "bubble sort in memory" {
    const allocator = testing.allocator;
    const n = 16;
    var values: [n]u256 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    for (&values) |*v| v.* = prng.random().int(u256) >> prng.random().int(u8);

    const outer = 0;
    const inner = 1;
    const inner_done = 2;
    const noswap = 3;
    const next = 4;
    const done = 5;
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    for (values, 0..) |v, i| {
        try a.push(v);
        try a.push(i * 32);
        try a.op(&.{0x52});
    }
    try a.push(n - 1);
    try a.mark(outer); // [i]
    try a.op(&.{ 0x80, 0x15 });
    try a.pushLabel(done);
    try a.op(&.{0x57});
    try a.push(0);
    try a.mark(inner); // [j, i]
    try a.op(&.{ 0x81, 0x81, 0x10, 0x15 }); // !(j < i)
    try a.pushLabel(inner_done);
    try a.op(&.{0x57});
    try a.op(&.{0x80});
    try a.push(32);
    try a.op(&.{ 0x02, 0x80, 0x51, 0x81 }); // off=j*32, x=m[off]
    try a.push(32);
    try a.op(&.{ 0x01, 0x51, 0x81, 0x81, 0x10, 0x15 }); // y=m[off+32], !(y < x)
    try a.pushLabel(noswap);
    try a.op(&.{0x57});
    try a.op(&.{ 0x82, 0x52, 0x81 }); // m[off] = y
    try a.push(32);
    try a.op(&.{ 0x01, 0x52, 0x50 }); // m[off+32] = x, POP off
    try a.pushLabel(next);
    try a.op(&.{0x56});
    try a.mark(noswap);
    try a.op(&.{ 0x50, 0x50, 0x50 });
    try a.mark(next);
    try a.push(1);
    try a.op(&.{0x01});
    try a.pushLabel(inner);
    try a.op(&.{0x56});
    try a.mark(inner_done);
    try a.op(&.{0x50});
    try a.push(1);
    try a.op(&.{ 0x90, 0x03 });
    try a.pushLabel(outer);
    try a.op(&.{0x56});
    try a.mark(done);
    try a.op(&.{0x50});
    try a.push(n * 32);
    try a.push(0);
    try a.op(&.{0xF3});

    var out = try support.expectSame(allocator, try a.finish(), 10_000_000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.return_ok, out.code);
    std.mem.sort(u256, &values, {}, std.sort.asc(u256));
    for (values, 0..) |v, i| {
        try testing.expectEqual(v, std.mem.readInt(u256, out.output[i * 32 ..][0..32], .big));
    }
}
