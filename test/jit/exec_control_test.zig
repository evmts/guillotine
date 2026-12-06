const std = @import("std");
const jit = @import("jit");
const support = @import("support.zig").Support(jit);
const call_programs = @import("call_programs.zig");

const testing = std.testing;
const ExitCode = jit.ExitCode;
const Options = jit.Options;
const Frame = jit.Frame;

test "dynamic JUMP and JUMPI" {
    const allocator = testing.allocator;
    // 0: PUSH1 3 PUSH1 5 ADD JUMP(8) INVALID INVALID
    // 8: JUMPDEST PUSH1 1 PUSH1 17 DUP1 POP JUMPI(taken) INVALID
    // 17: JUMPDEST PUSH1 0 PUSH1 28 DUP1 POP JUMPI(not taken) PUSH1 42 STOP
    // 28: JUMPDEST
    const code = [_]u8{ 0x60, 0x03, 0x60, 0x05, 0x01, 0x56, 0xFE, 0xFE, 0x5B, 0x60, 0x01, 0x60, 0x11, 0x80, 0x50, 0x57, 0xFE, 0x5B, 0x60, 0x00, 0x60, 0x1C, 0x80, 0x50, 0x57, 0x60, 0x2A, 0x00, 0x5B };
    var out = try support.expectSame(allocator, &code, 1000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, out.code);
    try testing.expectEqualSlices(u256, &.{42}, out.stack);
}

test "invalid jumps: non-JUMPDEST, push data, out of range, huge" {
    const allocator = testing.allocator;
    const cases = [_][]const u8{
        &.{ 0x60, 0x02, 0x56, 0x00 }, // static to STOP
        &.{ 0x60, 0x02, 0x80, 0x50, 0x56, 0x00 }, // dynamic to PUSH1 operand
        &.{ 0x60, 0x5B, 0x60, 0x01, 0x80, 0x50, 0x56 }, // into push data that reads 0x5B
        &.{ 0x61, 0x10, 0x00, 0x80, 0x50, 0x56, 0x5B }, // past the end
        &.{ 0x7F, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x26, 0x80, 0x50, 0x56, 0x5B }, // high limbs set
        &.{ 0x60, 0x01, 0x60, 0x09, 0x80, 0x50, 0x57, 0x00, 0x00, 0x00 }, // JUMPI taken to STOP
        &.{ 0x60, 0x01, 0x60, 0x06, 0x57, 0x00, 0x00 }, // static JUMPI taken, invalid target
    };
    for (cases) |code| {
        var out = try support.expectSame(allocator, code, 1000, &.{}, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.invalid_jump, out.code);
        try testing.expectEqual(@as(i64, 0), out.gas);
    }
    // JUMPI with a zero condition ignores an invalid target.
    var ok = try support.expectSame(allocator, &.{ 0x60, 0x00, 0x60, 0x63, 0x57, 0x60, 0x09, 0x00 }, 1000, &.{}, .{});
    defer ok.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, ok.code);
    try testing.expectEqualSlices(u256, &.{9}, ok.stack);

    // The dynamic path must also ignore all 256 destination bits.
    var dynamic = try support.expectSame(allocator, &.{ 0x5f, 0x5f, 0x19, 0x57, 0x60, 9, 0 }, 1000, &.{}, .{});
    defer dynamic.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, dynamic.code);
    try testing.expectEqualSlices(u256, &.{9}, dynamic.stack);
}

test "out of gas, stack underflow, stack overflow, invalid opcode" {
    const allocator = testing.allocator;
    const fib = [_]u8{ 0x60, 0x00, 0x60, 0x01, 0x60, 0x20, 0x5B, 0x80, 0x15, 0x60, 0x18, 0x57, 0x60, 0x01, 0x90, 0x03, 0x91, 0x81, 0x01, 0x90, 0x91, 0x60, 0x06, 0x56, 0x5B, 0x50, 0x50, 0x00 };
    var oog = try support.expectSame(allocator, &fib, 500, &.{}, .{});
    defer oog.deinit(allocator);
    try testing.expectEqual(ExitCode.out_of_gas, oog.code);
    try testing.expectEqual(@as(i64, 0), oog.gas);

    // Exactly enough gas succeeds; one less fails.
    var exact = try support.expectSame(allocator, &.{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 }, 9, &.{}, .{});
    defer exact.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, exact.code);
    var short = try support.expectSame(allocator, &.{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 }, 8, &.{}, .{});
    defer short.deinit(allocator);
    try testing.expectEqual(ExitCode.out_of_gas, short.code);

    var under = try support.expectSame(allocator, &.{ 0x60, 0x01, 0x01, 0x00 }, 1000, &.{}, .{});
    defer under.deinit(allocator);
    try testing.expectEqual(ExitCode.stack_underflow, under.code);

    // JUMPDEST PUSH1 1 PUSH1 0 JUMP: grows until the 1025th push.
    var over = try support.expectSame(allocator, &.{ 0x5B, 0x60, 0x01, 0x60, 0x00, 0x56 }, 1_000_000, &.{}, .{});
    defer over.deinit(allocator);
    try testing.expectEqual(ExitCode.stack_overflow, over.code);

    var invalid = try support.expectSame(allocator, &.{ 0x60, 0x01, 0xFE }, 1000, &.{}, .{});
    defer invalid.deinit(allocator);
    try testing.expectEqual(ExitCode.invalid_opcode, invalid.code);

    // Memory expansion out of gas inside a helper.
    var mem_oog = try support.expectSame(allocator, &.{ 0x60, 0x01, 0x63, 0x10, 0, 0, 0, 0x52, 0x00 }, 100_000, &.{}, .{});
    defer mem_oog.deinit(allocator);
    try testing.expectEqual(ExitCode.out_of_gas, mem_oog.code);

    // Disabled PUSH0 is an undefined opcode.
    var no_push0 = try support.expectSame(allocator, &.{ 0x60, 0x01, 0x00 }, 1000, &.{}, .{ .push0 = false });
    defer no_push0.deinit(allocator);
    var p0 = try support.runJit(allocator, &.{0x5F}, 1000, &.{}, .{ .push0 = false });
    defer p0.deinit(allocator);
    try testing.expectEqual(ExitCode.invalid_opcode, p0.code);
}

