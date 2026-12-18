//! High-confidence edge-case, optimization-invariant, relocated-code, and
//! randomized loop differential tests executed across BOTH backends
//! (AArch64 + x86-64) and the reference interpreter.

const std = @import("std");
const jit = @import("jit");
const support = @import("support.zig").Support(jit);
const a64_sim = @import("a64_sim.zig");
const x86_sim = @import("x86_64_sim.zig");

const testing = std.testing;
const ExitCode = jit.ExitCode;
const Options = jit.Options;
const Frame = jit.Frame;
const Outcome = support.Outcome;

fn word(value: u256) [32]u8 {
    var raw: [32]u8 = undefined;
    std.mem.writeInt(u256, &raw, value, .big);
    return raw;
}

fn expectEqualOutcome(want: Outcome, got: Outcome) !void {
    try testing.expectEqual(want.code, got.code);
    try testing.expectEqual(want.gas, got.gas);
    if (want.code.isExceptional()) return;
    try testing.expectEqualSlices(u256, want.stack, got.stack);
    try testing.expectEqualSlices(u8, want.memory, got.memory);
    try testing.expectEqualSlices(u8, want.output, got.output);
}

/// Runs `code` on Reference Interpreter, AArch64 (sim + native if arm64), and
/// x86-64 (sim + native if x86_64) and asserts all agree on exit, gas, stack,
/// memory, and output.
fn expectAllBackends(
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: i64,
    calldata: []const u8,
    options: Options,
) !Outcome {
    var ref = try support.runReference(allocator, code, gas, calldata, options);
    defer ref.deinit(allocator);
    var a64 = try support.runJit(allocator, code, gas, calldata, options);
    errdefer a64.deinit(allocator);
    try testing.expectEqual(ref.code.isExceptional(), a64.code.isExceptional());
    try testing.expectEqual(ref.gas, a64.gas);
    if (!ref.code.isExceptional()) try expectEqualOutcome(ref, a64);

    var loaded = (try x86_sim.Loaded(jit).init(allocator, code, options)) orelse return error.NotCompiled;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(gas, calldata, &support.default_helpers);
    defer frame.deinit();
    const x86_exit = try loaded.run(&frame.ctx);
    try testing.expectEqual(@backingInt(x86_exit), frame.ctx.exit_code);
    var x86_out = try Outcome.capture(allocator, frame, x86_exit);
    defer x86_out.deinit(allocator);
    try testing.expectEqual(ref.code.isExceptional(), x86_out.code.isExceptional());
    try testing.expectEqual(ref.gas, x86_out.gas);
    if (!ref.code.isExceptional()) try expectEqualOutcome(ref, x86_out);
    try expectEqualOutcome(a64, x86_out);
    return a64;
}

/// Evaluates `op(args[0], args[1], ...)` with every combination of constant vs
/// calldata operands across Reference, AArch64, and x86-64.
fn evalAllConstDyn(op: u8, args: []const u256, options: Options) !u256 {
    const allocator = testing.allocator;
    var calldata: [96]u8 = undefined;
    for (args, 0..) |arg, i| std.mem.writeInt(u256, calldata[i * 32 ..][0..32], arg, .big);
    var result: ?u256 = null;
    for (0..@as(usize, 1) << @intCast(args.len)) |mask| {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        var k = args.len;
        while (k > 0) : (k -= 1) {
            if ((mask >> @intCast(k - 1)) & 1 == 1) {
                try support.push32(&code, allocator, args[k - 1]);
            } else {
                try code.appendSlice(allocator, &.{ 0x60, @intCast((k - 1) * 32), 0x35 });
            }
        }
        try code.appendSlice(allocator, &.{ op, 0x00 });
        var out = try expectAllBackends(allocator, code.items, 1_000_000, calldata[0 .. args.len * 32], options);
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.stop, out.code);
        try testing.expectEqual(@as(usize, 1), out.stack.len);
        if (result) |prev| try testing.expectEqual(prev, out.stack[0]);
        result = out.stack[0];
    }
    return result.?;
}

test "exhaustive SIGNEXTEND(0..32) across constant/dynamic indices and sign bits on both backends" {
    const vals = [_]u256{
        0,
        1,
        0x7F,
        0x80,
        0x7FFF_FFFF_FFFF_FFFF,
        0x8000_0000_0000_0000,
        (@as(u256, 0x80) << 120) | 0x1234_5678_9ABC_DEF0,
        (@as(u256, 0x7F) << 184) | (@as(u256, 0x80) << 120) | 0xFF,
        (@as(u256, 0x80) << 184) | 0xDEAD_BEEF,
        (@as(u256, 1) << 255),
        std.math.maxInt(u256),
        0x8172_6354_4536_2718_90A1_B2C3_D4E5_F607_8172_6354_4536_2718_90A1_B2C3_D4E5_F680,
    };
    const indices = [_]u256{
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 14, 15, 16, 22, 23, 24, 30, 31, 32, 255, @as(u256, 1) << 64, std.math.maxInt(u256),
    };
    for (indices) |b| {
        for (vals) |v| _ = try evalAllConstDyn(0x0B, &.{ b, v }, .{});
    }
}

test "exhaustive SHL/SHR/SAR across boundary shifts, narrow/wide, constant/dynamic on both backends" {
    const allocator = testing.allocator;
    const shifts = [_]u256{
        0, 1, 7, 31, 63, 64, 65, 127, 128, 129, 191, 192, 193, 255, 256, @as(u256, 1) << 64, std.math.maxInt(u256),
    };
    const values = [_]u256{
        0,
        1,
        0x8000_0000_0000_0000,
        std.math.maxInt(u64),
        (@as(u256, 1) << 64) | 0x55AA_55AA,
        (@as(u256, 1) << 128) | (@as(u256, 0xFEDC_BA98_7654_3210) << 64) | 1,
        @as(u256, 1) << 255,
        std.math.maxInt(u256),
    };
    for ([_]u8{ 0x1B, 0x1C, 0x1D }) |op| {
        for (shifts) |sh| {
            for (values) |v| _ = try evalAllConstDyn(op, &.{ sh, v }, .{});
        }
    }
    // Specifically test narrow (.reg64 via MSIZE/CALLDATASIZE/AND u64) with dynamic shift.
    for ([_]u8{ 0x1B, 0x1C, 0x1D }) |op| {
        for ([_]u256{ 0, 1, 17, 63, 64, 65, 255, @as(u256, 1) << 64 }) |sh| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            // Push narrow value: CALLDATALOAD(32) & u64::MAX -> .reg64; shift = CALLDATALOAD(0)
            try code.appendSlice(allocator, &.{ 0x60, 32, 0x35 });
            try support.push32(&code, allocator, std.math.maxInt(u64));
            try code.appendSlice(allocator, &.{ 0x16, 0x5F, 0x35, op, 0x00 });
            var cd: [64]u8 = undefined;
            @memcpy(cd[0..32], &word(sh));
            @memcpy(cd[32..64], &word(0xF0E1_D2C3_B4A5_9687));
            var out = try expectAllBackends(allocator, code.items, 100_000, &cd, .{});
            defer out.deinit(allocator);
        }
    }
}

test "exhaustive ADDMOD and MULMOD edge cases across narrow, 65-bit carry, 2-div x86, and 2^k" {
    const allocator = testing.allocator;
    const max64: u256 = std.math.maxInt(u64);
    const max256: u256 = std.math.maxInt(u256);
    const cases = [_][3]u256{
        .{ 0, 0, 0 },
        .{ 7, 9, 0 },
        .{ 7, 9, 1 },
        .{ max64, max64, 0 },
        .{ max64, max64, 1 },
        .{ max64, max64, 2 },
        .{ max64, max64, 3 },
        .{ max64, max64, 7 },
        .{ max64, max64, 16 },
        .{ max64, max64, max64 },
        .{ max64, max64, max64 - 1 },
        .{ max64 - 1, max64 - 2, max64 },
        .{ (@as(u256, 1) << 63) + 5, (@as(u256, 1) << 63) + 9, (@as(u256, 1) << 63) + 1 },
        .{ max64, max64 - 1, (@as(u256, 1) << 64) },
        .{ max256, max256, (@as(u256, 1) << 128) },
        .{ max256, max256, (@as(u256, 1) << 255) },
        .{ max256, max256, max256 },
        .{ max256, max256, max256 - 1 },
        .{ 0, max256, 97 },
        .{ max256, 0, 97 },
    };
    for ([_]u8{ 0x08, 0x09 }) |op| {
        for (cases) |c| _ = try evalAllConstDyn(op, &c, .{});
    }
    // Force ALL THREE operands into `.reg64` (narrow fast paths on both backends!) under
    // register pressure (6 extra live narrow values on stack).
    for ([_]u8{ 0x08, 0x09 }) |op| {
        const narrow_triples = [_][3]u64{
            .{ std.math.maxInt(u64), std.math.maxInt(u64), 0 },
            .{ std.math.maxInt(u64), std.math.maxInt(u64), 1 },
            .{ std.math.maxInt(u64), std.math.maxInt(u64), 3 },
            .{ std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64) },
            .{ std.math.maxInt(u64), std.math.maxInt(u64) - 1, std.math.maxInt(u64) - 2 },
            .{ (1 << 63) + 17, (1 << 63) + 29, (1 << 63) + 3 },
            .{ 123456789012345, 987654321098765, 1000000007 },
        };
        for (narrow_triples) |t| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            // Push 6 extra live narrow values to force pressure on x86-64's 8 GPRs.
            for (0..6) |_| try code.appendSlice(allocator, &.{ 0x5F, 0x35, 0x67, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x16 });
            // Push m, b, a as narrow (.reg64 via masked CALLDATALOAD).
            for ([_]u8{ 64, 32, 0 }) |off| {
                try code.appendSlice(allocator, &.{ 0x60, off, 0x35, 0x67, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x16 });
            }
            try code.appendSlice(allocator, &.{ op, 0x00 });
            var cd: [96]u8 = undefined;
            @memcpy(cd[0..32], &word(t[0]));
            @memcpy(cd[32..64], &word(t[1]));
            @memcpy(cd[64..96], &word(t[2]));
            var out = try expectAllBackends(allocator, code.items, 100_000, &cd, .{});
            defer out.deinit(allocator);
        }
    }
}

test "EXP(2^k, dynamic_e) values and exact EIP-160 gas across forks on both backends" {
    const allocator = testing.allocator;
    const ks = [_]u8{ 1, 2, 3, 8, 16, 128, 255 };
    const exps = [_]u256{ 0, 1, 2, 7, 8, 31, 32, 63, 64, 127, 255, 256, 257, std.math.maxInt(u64), @as(u256, 1) << 64 };
    for ([_]Options{ Options.forFork(.frontier), Options.forFork(.osaka) }) |opts| {
        for (ks) |k| {
            const base = @as(u256, 1) << k;
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            // Narrow dynamic e: CALLDATALOAD(0) & u64::MAX, then PUSH base, EXP, STOP.
            try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x35, 0x67, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x16 });
            try support.push32(&code, allocator, base);
            try code.appendSlice(allocator, &.{ 0x0A, 0x00 });
            for (exps) |e_val| {
                const cd = word(e_val);
                var out = try expectAllBackends(allocator, code.items, 100_000, &cd, opts);
                defer out.deinit(allocator);
                const exact_gas = 100_000 - out.gas;
                if (exact_gas > 0) {
                    var at_limit = try expectAllBackends(allocator, code.items, exact_gas, &cd, opts);
                    defer at_limit.deinit(allocator);
                    try testing.expectEqual(ExitCode.stop, at_limit.code);
                    var one_short = try expectAllBackends(allocator, code.items, exact_gas - 1, &cd, opts);
                    defer one_short.deinit(allocator);
                    try testing.expect(one_short.code.isExceptional());
                }
            }
        }
    }
}