test "MCOPY leaves memory unchanged when combined expansion exceeds gas" {
    const allocator = testing.allocator;
    // After static and copy gas, exactly one word of expansion is affordable.
    // The source range needs two words, so neither range may expand memory.
    var out = try support.runJit(allocator, &.{ 0x60, 1, 0x60, 32, 0x5f, 0x5e }, 17, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.out_of_gas, out.code);
    try testing.expectEqual(@as(usize, 0), out.memory.len);
}

test "ineligible code assembles to null" {
    const allocator = testing.allocator;
    try testing.expect((try jit.assemble(allocator, &.{}, .{})) == null);
    try testing.expect((try jit.assemble(allocator, &.{ 0x60, 0x00, 0x54, 0x00 }, .{})) == null); // SLOAD
    try testing.expect((try jit.assemble(allocator, &.{ 0x60, 0x00, 0xF1 }, .{})) == null); // CALL
    try testing.expect((try jit.assemble(allocator, &.{0x0C}, .{})) == null); // undefined byte
    try testing.expect((try jit.assemble(allocator, &.{ 0x20, 0x00 }, .{ .keccak256 = false })) == null);
    const big = try allocator.alloc(u8, jit.compiler.max_code_size + 1);
    defer allocator.free(big);
    @memset(big, 0x5B);
    try testing.expect((try jit.assemble(allocator, big, .{})) == null);
    try testing.expect((try jit.compile(allocator, big, .{})) == null);

    // Dead code after a terminator may hold anything (e.g. metadata).
    var assembly = (try jit.assemble(allocator, &.{ 0x00, 0x54, 0xF1, 0xFF }, .{})).?;
    assembly.deinit(allocator);
}

test "compile returns a program exactly where native code can run" {
    const allocator = testing.allocator;
    var program = (try jit.compile(allocator, &.{ 0x60, 0x01, 0x00 }, .{})) orelse {
        try testing.expect(!jit.compiler.native_supported);
        return;
    };
    defer program.deinit();
    try testing.expect(jit.compiler.native_supported);
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(100, &.{}, &jit.default_helpers);
    defer frame.deinit();
    try testing.expectEqual(ExitCode.stop, try program.run(&frame.ctx));
    try testing.expectEqual(@as(i64, 97), frame.ctx.gas_remaining);
}

test "the native cache returns runnable programs where native code can run" {
    const allocator = testing.allocator;
    var cache = try jit.JitCache.init(allocator, .{ .hot_threshold = 2 });
    defer cache.deinit();
    const hash = @as([32]u8, @splat(1));
    const code = [_]u8{ 0x60, 0x07, 0x00 };
    try testing.expect((try cache.lookup(&hash, &code)) == null);
    const program = (try cache.lookup(&hash, &code)) orelse {
        try testing.expect(!jit.compiler.native_supported);
        return;
    };
    try testing.expectEqual(@as(usize, 1), cache.compiled_count);
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(10, &.{}, &jit.default_helpers);
    defer frame.deinit();
    try testing.expectEqual(ExitCode.stop, try program.run(&frame.ctx));
    try testing.expectEqualSlices(u256, &.{7}, frame.stackItems());
}

test "max-size straight-line code compiles and runs" {
    const allocator = testing.allocator;
    // 24575 bytes: PUSH1 0, then MUL-free pairs of PUSH1 1 ADD, then STOP.
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{ 0x60, 0x00 });
    while (code.items.len + 3 < jit.compiler.max_code_size) try code.appendSlice(allocator, &.{ 0x60, 0x01, 0x01 });
    try code.append(allocator, 0x00);
    var out = try support.expectSame(allocator, code.items, 10_000_000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(@as(u256, (code.items.len - 3) / 3), out.stack[0]);
}