test "MCOPY lengths 0..129 with forward/backward overlap, huge zero-len, and OOG-by-1" {
    const allocator = testing.allocator;
    const lengths = [_]usize{ 0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129 };
    const pairs = [_][2]usize{ .{ 0, 0 }, .{ 0, 16 }, .{ 16, 0 }, .{ 7, 11 }, .{ 11, 7 }, .{ 0, 160 } };
    for (lengths) |len| {
        for (pairs) |p| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            // Seed 320 bytes of deterministic non-zero pattern into memory.
            var w: usize = 0;
            while (w < 10) : (w += 1) {
                const pat = (@as(u256, 0x1122334455667788) << 192) | (@as(u256, w + 1) << 128) |
                    (@as(u256, 0xAABBCCDDEEFF0011) << 64) | (w * 0x0101_0101_0101_0101 + 7);
                try support.push32(&code, allocator, pat);
                try code.appendSlice(allocator, &.{ 0x61, @intCast((w * 32) >> 8), @truncate(w * 32), 0x52 });
            }
            // Constant-offset MCOPY(dst, src, len) then STOP.
            try code.appendSlice(allocator, &.{
                0x61, @intCast(len >> 8),  @truncate(len),
                0x61, @intCast(p[1] >> 8), @truncate(p[1]),
                0x61, @intCast(p[0] >> 8), @truncate(p[0]),
                0x5E, 0x00,
            });
            var out = try expectAllBackends(allocator, code.items, 100_000, &.{}, .{});
            defer out.deinit(allocator);
            const exact = 100_000 - out.gas;
            var short_out = try expectAllBackends(allocator, code.items, exact - 1, &.{}, .{});
            defer short_out.deinit(allocator);
            try testing.expect(short_out.code.isExceptional());
        }
    }
    // Zero-length MCOPY with u256::MAX offsets must be a no-op with zero expansion.
    var zero_code: std.ArrayList(u8) = .empty;
    defer zero_code.deinit(allocator);
    try zero_code.append(allocator, 0x5F); // size = 0
    try support.push32(&zero_code, allocator, std.math.maxInt(u256)); // src
    try support.push32(&zero_code, allocator, std.math.maxInt(u256)); // dst
    try zero_code.appendSlice(allocator, &.{ 0x5E, 0x59, 0x00 }); // MCOPY, MSIZE, STOP
    var zero_out = try expectAllBackends(allocator, zero_code.items, 10_000, &.{}, .{});
    defer zero_out.deinit(allocator);
    try testing.expectEqual(@as(u256, 0), zero_out.stack[0]);
}

test "projected MLOAD/CALLDATALOAD + AND(mask) and fused AND + ISZERO* + JUMPI on both backends" {
    const allocator = testing.allocator;
    const masks = [_]u64{ 1, 0xFF, 0xFFFF, 0xFFFF_FFFF, 0x1234_5678_9ABC_DEF0, std.math.maxInt(u64) };
    var cd: [40]u8 = undefined;
    for (&cd, 0..) |*b, i| b.* = @truncate(i * 17 + 0xA3);
    for (masks) |mask| {
        // CALLDATALOAD(off) & mask on both in-bounds (off=0) and short-calldata slow path (off=28).
        for ([_]u8{ 0, 28 }) |off| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            try code.appendSlice(allocator, &.{ 0x60, off, 0x35 });
            try support.push32(&code, allocator, mask);
            try code.appendSlice(allocator, &.{ 0x16, 0x00 });
            var out = try expectAllBackends(allocator, code.items, 100_000, &cd, .{});
            defer out.deinit(allocator);
        }
        // Expanding MLOAD(64) & mask must expand MSIZE to 96 even when only low 8 bytes are loaded.
        var mcode: std.ArrayList(u8) = .empty;
        defer mcode.deinit(allocator);
        try mcode.appendSlice(allocator, &.{ 0x60, 64, 0x51 });
        try support.push32(&mcode, allocator, mask);
        try mcode.appendSlice(allocator, &.{ 0x16, 0x59, 0x00 }); // push masked val, then MSIZE
        var mout = try expectAllBackends(allocator, mcode.items, 100_000, &.{}, .{});
        defer mout.deinit(allocator);
        try testing.expectEqual(@as(u256, 96), mout.stack[0]);
    }
    // Fused AND + ISZERO* + JUMPI across 0/1/2 ISZEROs, taken/untaken, wide masks, invalid target,
    // and > max_edge_window (20 live slots on stack).
    const test_masks = [_]u256{ 0, 1, 0xFF, @as(u256, 1) << 200, (@as(u256, 0xF0) << 128) | 0x0F, std.math.maxInt(u256) };
    const test_vals = [_]u256{ 0, 1, 0x100, @as(u256, 1) << 200, 0x0F, std.math.maxInt(u256) };
    for ([_]usize{ 0, 1, 2 }) |iszeros| {
        for ([_]usize{ 0, 20 }) |extra_live| {
            for (test_masks) |mask| {
                var a = support.Asm{ .allocator = allocator };
                defer a.deinit();
                for (0..extra_live) |i| try a.push(i + 1);
                try a.op(&.{ 0x5F, 0x35 });
                try a.push(mask);
                try a.op(&.{0x16});
                for (0..iszeros) |_| try a.op(&.{0x15});
                try a.pushLabel(0);
                try a.op(&.{0x57});
                try a.push(0x1111);
                try a.op(&.{0x00});
                try a.mark(0);
                try a.push(0x2222);
                try a.op(&.{0x00});
                const code = try a.finish();
                for (test_vals) |v| {
                    const vcd = word(v);
                    var out = try expectAllBackends(allocator, code, 100_000, &vcd, .{});
                    defer out.deinit(allocator);
                }
            }
        }
    }
}