test "random programs match the reference interpreter" {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const random = prng.random();
    const pool = [_]u8{
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x10, 0x11, 0x12, 0x13, 0x14,
        0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x35, 0x36, 0x50, 0x58, 0x59, 0x5A,
        0x5F, 0x80, 0x81, 0x83, 0x87, 0x8F, 0x90, 0x91, 0x94, 0x9F, 0x51, 0x52, 0x53, 0x5E, 0x20,
    };
    const calldata = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35 };
    var successes: usize = 0;
    for (0..1500) |_| {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        for (0..16 + random.uintLessThan(usize, 16)) |_| {
            const value = switch (random.uintLessThan(u8, 5)) {
                0 => random.int(u256),
                1 => random.uintLessThan(u256, 300),
                2 => support.max_u256 - random.uintLessThan(u256, 3),
                3 => random.int(u256) >> random.int(u8),
                else => random.uintLessThan(u256, 64),
            };
            try support.push32(&code, allocator, value);
        }
        for (0..random.uintLessThan(usize, 40)) |_| {
            const op = pool[random.uintLessThan(usize, pool.len)];
            if (op == 0x51 or op == 0x52 or op == 0x53 or op == 0x5E or op == 0x20 or op == 0x35) {
                // Keep most offsets small so memory paths run.
                if (random.uintLessThan(u8, 8) != 0) try code.appendSlice(allocator, &.{ 0x61, random.int(u8) & 3, random.int(u8) });
                if (op == 0x5E or op == 0x20) try code.appendSlice(allocator, &.{ 0x60, random.int(u8) });
            }
            try code.append(allocator, op);
        }
        try code.append(allocator, if (random.boolean()) 0x00 else 0xF3);
        const gas: i64 = if (random.uintLessThan(u8, 4) == 0) @intCast(random.uintLessThan(u64, 400)) else 10_000_000;
        var out = try support.expectSame(allocator, code.items, gas, &calldata, .{ .clz = true });
        defer out.deinit(allocator);
        if (!out.code.isExceptional()) successes += 1;
    }
    try testing.expect(successes > 500);
}

test "stack bounds are exact at 1024 items and at block boundaries" {
    const allocator = testing.allocator;
    const Case = struct { first: usize, second: usize, want: ExitCode };
    const cases = [_]Case{
        .{ .first = 1024, .second = 0, .want = .stop },
        .{ .first = 1025, .second = 0, .want = .stack_overflow },
        .{ .first = 1023, .second = 1, .want = .stop },
        .{ .first = 1024, .second = 1, .want = .stack_overflow },
        .{ .first = 1000, .second = 24, .want = .stop },
        .{ .first = 1000, .second = 25, .want = .stack_overflow },
    };
    for (cases) |case| {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        for (0..case.first) |_| try code.appendSlice(allocator, &.{ 0x60, 0x01 });
        try code.append(allocator, 0x5B);
        for (0..case.second) |_| try code.appendSlice(allocator, &.{ 0x60, 0x02 });
        try code.append(allocator, 0x00);
        var out = try support.expectSame(allocator, code.items, 1_000_000, &.{}, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(case.want, out.code);
    }
    // Underflow: a block that pops exactly as many items as exist, then one more.
    for ([_]usize{ 3, 4 }) |pops| {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        try code.appendSlice(allocator, &.{ 0x60, 0x01, 0x60, 0x01, 0x60, 0x01, 0x5B });
        for (0..pops) |_| try code.append(allocator, 0x50);
        try code.append(allocator, 0x00);
        var out = try support.expectSame(allocator, code.items, 1000, &.{}, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(if (pops == 3) ExitCode.stop else ExitCode.stack_underflow, out.code);
    }
}

test "internal calls: static jumps and a polymorphic return match the reference" {
    const allocator = testing.allocator;
    inline for (.{ false, true }) |open_entry| {
        var builder = call_programs.Builder{ .allocator = allocator };
        defer builder.deinit();
        const layout = try call_programs.fixed(&builder, open_entry);
        const code = try builder.finish();
        const kinds = jit.analysis.kindTable(.{});
        const mode = try call_programs.modeOf(jit.analysis, allocator, code, &kinds);
        try testing.expectEqual(if (open_entry) call_programs.Mode.any else call_programs.Mode.mixed, mode);
        // With the open entry, jump to the start, into both functions and to a return address.
        const entries = if (open_entry) [_]u256{ 4, layout.double, layout.add3, layout.returns[1], 5 } else [_]u256{0};
        for (entries) |entry| {
            for ([_]u256{ 0, 1 }) |twice| {
                var calldata: [96]u8 = undefined;
                std.mem.writeInt(u256, calldata[0..32], 21, .big);
                std.mem.writeInt(u256, calldata[32..64], twice, .big);
                std.mem.writeInt(u256, calldata[64..96], entry, .big);
                for ([_]i64{ 30, 120, 100_000 }) |gas| {
                    var out = try support.expectSame(allocator, code, gas, &calldata, .{ .call_scan = true });
                    defer out.deinit(allocator);
                    if (gas != 100_000 or (open_entry and entry != 4)) continue;
                    try testing.expectEqual(ExitCode.return_ok, out.code);
                    const want: u256 = if (twice != 0) 21 * 8 + 3 else 21 * 4 + 3;
                    try testing.expectEqual(want, std.mem.readInt(u256, out.output[0..32], .big));
                }
            }
        }
    }
}