test "entry_mem_bound soundness, branch reset, and MSTORE fast-grow (gap 0 and gap 32)" {
    const allocator = testing.allocator;
    // Branch A expands memory to 128; Branch B does NOT expand memory; merge block does MLOAD(96) & MSIZE.
    // Proves merge block resets `known_mem_bound` to block 0's `entry_mem_bound` (32), NOT Branch A's 128!
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    try a.push(0xCAFE);
    try a.push(0);
    try a.op(&.{0x52}); // Block 0 establishes entry_mem_bound = 32.
    try a.op(&.{ 0x5F, 0x35 });
    try a.pushLabel(0);
    try a.op(&.{0x57}); // if calldata != 0 jump to merge (memory still 32!)
    try a.push(0xBEEF);
    try a.push(96);
    try a.op(&.{0x52}); // Branch A expands memory to 128.
    try a.mark(0);
    try a.push(96);
    try a.op(&.{ 0x51, 0x59, 0x00 }); // Merge must expand when coming from Branch B!
    const code = try a.finish();
    for ([_]u256{ 0, 1 }) |flag| {
        const cd = word(flag);
        var out = try expectAllBackends(allocator, code, 100_000, &cd, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(@as(u256, 128), out.stack[0]);
    }
    // Sequential MSTORE fast-grow with dynamic offsets: gap=0 (0,32,64,...) and gap=32 (0,64,128,...).
    for ([_]u64{ 32, 64 }) |stride| {
        var g = support.Asm{ .allocator = allocator };
        defer g.deinit();
        // Loop i = 0..16: MSTORE(i * stride, i + 1); then hash/sum all words including zeroed gaps.
        try g.push(0);
        try g.mark(0);
        try g.op(&.{0x80});
        try g.push(16);
        try g.op(&.{ 0x10, 0x15 });
        try g.pushLabel(1);
        try g.op(&.{0x57});
        try g.op(&.{0x80});
        try g.push(1);
        try g.op(&.{ 0x01, 0x81 });
        try g.push(stride);
        try g.op(&.{ 0x02, 0x52 });
        try g.push(1);
        try g.op(&.{0x01});
        try g.pushLabel(0);
        try g.op(&.{0x56});
        try g.mark(1);
        try g.op(&.{ 0x50, 0x59, 0x00 });
        const gcode = try g.finish();
        var gout = try expectAllBackends(allocator, gcode, 200_000, &.{}, .{});
        defer gout.deinit(allocator);
        const exact = 200_000 - gout.gas;
        var oob = try expectAllBackends(allocator, gcode, exact - 1, &.{}, .{});
        defer oob.deinit(allocator);
        try testing.expect(oob.code.isExceptional());
    }
}

test "divModConstU64 runtime narrow/wide and MUL 1x4/4x1/i64/u64/4x4 regimes on both backends" {
    const allocator = testing.allocator;
    const divisors = [_]u64{ 3, 7, 10, 97, 1_000_000_007, std.math.maxInt(u64) };
    const dividends = [_]u256{
        0,
        1,
        96,
        97,
        std.math.maxInt(u64),
        (@as(u256, 1) << 64) | 12345,
        (@as(u256, 0xFEDC_BA98) << 128) | 999,
        std.math.maxInt(u256),
    };
    for ([_]u8{ 0x04, 0x06 }) |op| {
        for (divisors) |d| {
            for (dividends) |a_val| _ = try evalAllConstDyn(op, &.{ a_val, d }, .{});
        }
    }
    const min_i64: u256 = @bitCast(@as(i256, std.math.minInt(i64)));
    const mul_vals = [_]u256{
        0,
        1,
        std.math.maxInt(u256), // -1
        min_i64,
        @bitCast(@as(i256, -1234567)),
        @as(u256, 1) << 63,
        std.math.maxInt(u64),
        (@as(u256, 0x1234) << 128) | 0x5678_9ABC,
        (@as(u256, 0xCAFE_BABE) << 192) | (@as(u256, 0xDEAD_BEEF) << 64) | 3,
    };
    for (mul_vals) |x| {
        for (mul_vals) |y| _ = try evalAllConstDyn(0x02, &.{ x, y }, .{});
    }
    _ = allocator;
}

test "relocated AArch64 ADR jump table runs at every 64-byte page offset and across a 4 KiB page boundary" {
    const allocator = testing.allocator;
    // Dynamic-jump contract with 2 jumpdests: jumps to calldata[0] (either label 0 or label 1).
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    try a.op(&.{ 0x5F, 0x35, 0x56 }); // CALLDATALOAD(0); JUMP
    try a.mark(0);
    try a.push(0xAA11);
    try a.op(&.{0x00});
    try a.mark(1);
    try a.push(0xBB22);
    try a.op(&.{0x00});
    const code = try a.finish();

    var assembly = (try jit.assemble(allocator, code, .{})) orelse return error.NotCompiled;
    defer assembly.deinit(allocator);
    try testing.expect(assembly.tableLen() > 0);

    // Allocate 2 pages (8192 bytes) aligned to 4096 bytes and place the assembled words at
    // every 64-byte offset 0, 64, 128, ..., 4032 (including straddling the 4096-byte boundary!).
    const backing = try allocator.alignedAlloc(u8, .fromByteUnits(4096), 8192);
    defer allocator.free(backing);
    const code_bytes = std.mem.sliceAsBytes(assembly.words);

    var off: usize = 0;
    while (off < 4096) : (off += 64) {
        @memset(backing, 0);
        @memcpy(backing[off..][0..code_bytes.len], code_bytes);
        const words: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, backing[off..][0..code_bytes.len]));
        for ([_]struct { dest: u256, want: u256 }{
            .{ .dest = a.labels[0].?, .want = 0xAA11 },
            .{ .dest = a.labels[1].?, .want = 0xBB22 },
        }) |tc| {
            const cd = word(tc.dest);
            const frame = try allocator.create(Frame);
            defer allocator.destroy(frame);
            frame.init(100_000, &cd, &support.default_helpers);
            defer frame.deinit();
            const exit_raw = try a64_sim.call(words, @intFromPtr(&frame.ctx), 100_000, null);
            try testing.expectEqual(@backingInt(ExitCode.stop), exit_raw);
            try testing.expectEqual(tc.want, frame.ctx.stack_ptr[0]);
        }
    }
}

test "randomized loop-shaped differential fuzzer matches across AArch64, x86-64, and Reference" {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x9E37_79B9_7F4A_7C15);
    const rand = prng.random();
    const edge_consts = [_]u256{
        0,
        1,
        7,
        10,
        63,
        64,
        97,
        0xFF,
        std.math.maxInt(u64),
        (@as(u256, 1) << 64) | 5,
        @bitCast(@as(i256, std.math.minInt(i64))),
        @as(u256, 1) << 255,
        std.math.maxInt(u256),
    };
    const bin_ops = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1A };
    const shift_ops = [_]u8{ 0x1B, 0x1C, 0x1D, 0x0B };

    for (0..60) |case_idx| {
        var a = support.Asm{ .allocator = allocator };
        defer a.deinit();
        const iters: u64 = 1 + rand.uintLessThan(u64, 8);
        const carry_count: usize = 1 + rand.uintLessThan(usize, 3); // 1, 2, or 3 carried items
        // Seed initial memory word 0 so MLOAD/MCOPY hit both warm & expanding cases.
        try a.push(edge_consts[rand.uintLessThan(usize, edge_consts.len)]);
        try a.push(0);
        try a.op(&.{0x52});
        // Push counter + extra carried accumulators.
        try a.push(iters);
        for (1..carry_count) |_| {
            if (rand.boolean()) {
                try a.op(&.{ 0x60, @intCast(rand.uintLessThan(u8, 2) * 32), 0x35 });
            } else {
                try a.push(edge_consts[rand.uintLessThan(usize, edge_consts.len)]);
            }
        }
        // Loop header (label 0): check counter (at depth carry_count).
        try a.mark(0);
        try a.op(&.{ @as(u8, 0x80) + @as(u8, @intCast(carry_count - 1)), 0x15 });
        try a.pushLabel(1);
        try a.op(&.{0x57});
        // Body: 3..6 random net-0 mutations on top accumulator + optional diamond skip + memory op.
        const body_ops = 3 + rand.uintLessThan(usize, 4);
        for (0..body_ops) |_| {
            switch (rand.uintLessThan(u8, 7)) {
                0, 1 => {
                    try a.push(edge_consts[rand.uintLessThan(usize, edge_consts.len)]);
                    try a.op(&.{bin_ops[rand.uintLessThan(usize, bin_ops.len)]});
                },
                2 => {
                    // Shift or SIGNEXTEND with constant or dynamic shift.
                    if (rand.boolean()) {
                        try a.push(edge_consts[rand.uintLessThan(usize, edge_consts.len)]);
                    } else {
                        try a.op(&.{ 0x60, 32, 0x35, 0x60, 0x3F, 0x16 });
                    }
                    try a.op(&.{shift_ops[rand.uintLessThan(usize, shift_ops.len)]});
                },
                3 => {
                    // ADDMOD / MULMOD
                    try a.push(edge_consts[rand.uintLessThan(usize, edge_consts.len)]);
                    try a.push(edge_consts[rand.uintLessThan(usize, edge_consts.len)]);
                    try a.op(&.{ 0x91, if (rand.boolean()) @as(u8, 0x08) else 0x09 });
                },
                4 => {
                    // MSTORE(32, top) + MCOPY(64, 0, len) + MLOAD(64) XOR
                    const mlen: u8 = ([_]u8{ 0, 8, 16, 32, 48, 64 })[rand.uintLessThan(usize, 6)];
                    try a.op(&.{ 0x80, 0x60, 32, 0x52, 0x60, mlen, 0x5F, 0x60, 64, 0x5E, 0x60, 64, 0x51, 0x18 });
                },
                5 => {
                    // EXP(2^k, small_dyn) XOR
                    const k: u8 = ([_]u8{ 1, 2, 8, 16 })[rand.uintLessThan(usize, 4)];
                    try a.op(&.{ 0x80, 0x60, 0x1F, 0x16 });
                    try a.push(@as(u256, 1) << k);
                    try a.op(&.{ 0x0A, 0x18 });
                },
                else => {
                    // Conditional diamond skip using fused AND + JUMPI.
                    const lbl: u8 = 2 + @as(u8, @intCast(case_idx % 4));
                    _ = lbl;
                    try a.op(&.{ 0x80, 0x60, 0x03, 0x16 });
                    try a.pushLabel(2);
                    try a.op(&.{ 0x57, 0x60, 0x05, 0x01 });
                    try a.mark(2);
                    // Reset label 2 for any subsequent iteration only once per case.
                    break;
                },
            }
        }
        // Decrement counter at depth carry_count and jump back to label 0.
        if (carry_count == 1) {
            try a.op(&.{ 0x60, 0x01, 0x90, 0x03 });
        } else {
            const swap_op: u8 = 0x8F + @as(u8, @intCast(carry_count - 1));
            try a.op(&.{ swap_op, 0x60, 0x01, 0x90, 0x03, swap_op });
        }
        try a.pushLabel(0);
        try a.op(&.{0x56});
        try a.mark(1);
        try a.op(&.{0x00});

        const code = try a.finish();
        var cd: [64]u8 = undefined;
        @memcpy(cd[0..32], &word(edge_consts[rand.uintLessThan(usize, edge_consts.len)]));
        @memcpy(cd[32..64], &word(edge_consts[rand.uintLessThan(usize, edge_consts.len)]));
        var out = try expectAllBackends(allocator, code, 200_000, &cd, .{});
        defer out.deinit(allocator);
    }
}

test "inline_return = true vs false parity across both ISAs on memory boundaries, wraparound, and REVERT" {
    const allocator = testing.allocator;
    const CaseSpec = struct {
        store_word: bool,
        offset: u256,
        size: u256,
        opcode: u8, // 0xF3 RETURN or 0xFD REVERT
    };
    const specs = [_]CaseSpec{
        // Zero-size RETURN with max_u256 offset: no expansion, empty output.
        .{ .store_word = false, .offset = std.math.maxInt(u256), .size = 0, .opcode = 0xF3 },
        // Zero-size REVERT with max_u256 offset: preserves gas, empty output.
        .{ .store_word = false, .offset = std.math.maxInt(u256), .size = 0, .opcode = 0xFD },
        // Exact boundary off + sz == memory_len (32 == 32): hits inline fast path.
        .{ .store_word = true, .offset = 0, .size = 32, .opcode = 0xF3 },
        // Exact upper slice off + sz == memory_len (16 + 16 == 32): hits inline fast path.
        .{ .store_word = true, .offset = 16, .size = 16, .opcode = 0xF3 },
        // Exact REVERT on in-bounds memory: preserves remaining gas and payload.
        .{ .store_word = true, .offset = 0, .size = 32, .opcode = 0xFD },
        // One byte past memory_len (1 + 32 == 33 > 32): must take slow path and charge expansion gas.
        .{ .store_word = true, .offset = 1, .size = 32, .opcode = 0xF3 },
        // u64 wraparound trap: maxInt(u64) +% 1 == 0 <= memory_len must NEVER take inline fast path.
        .{ .store_word = true, .offset = std.math.maxInt(u64), .size = 1, .opcode = 0xF3 },
        // High-limb non-zero offset with non-zero size: must take slow path -> OOG.
        .{ .store_word = true, .offset = @as(u256, 1) << 64, .size = 32, .opcode = 0xF3 },
        // Huge size with zero offset: must take slow path -> OOG.
        .{ .store_word = true, .offset = 0, .size = std.math.maxInt(u64), .opcode = 0xFD },
    };

    var opts_off = Options.forFork(.osaka);
    opts_off.inline_return = false;
    var opts_on = Options.forFork(.osaka);
    opts_on.inline_return = true;

    for (specs) |spec| {
        // Test both constant operands (pushed) and dynamic operands (loaded from calldata).
        for ([_]bool{ false, true }) |dynamic| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            var cd: [64]u8 = undefined;
            @memcpy(cd[0..32], &word(spec.offset));
            @memcpy(cd[32..64], &word(spec.size));

            if (spec.store_word) {
                try support.push32(&code, allocator, 0x0123_4567_89AB_CDEF_FEDC_BA98_7654_3210_CAFE_BABE_DEAD_BEEF_1122_3344);
                try code.appendSlice(allocator, &.{ 0x5F, 0x52 }); // PUSH0 MSTORE
            }
            if (dynamic) {
                try code.appendSlice(allocator, &.{ 0x60, 32, 0x35, 0x5F, 0x35, spec.opcode });
            } else {
                try support.push32(&code, allocator, spec.size);
                try support.push32(&code, allocator, spec.offset);
                try code.append(allocator, spec.opcode);
            }

            var out_off = try expectAllBackends(allocator, code.items, 100_000, &cd, opts_off);
            defer out_off.deinit(allocator);
            var out_on = try expectAllBackends(allocator, code.items, 100_000, &cd, opts_on);
            defer out_on.deinit(allocator);
            try expectEqualOutcome(out_off, out_on);
        }
    }
}

test "arm64/x86_64: single-branch ccmp boundsCheck and signed MUL edge matrix" {
    const allocator = testing.allocator;

    // 1. Dynamic MLOAD (width=32) and MSTORE8 (width=1) with memory_len=0 (len < width wrap!),
    // memory_len=32, and memory_len=64 across in-bounds, exact-boundary, off-by-one, and high-limb offsets.
    const mload_code = [_]u8{
        // Pre-size memory conditionally based on CALLDATALOAD(32): if non-zero, MSTORE(cd1-32, 0xCAFE).
        0x60, 32, 0x35, // size_flag
        0x80, 0x15, 0x60, 14, 0x57, // DUP1 ISZERO PUSH1 14 JUMPI
        0x61, 0xCA, 0xFE, 0x90, 0x52, // PUSH2 0xCAFE SWAP1 MSTORE (offset = size_flag)
        0x5B, // pc=14 JUMPDEST
        0x5F, 0x35, 0x51, // PUSH0 CALLDATALOAD MLOAD
        0x00,
    };
    const mstore8_code = [_]u8{
        0x60, 32,   0x35,
        0x80, 0x15, 0x60,
        14,   0x57, 0x61,
        0xBE, 0xEF, 0x90,
        0x52,
        0x5B, // pc=14
        0x60, 0xAB, 0x5F, 0x35, 0x53, // PUSH1 0xAB PUSH0 CALLDATALOAD MSTORE8
        0x59, 0x00, // MSIZE STOP
    };
    const offsets = [_]u256{
        0,
        1,
        31,
        32,
        33,
        63,
        64,
        (@as(u256, 1) << 64),
        (@as(u256, 1) << 128),
        (@as(u256, 1) << 192),
        std.math.maxInt(u64),
        std.math.maxInt(u256),
    };
    for ([_]u256{ 0, 32 }) |init_off| {
        for (offsets) |off| {
            var cd: [64]u8 = undefined;
            std.mem.writeInt(u256, cd[0..32], off, .big);
            std.mem.writeInt(u256, cd[32..64], init_off, .big);
            // Low gas ensures huge offsets OOG cleanly on both JIT and reference.
            var r1 = try expectAllBackends(allocator, &mload_code, 50_000, &cd, .{});
            defer r1.deinit(allocator);
            var r2 = try expectAllBackends(allocator, &mstore8_code, 50_000, &cd, .{});
            defer r2.deinit(allocator);
        }
    }

    // 2. Dynamic 4-limb MUL hitting every branch combination of the single-branch ccmp guard:
    // (a_i64, b_i64), (a_i64, b_wide), (a_wide, b_i64), (a_wide, b_wide).
    const mul_code = [_]u8{ 0x60, 32, 0x35, 0x5F, 0x35, 0x02, 0x00 };
    const min_i64 = (~@as(u256, 0)) << 63;
    const mul_vals = [_]u256{
        0,
        1,
        @as(u256, std.math.maxInt(i64)),
        @as(u256, std.math.maxInt(i64)) + 1,
        ~@as(u256, 0),
        min_i64,
        min_i64 - 1,
        (@as(u256, 1) << 128) | 7,
        (@as(u256, 1) << 192) | 3,
    };
    for (mul_vals) |a| {
        for (mul_vals) |b| {
            var cd: [64]u8 = undefined;
            std.mem.writeInt(u256, cd[0..32], a, .big);
            std.mem.writeInt(u256, cd[32..64], b, .big);
            var out = try expectAllBackends(allocator, &mul_code, 50_000, &cd, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.stop, out.code);
            try testing.expectEqualSlices(u256, &.{a *% b}, out.stack);
        }
    }
}

/// Entry slots of `code` that the block-entry constant pass proves constant
/// on every path into a block, below the items a loop header carries in
/// registers. Both backends turn them into constants.
fn appliedEntryConsts(allocator: std.mem.Allocator, code: []const u8, options: Options) !usize {
    const kinds = jit.analysis.kindTable(options);
    var an: jit.analysis.Analysis = .{};
    defer an.deinit(allocator);
    if (!try jit.analysis.analyze(allocator, code, &kinds, &an)) return error.NotCompiled;
    var applied: usize = 0;
    for (an.blocks.items, 0..) |block, index| {
        const consts = an.blockEntryConsts(index) orelse continue;
        const limit = @min(block.min_stack, jit.analysis.const_depth);
        if (block.carry >= limit) continue;
        for (consts[block.carry..limit]) |slot| {
            if (slot != null) applied += 1;
        }
    }
    return applied;
}

test "block-entry constants: hoisted loop mask below the register carry on both backends" {
    const allocator = testing.allocator;
    // mask = 2^64 - 1; shift = 16; acc = calldata[0]; n = 2
    // loop: acc = ((acc >> shift) & mask) + 3; n -= 1; until n == 0
    // Two rounds keep the result sensitive to the mask for wide seeds.
    const code = [_]u8{
        0x60, 0x01, 0x60, 0x01, 0x60, 0x40, 0x1B, 0x03, // 0..7   mask
        0x60, 0x10, // 8..9   shift
        0x5F, 0x35, // 10..11 acc
        0x60, 0x02, // 12..13 n
        0x5B, // 14     loop header: [mask, shift, acc, n]
        0x90, 0x82, 0x1C, // SWAP1; DUP3; SHR
        0x83, 0x16, // DUP4; AND
        0x60, 0x03, 0x01, 0x90, // PUSH1 3; ADD; SWAP1
        0x60, 0x01, 0x90, 0x03, // PUSH1 1; SWAP1; SUB
        0x80, 0x60, 0x0E, 0x57, // DUP1; PUSH1 14; JUMPI
        0x00,
    };
    try testing.expect(try appliedEntryConsts(allocator, &code, .{}) > 0);
    const mask: u256 = std.math.maxInt(u64);
    // AArch64 emits 640 bytes for this loop with the mask and the shift
    // amount as constants and 840 when it loads both from the stack on
    // every round.
    var a64_asm = (try jit.assemble(allocator, &code, .{})) orelse return error.NotCompiled;
    defer a64_asm.deinit(allocator);
    try testing.expect(a64_asm.native_len <= 740);
    for ([_]u256{ 0, 1, ~@as(u256, 0), @as(u256, 0xDEAD_BEEF) << 200, mask << 16 }) |seed| {
        var want = seed;
        for (0..2) |_| want = ((want >> 16) & mask) + 3;
        const cd = word(seed);
        var out = try expectAllBackends(allocator, &code, 100_000, &cd, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.stop, out.code);
        // The captured stack reads top first.
        try testing.expectEqualSlices(u256, &.{ 0, want, 16, mask }, out.stack);
    }
    // Every gas limit up to the full cost exits the same way on every backend.
    const cd = word(0x1234_5678_9ABC_DEF0);
    var gas: i64 = 0;
    while (gas < 240) : (gas += 3) {
        var out = try expectAllBackends(allocator, &code, gas, &cd, .{});
        defer out.deinit(allocator);
    }
}

test "block-entry constants: constant return address four deep resolves the callee's JUMP" {
    const allocator = testing.allocator;
    // PUSH ret; a; b; c; PUSH f; JUMP   ret: MSTORE(0, y); RETURN(0, 32)
    // f: [ret, a, b, c] -> y = (c + b) * a; SWAP1; JUMP
    const code = [_]u8{
        0x60, 0x0D, // 0..1   PUSH1 ret
        0x5F, 0x35, // 2..3   a
        0x60, 0x20, 0x35, // 4..6   b
        0x60, 0x40, 0x35, // 7..9   c
        0x60, 0x15, 0x56, // 10..12 PUSH1 f; JUMP
        0x5B, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, // 13..19 ret
        0x00, // 20
        0x5B, 0x01, 0x02, 0x90, 0x56, // 21..25 f
    };
    try testing.expect(try appliedEntryConsts(allocator, &code, .{}) > 0);
    const vals = [_]u256{ 0, 1, 7, ~@as(u256, 0), @as(u256, 1) << 255 };
    for (vals) |a| {
        for (vals) |b| {
            var cd: [96]u8 = undefined;
            std.mem.writeInt(u256, cd[0..32], a, .big);
            std.mem.writeInt(u256, cd[32..64], b, .big);
            std.mem.writeInt(u256, cd[64..96], 5, .big);
            var out = try expectAllBackends(allocator, &code, 100_000, &cd, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.return_ok, out.code);
            try testing.expectEqualSlices(u8, &word((5 +% b) *% a), out.output);
        }
    }
}

test "block-entry constants: diamond keeps the agreed slot, widens the other, and a moved constant is stored" {
    const allocator = testing.allocator;
    // [0xAA, a, b] then k = 1 or 2 by calldata[0]; merge: SWAP3 moves 0xAA to the
    // top and k to the bottom, then a second block subtracts all four in order.
    const code = [_]u8{
        0x60, 0xAA, // 0..1
        0x5F, 0x35, // 2..3   a
        0x60, 0x20, 0x35, // 4..6   b
        0x5F, 0x35, // 7..8   a again, as the condition
        0x60, 0x11, 0x57, // 9..11  PUSH1 17; JUMPI
        0x60, 0x01, 0x60, 0x14, 0x56, // 12..16 PUSH1 1; PUSH1 20; JUMP
        0x5B, 0x60, 0x02, // 17..19 JUMPDEST; PUSH1 2
        0x5B, 0x92, // 20..21 merge: [0xAA, a, b, k] -> SWAP3 -> [k, a, b, 0xAA]
        0x60, 0x19, 0x56, // 22..24 PUSH1 25; JUMP
        0x5B, 0x03, 0x03, 0x03, // 25..28 ((0xAA - b) - a) - k
        0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, // 29..34
    };
    try testing.expect(try appliedEntryConsts(allocator, &code, .{}) > 0);
    for ([_]u256{ 0, 1, 9, ~@as(u256, 0) }) |a| {
        for ([_]u256{ 0, 3, @as(u256, 1) << 200 }) |b| {
            var cd: [64]u8 = undefined;
            std.mem.writeInt(u256, cd[0..32], a, .big);
            std.mem.writeInt(u256, cd[32..64], b, .big);
            const k: u256 = if (a == 0) 1 else 2;
            var out = try expectAllBackends(allocator, &code, 100_000, &cd, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.return_ok, out.code);
            try testing.expectEqualSlices(u8, &word(((0xAA -% b) -% a) -% k), out.output);
        }
    }
}

test "block-entry constants: a dynamic jump target never inherits a constant" {
    const allocator = testing.allocator;
    // [0xAA]; JUMP calldata[0]. 5: POP; PUSH 0xBB; jump 12. 12: return the top.
    const code = [_]u8{
        0x60, 0xAA, 0x5F, 0x35, 0x56, // 0..4
        0x5B, 0x50, 0x60, 0xBB, 0x60, 0x0C, 0x56, // 5..11
        0x5B, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, // 12..18
    };
    try testing.expectEqual(@as(usize, 0), try appliedEntryConsts(allocator, &code, .{}));
    const cases = [_]struct { target: u256, want: ?u256 }{
        .{ .target = 5, .want = 0xBB },
        .{ .target = 12, .want = 0xAA },
        .{ .target = 7, .want = null },
        .{ .target = 1 << 64, .want = null },
    };
    for (cases) |case| {
        const cd = word(case.target);
        var out = try expectAllBackends(allocator, &code, 100_000, &cd, .{});
        defer out.deinit(allocator);
        if (case.want) |want| {
            try testing.expectEqual(ExitCode.return_ok, out.code);
            try testing.expectEqualSlices(u8, &word(want), out.output);
        } else {
            try testing.expect(out.code.isExceptional());
        }
    }
}
