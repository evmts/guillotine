//! x86-64 backend differential tests: each program runs as x86-64 machine
//! code in the simulator (`x86_64_sim.zig`), in `Frame` (Guillotine's
//! dispatch interpreter) and in `MinimalEvm` (the sequential reference).
//! The three share no opcode, gas or memory code and must agree on status,
//! gas left and output for every fork in `engines.forks`.

const std = @import("std");
const jit = @import("jit_evm.zig").jit;
const support = @import("support.zig").Support(jit);
const engines = @import("engines.zig");
const sim = @import("x86_64_sim.zig");
const call_programs = @import("call_programs.zig");

const testing = std.testing;
const Status = engines.Status;
const Result = engines.Result;
const Loaded = sim.Loaded(jit);

const max_u256: u256 = std.math.maxInt(u256);
const sign_bit: u256 = 1 << 255;

const operands = [_]u256{ 0, 1, 2, 31, 32, 255, 256, (1 << 64) - 1, 1 << 64, 1 << 128, sign_bit - 1, sign_bit, max_u256 - 1, max_u256 };

fn runX86(allocator: std.mem.Allocator, loaded: *const Loaded, gas: u64, calldata: []const u8) !Result {
    const frame = try allocator.create(jit.Frame);
    defer allocator.destroy(frame);
    frame.init(@intCast(gas), calldata, &jit.default_helpers);
    defer frame.deinit();
    const exit = try loaded.run(&frame.ctx);
    const status: Status = switch (exit) {
        .stop, .return_ok => .success,
        .revert => .revert,
        .fallback => return error.Fallback,
        else => .halt,
    };
    return .{
        .status = status,
        .gas_left = @intCast(frame.ctx.gas_remaining),
        .output = try allocator.dupe(u8, frame.output()),
    };
}

fn same(a: Result, b: Result) bool {
    return a.status == b.status and a.gas_left == b.gas_left and std.mem.eql(u8, a.output, b.output);
}

fn report(comptime fork: engines.Hardfork, code: []const u8, gas: u64, name: []const u8, got: Result, want: Result) void {
    std.log.err(
        "{s} disagrees with Frame on {s} gas={d}\n  code={x}\n  {s}: {s} gas_left={d} output={x}\n" ++
            "  Frame: {s} gas_left={d} output={x}",
        .{
            name,                  @tagName(fork),       gas,          code,
            name,                  @tagName(got.status), got.gas_left, got.output,
            @tagName(want.status), want.gas_left,        want.output,
        },
    );
}

/// Requires the x86-64 JIT, Frame and MinimalEvm to agree on `code` and
/// returns the common status. MinimalEvm reports a REVERT with no gas left
/// and no output as a halt; Frame and the JIT must still agree on it.
fn expectAgreement(
    comptime fork: engines.Hardfork,
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: u64,
    calldata: []const u8,
) !Status {
    return expectAgreementWith(fork, allocator, code, gas, calldata, engines.optionsFor(fork));
}

/// `expectAgreement` with the x86-64 JIT compiled under `options`.
fn expectAgreementWith(
    comptime fork: engines.Hardfork,
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: u64,
    calldata: []const u8,
    options: jit.Options,
) !Status {
    var loaded = (try Loaded.init(allocator, code, options)) orelse return error.NotCompiled;
    defer loaded.deinit();
    var frame_result = try engines.runFrame(fork, allocator, code, gas, calldata);
    defer frame_result.deinit(allocator);
    var jit_result = try runX86(allocator, &loaded, gas, calldata);
    defer jit_result.deinit(allocator);
    var minimal_result = try engines.runMinimal(fork, allocator, code, gas, calldata);
    defer minimal_result.deinit(allocator);

    if (frame_result.status == .revert and frame_result.gas_left == 0 and frame_result.output.len == 0 and minimal_result.status == .halt) {
        minimal_result.status = .revert;
    }
    if (!same(jit_result, frame_result)) {
        report(fork, code, gas, "x86-64 JIT", jit_result, frame_result);
        return error.JitDisagreesWithFrame;
    }
    if (!same(minimal_result, frame_result)) {
        report(fork, code, gas, "MinimalEvm", minimal_result, frame_result);
        return error.MinimalEvmDisagreesWithFrame;
    }
    return frame_result.status;
}

fn arity(op: u8) u8 {
    return switch (op) {
        0x08, 0x09 => 3,
        0x15, 0x19, 0x1E => 1,
        else => 2,
    };
}

/// For each op: push its operands (the first on top), run it, and store the
/// result in its own memory word; then return all words. With `dynamic`, an
/// operand is read from calldata word `k` instead of being a constant, so
/// the backend cannot fold it.
fn appendOps(program: *support.Asm, ops: []const u8, dynamic: bool) !void {
    for (ops, 0..) |op, index| {
        var k = arity(op);
        while (k > 0) : (k -= 1) {
            // Operand k-1 lives in calldata word k-1.
            if (dynamic) try program.op(&.{ 0x60, (k - 1) * 32, 0x35 }) else try program.op(&.{ 0x60, (k - 1) * 32, 0x35, 0x80, 0x50 });
        }
        try program.op(&.{op});
        try program.push(index * 32);
        try program.op(&.{0x52});
    }
    try program.push(ops.len * 32);
    try program.push(0);
    try program.op(&.{0xF3});
}

/// As `appendOps`, with every operand a PUSH constant.
fn appendConstOps(program: *support.Asm, ops: []const u8, values: [3]u256) !void {
    for (ops, 0..) |op, index| {
        var k = arity(op);
        while (k > 0) : (k -= 1) try program.push(values[k - 1]);
        try program.op(&.{op});
        try program.push(index * 32);
        try program.op(&.{0x52});
    }
    try program.push(ops.len * 32);
    try program.push(0);
    try program.op(&.{0xF3});
}

fn calldataOf(values: [3]u256) [96]u8 {
    var bytes: [96]u8 = undefined;
    for (values, 0..) |value, index| std.mem.writeInt(u256, bytes[index * 32 ..][0..32], value, .big);
    return bytes;
}

test "x86_64 differential: arithmetic, comparison and bitwise ops on edge operands" {
    const allocator = testing.allocator;
    const ops = [_]u8{
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0B,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19,
        0x1A,
    };
    var dynamic = support.Asm{ .allocator = allocator };
    defer dynamic.deinit();
    try appendOps(&dynamic, &ops, true);
    const dynamic_code = try dynamic.finish();
    inline for (engines.forks) |fork| {
        for (operands, 0..) |a, i| {
            for (operands, 0..) |b, j| {
                const values = [3]u256{ a, b, operands[(i + 2 * j + 3) % operands.len] };
                const calldata = calldataOf(values);
                try testing.expectEqual(Status.success, try expectAgreement(fork, allocator, dynamic_code, 1_000_000, &calldata));
                if ((i + j) % 3 != 0) continue;
                var constant = support.Asm{ .allocator = allocator };
                defer constant.deinit();
                try appendConstOps(&constant, &ops, values);
                try testing.expectEqual(Status.success, try expectAgreement(fork, allocator, try constant.finish(), 1_000_000, &.{}));
            }
        }
    }
}

test "x86_64 differential: shifts exist from Constantinople and CLZ from Osaka" {
    const allocator = testing.allocator;
    var shifts = support.Asm{ .allocator = allocator };
    defer shifts.deinit();
    try appendOps(&shifts, &.{ 0x1B, 0x1C, 0x1D }, true);
    const shift_code = try shifts.finish();
    var clz = support.Asm{ .allocator = allocator };
    defer clz.deinit();
    try appendOps(&clz, &.{0x1E}, true);
    const clz_code = try clz.finish();
    inline for (engines.forks) |fork| {
        const has_shifts = comptime fork.isAtLeast(.CONSTANTINOPLE);
        const has_clz = comptime fork.isAtLeast(.OSAKA);
        for (operands) |shift| {
            for ([_]u256{ 1, sign_bit, max_u256, 0x1234_5678_9ABC_DEF0 << 100 }) |value| {
                const calldata = calldataOf(.{ shift, value, 0 });
                const status = try expectAgreement(fork, allocator, shift_code, 100_000, &calldata);
                try testing.expectEqual(if (has_shifts) Status.success else Status.halt, status);
                var constant = support.Asm{ .allocator = allocator };
                defer constant.deinit();
                try appendConstOps(&constant, &.{ 0x1B, 0x1C, 0x1D }, .{ shift, value, 0 });
                const folded = try expectAgreement(fork, allocator, try constant.finish(), 100_000, &.{});
                try testing.expectEqual(if (has_shifts) Status.success else Status.halt, folded);
            }
            const calldata = calldataOf(.{ shift, 0, 0 });
            const status = try expectAgreement(fork, allocator, clz_code, 100_000, &calldata);
            try testing.expectEqual(if (has_clz) Status.success else Status.halt, status);
        }
        for (0..256) |bit| {
            if (!has_clz and bit % 64 != 0) continue;
            const calldata = calldataOf(.{ @as(u256, 1) << @intCast(bit), 0, 0 });
            _ = try expectAgreement(fork, allocator, clz_code, 100_000, &calldata);
        }
    }
}

test "x86_64 differential: EXP byte gas is 10 before Spurious Dragon and 50 from it" {
    const allocator = testing.allocator;
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    try appendOps(&program, &.{0x0A}, true);
    const code = try program.finish();
    inline for (engines.forks) |fork| {
        for ([_]u256{ 0, 1, 255, 256, 1 << 64, max_u256 }) |exponent| {
            for ([_]u256{ 0, 2, 3, max_u256 }) |base| {
                const calldata = calldataOf(.{ base, exponent, 0 });
                for ([_]u64{ 10, 40, 80, 400, 2000, 100_000 }) |gas| {
                    _ = try expectAgreement(fork, allocator, code, gas, &calldata);
                }
            }
        }
    }
}

test "x86_64 differential: memory, hashing, calldata and both return paths" {
    const allocator = testing.allocator;
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    // mem[0] = calldata[0]; mem[64] = constant; mem[95] = byte;
    // mem[100] = mload(31); mem[160] = keccak(mem[0..100]);
    // mem[192] = calldatasize; mem[224] = calldata[x]; mem[x] = mload(x + 1);
    // mem8[x] = 0x7A; mem[256] = msize; RETURN or REVERT by calldata[64].
    try program.op(&.{ 0x60, 0, 0x35, 0x60, 0, 0x52 });
    try program.push(0x1122334455667788_99AABBCCDDEEFF00_0123456789ABCDEF_FEDCBA9876543210);
    try program.op(&.{ 0x60, 64, 0x52, 0x60, 0xEE, 0x60, 95, 0x53 });
    try program.op(&.{ 0x60, 31, 0x51, 0x60, 100, 0x52 });
    try program.op(&.{ 0x60, 100, 0x60, 0, 0x20, 0x60, 160, 0x52 });
    try program.op(&.{ 0x36, 0x60, 192, 0x52 });
    try program.op(&.{ 0x60, 32, 0x35, 0x35, 0x60, 224, 0x52 });
    try program.op(&.{ 0x60, 32, 0x35, 0x80, 0x60, 1, 0x01, 0x51, 0x90, 0x52 });
    try program.op(&.{ 0x60, 0x7A, 0x60, 32, 0x35, 0x53 });
    try program.op(&.{ 0x59, 0x61, 0x01, 0x00, 0x52 });
    try program.op(&.{ 0x60, 64, 0x35 });
    try program.pushLabel(0);
    try program.op(&.{ 0x57, 0x59, 0x60, 0, 0xF3 });
    try program.mark(0);
    try program.op(&.{ 0x60, 99, 0x60, 3, 0x00 });
    const code = try program.finish();
    inline for (engines.forks) |fork| {
        const has_revert = comptime fork.isAtLeast(.BYZANTIUM);
        // The final opcode is REVERT where the fork has it.
        var revert_code: [256]u8 = undefined;
        @memcpy(revert_code[0..code.len], code);
        if (has_revert) revert_code[code.len - 1] = 0xFD;
        const forked = revert_code[0..code.len];
        for ([_]u256{ 0, 5, 63, 64, 65, 96, 300, 1 << 20, 1 << 64, max_u256 }) |offset| {
            for ([_]u256{ 0, 1 }) |branch| {
                var calldata: [100]u8 = undefined;
                for (&calldata, 0..) |*byte, index| byte.* = @intCast(index * 7 + 1 & 0xFF);
                std.mem.writeInt(u256, calldata[32..64], offset, .big);
                std.mem.writeInt(u256, calldata[64..96], branch, .big);
                for ([_]u64{ 60, 150, 300, 1000, 100_000, 5_000_000 }) |gas| {
                    _ = try expectAgreement(fork, allocator, forked, gas, &calldata);
                }
            }
        }
    }
}

test "x86_64 differential: MCOPY exists from Cancun and PUSH0 from Shanghai" {
    const allocator = testing.allocator;
    // PUSH32 x PUSH1 0 MSTORE; MCOPY(dest, src, len) from calldata; return 128.
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    try program.push(0xA0A1A2A3A4A5A6A7_B0B1B2B3B4B5B6B7_C0C1C2C3C4C5C6C7_D0D1D2D3D4D5D6D7);
    try program.op(&.{ 0x60, 0, 0x52, 0x60, 64, 0x35, 0x60, 32, 0x35, 0x60, 0, 0x35, 0x5E, 0x60, 128, 0x60, 0, 0xF3 });
    const code = try program.finish();
    inline for (engines.forks) |fork| {
        for ([_][3]u256{ .{ 1, 0, 32 }, .{ 0, 1, 31 }, .{ 40, 3, 60 }, .{ 0, 0, 0 }, .{ max_u256, 0, 0 }, .{ 0, 0, 1 << 64 }, .{ 1 << 40, 0, 1 } }) |args| {
            const calldata = calldataOf(args);
            const status = try expectAgreement(fork, allocator, code, 100_000, &calldata);
            if (comptime !fork.isAtLeast(.CANCUN)) try testing.expectEqual(Status.halt, status);
        }
        const push0 = try expectAgreement(fork, allocator, &.{ 0x5F, 0x5F, 0x52, 0x60, 32, 0x5F, 0xF3 }, 1000, &.{});
        try testing.expectEqual(if (comptime fork.isAtLeast(.SHANGHAI)) Status.success else Status.halt, push0);
    }
}

const fibonacci = [_]u8{
    0x60, 0x00, 0x60, 0x01, 0x60, 0x0A, 0x5B, 0x80, 0x15, 0x60, 0x18, 0x57, 0x60, 0x01,
    0x90, 0x03, 0x91, 0x81, 0x01, 0x90, 0x91, 0x60, 0x06, 0x56, 0x5B, 0x50, 0x60, 0x00,
    0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
};

test "x86_64 differential: fibonacci and factorial loops agree at every gas value" {
    const allocator = testing.allocator;
    // acc = 1; n = calldata[0]; while (n != 0) { acc *= n; n -= 1 }; return acc
    var factorial = support.Asm{ .allocator = allocator };
    defer factorial.deinit();
    try factorial.op(&.{ 0x60, 1, 0x60, 0, 0x35 });
    try factorial.mark(0);
    try factorial.op(&.{ 0x80, 0x15 });
    try factorial.pushLabel(1);
    try factorial.op(&.{ 0x57, 0x80, 0x91, 0x02, 0x90, 0x60, 1, 0x90, 0x03 });
    try factorial.pushLabel(0);
    try factorial.op(&.{0x56});
    try factorial.mark(1);
    try factorial.op(&.{ 0x50, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xF3 });
    const factorial_code = try factorial.finish();
    var calldata: [32]u8 = undefined;
    std.mem.writeInt(u256, &calldata, 7, .big);
    inline for (engines.forks) |fork| {
        var gas: u64 = 0;
        var done = false;
        while (!done) : (gas += 1) {
            done = try expectAgreement(fork, allocator, &fibonacci, gas, &.{}) == .success;
        }
        gas = 0;
        done = false;
        while (!done) : (gas += 1) {
            done = try expectAgreement(fork, allocator, factorial_code, gas, &calldata) == .success;
        }
        std.mem.writeInt(u256, &calldata, 60, .big);
        try testing.expectEqual(Status.success, try expectAgreement(fork, allocator, factorial_code, 1_000_000, &calldata));
        std.mem.writeInt(u256, &calldata, 7, .big);
    }
}

test "x86_64 differential: static and dynamic jumps, taken and not taken, valid and invalid" {
    const allocator = testing.allocator;
    // 0: PUSH1 0 CALLDATALOAD JUMP
    // 4: JUMPDEST PUSH1 64 CALLDATALOAD PUSH1 32 CALLDATALOAD JUMPI PUSH1 7 <ret>
    // L: JUMPDEST PUSH1 9 <ret>
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    const ret = [_]u8{ 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xF3 };
    try program.op(&.{ 0x60, 0, 0x35, 0x56 });
    try program.mark(0);
    try program.op(&.{ 0x60, 64, 0x35, 0x60, 32, 0x35, 0x57, 0x60, 7 });
    try program.op(&ret);
    try program.mark(1);
    try program.op(&.{ 0x60, 9 });
    try program.op(&ret);
    const code = try program.finish();
    const second: u256 = program.labels[1].?;
    const targets = [_]u256{ 0, 3, 4, 5, second - 1, second, second + 1, code.len, 1 << 16, 1 << 64, sign_bit + 4, max_u256 };
    inline for (engines.forks) |fork| {
        for (targets) |first| {
            for (targets) |next| {
                for ([_]u256{ 0, 1, 1 << 128 }) |condition| {
                    const calldata = calldataOf(.{ first, next, condition });
                    for ([_]u64{ 5, 12, 30, 1000 }) |gas| {
                        _ = try expectAgreement(fork, allocator, code, gas, &calldata);
                    }
                }
            }
        }
        // Static jumps to a JUMPDEST, a non-JUMPDEST and push data.
        for ([_][]const u8{
            &.{ 0x60, 0x04, 0x56, 0xFE, 0x5B, 0x00 },
            &.{ 0x60, 0x03, 0x56, 0xFE, 0x5B, 0x00 },
            &.{ 0x60, 0x5B, 0x60, 0x01, 0x56 },
            &.{ 0x60, 0x01, 0x60, 0x06, 0x57, 0x00, 0x5B, 0x00 },
            &.{ 0x60, 0x01, 0x60, 0x05, 0x57, 0x00, 0x5B, 0x00 },
            &.{ 0x60, 0x00, 0x60, 0x05, 0x57, 0x00, 0x5B, 0x00 },
        }) |static_code| {
            _ = try expectAgreement(fork, allocator, static_code, 1000, &.{});
        }
    }
}

test "x86_64 differential: comparisons fused into JUMPI" {
    const allocator = testing.allocator;
    inline for (engines.forks) |fork| {
        for ([_]u8{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15 }) |op| {
            for (0..3) |negations| {
                var program = support.Asm{ .allocator = allocator };
                defer program.deinit();
                if (op != 0x15) try program.op(&.{ 0x60, 32, 0x35 });
                try program.op(&.{ 0x60, 0, 0x35, op });
                for (0..negations) |_| try program.op(&.{0x15});
                try program.pushLabel(0);
                try program.op(&.{ 0x57, 0x60, 1, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xF3 });
                try program.mark(0);
                try program.op(&.{ 0x60, 2, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xF3 });
                const code = try program.finish();
                for ([_]u256{ 0, 1, 1 << 64, sign_bit, max_u256 }) |a| {
                    for ([_]u256{ 0, 1, 1 << 64, sign_bit, max_u256 }) |b| {
                        const calldata = calldataOf(.{ a, b, 0 });
                        try testing.expectEqual(Status.success, try expectAgreement(fork, allocator, code, 10_000, &calldata));
                    }
                }
            }
        }
    }
}

test "x86_64 differential: stack underflow and overflow" {
    const allocator = testing.allocator;
    inline for (engines.forks) |fork| {
        for ([_][]const u8{
            &.{ 0x01, 0x00 },
            &.{ 0x60, 0x01, 0x01, 0x00 },
            &.{ 0x60, 0x01, 0x80, 0x91, 0x00 },
            &.{ 0x60, 0x01, 0x60, 0x02, 0x60, 0x03, 0x08, 0x50, 0x50, 0x00 },
            &.{0x50},
            &.{0x56},
            &.{ 0x60, 0x01, 0x57 },
        }) |code| {
            try testing.expectEqual(Status.halt, try expectAgreement(fork, allocator, code, 10_000, &.{}));
        }
        // JUMPDEST CALLDATASIZE PUSH1 0 JUMP: overflows on the 1025th push,
        // or runs out of gas first.
        const grow = [_]u8{ 0x5B, 0x36, 0x60, 0x00, 0x56 };
        for ([_]u64{ 100, 11_000, 12_287, 12_288, 12_289, 1_000_000 }) |gas| {
            try testing.expectEqual(Status.halt, try expectAgreement(fork, allocator, &grow, gas, &.{}));
        }
        // 1024 pushes in one block fit exactly.
        var pushes: [1026]u8 = @splat(0x36);
        pushes[1024] = 0x00;
        try testing.expectEqual(Status.success, try expectAgreement(fork, allocator, pushes[0..1025], 10_000, &.{}));
        pushes[1024] = 0x36;
        pushes[1025] = 0x00;
        try testing.expectEqual(Status.halt, try expectAgreement(fork, allocator, &pushes, 10_000, &.{}));
    }
}

/// Appends a random program over the pure subset: operands are constants
/// or calldata words, values pass through memory at small offsets, and the
/// program returns its top stack item and a hash of memory.
fn randomProgram(random: std.Random, allocator: std.mem.Allocator, code: *std.ArrayList(u8), options: jit.Options) !void {
    const binary = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0A, 0x0B, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1A, 0x1B, 0x1C, 0x1D };
    var height: usize = 0;
    for (0..random.intRangeAtMost(usize, 4, 50)) |_| {
        const choice = random.uintLessThan(u8, 100);
        if (height < 2 or choice < 25) {
            if (random.boolean()) {
                const width = random.intRangeAtMost(u8, 1, 32);
                try code.append(allocator, 0x5F + width);
                for (0..width) |_| try code.append(allocator, random.int(u8));
            } else {
                try code.appendSlice(allocator, &.{ 0x60, random.uintLessThan(u8, 5) * 32, 0x35 });
            }
            height += 1;
        } else if (choice < 58) {
            const op = binary[random.uintLessThan(usize, binary.len)];
            const gated = op >= 0x1B and op <= 0x1D and !options.shifts;
            try code.append(allocator, if (gated) 0x01 else op);
            height -= 1;
        } else if (choice < 68) {
            try code.append(allocator, if (random.boolean()) 0x15 else 0x19);
        } else if (choice < 78 and height < 40) {
            try code.append(allocator, 0x80 + random.uintLessThan(u8, @intCast(@min(height, 16))));
            height += 1;
        } else if (choice < 88) {
            try code.append(allocator, 0x90 + random.uintLessThan(u8, @intCast(@min(height - 1, 16))));
        } else if (choice < 92 and height >= 3) {
            try code.append(allocator, if (random.boolean()) 0x08 else 0x09);
            height -= 2;
        } else if (choice < 96) {
            try code.appendSlice(allocator, &.{ 0x60, random.uintLessThan(u8, 90), 0x52, 0x60, random.uintLessThan(u8, 90), 0x51 });
        } else {
            // MSTORE8, then GAS or MSIZE in place of the stored value.
            try code.appendSlice(allocator, &.{ 0x60, random.uintLessThan(u8, 90), 0x53, if (random.boolean()) 0x5A else 0x59 });
        }
    }
    // mem[128] = top; mem[160] = keccak(mem[0..128]); return mem[128..192].
    try code.appendSlice(allocator, &.{ 0x60, 128, 0x52, 0x60, 128, 0x60, 0, 0x20, 0x60, 160, 0x52, 0x60, 64, 0x60, 128, 0xF3 });
}

test "x86_64 differential: seeded random programs agree in the JIT, Frame and MinimalEvm" {
    const allocator = testing.allocator;
    inline for (engines.forks, 0..) |fork, fork_index| {
        var prng = std.Random.DefaultPrng.init(0xB2_0000 + fork_index);
        const random = prng.random();
        var successes: usize = 0;
        for (0..120) |_| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            try randomProgram(random, allocator, &code, engines.optionsFor(fork));
            var calldata: [160]u8 = undefined;
            random.bytes(&calldata);
            if (random.boolean()) @memset(calldata[0..28], 0);
            if (random.boolean()) @memset(calldata[32..56], 0);
            const gas: u64 = if (random.uintLessThan(u8, 8) == 0) random.uintLessThan(u64, 2000) else 5_000_000;
            if (try expectAgreement(fork, allocator, code.items, gas, &calldata) == .success) successes += 1;
        }
        try testing.expect(successes > 60);
    }
}

test "x86_64 differential: multi-segment control flow, jump table, EXP, MCOPY and CLZ across forks and starved gas" {
    const allocator = testing.allocator;
    // Dispatch on calldata[0] (0=EXP loop, 1=MCOPY, 2=CLZ, else=fallback) via a dynamic jump table
    // stored in memory, exercising multi-segment blocks, dynamic JUMP, and fork-gated opcodes.
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();

    // Store jump table targets in memory[0..96]: [0]=L0, [32]=L1, [64]=L2.
    try program.pushLabel(0);
    try program.op(&.{ 0x60, 0x00, 0x52 });
    try program.pushLabel(1);
    try program.op(&.{ 0x60, 0x20, 0x52 });
    try program.pushLabel(2);
    try program.op(&.{ 0x60, 0x40, 0x52 });

    // idx = calldata[0] % 3; target = mload(idx * 32); JUMP target
    try program.op(&.{ 0x60, 0x03, 0x60, 0x00, 0x35, 0x06, 0x60, 0x20, 0x02, 0x51, 0x56 });

    // L0: Bounded EXP + accumulation loop (n = (calldata[32] % 5) + 1)
    try program.mark(0);
    try program.op(&.{ 0x60, 0x01, 0x60, 0x05, 0x60, 0x20, 0x35, 0x06, 0x60, 0x01, 0x01 }); // acc=1, n
    try program.mark(3);
    try program.op(&.{ 0x80, 0x15 });
    try program.pushLabel(4);
    try program.op(&.{0x57});
    // acc = acc + (calldata[64] ** n)
    try program.op(&.{ 0x80, 0x60, 0x40, 0x35, 0x0A, 0x91, 0x01, 0x90 });
    try program.op(&.{ 0x60, 0x01, 0x90, 0x03 });
    try program.pushLabel(3);
    try program.op(&.{0x56});
    try program.mark(4);
    try program.op(&.{ 0x50, 0x60, 0x60, 0x52, 0x60, 0x20, 0x60, 0x60, 0xF3 });

    // L1: Overlapping MCOPY (fork-gated: Cancun+)
    try program.mark(1);
    try program.op(&.{
        0x60, 0x20, 0x35, 0x60, 0x80, 0x52, // mem[128] = calldata[32]
        0x60, 0x40, 0x35, 0x60, 0xA0, 0x52, // mem[160] = calldata[64]
        0x60, 0x2A, 0x60, 0x83, 0x60, 0x80, 0x5E, // MCOPY(128, 131, 42)
        0x60, 0x40, 0x60, 0x80, 0xF3,
    });

    // L2: CLZ + XOR (fork-gated: Osaka+)
    try program.mark(2);
    try program.op(&.{
        0x60, 0x20, 0x35, 0x1E, // CLZ(calldata[32])
        0x60, 0x40, 0x35, 0x1E, // CLZ(calldata[64])
        0x18, 0x60, 0x60, 0x52,
        0x60, 0x20, 0x60, 0x60,
        0xF3,
    });

    const code = try program.finish();
    inline for (engines.forks) |fork| {
        for ([_]u256{ 0, 1, 2 }) |branch| {
            const calldata = calldataOf(.{ branch, 0x0000_0000_0000_0001_0000_0000_0000_0003, 0x0000_0000_0000_0000_0000_0000_0000_00FF });
            // Starved gas sweep + comfortable gas
            for ([_]u64{ 0, 15, 45, 90, 180, 350, 700, 1500, 100_000 }) |gas| {
                const status = try expectAgreement(fork, allocator, code, gas, &calldata);
                if (gas == 100_000) {
                    if (branch == 1 and comptime !fork.isAtLeast(.CANCUN)) {
                        try testing.expectEqual(Status.halt, status);
                    } else if (branch == 2 and comptime !fork.isAtLeast(.OSAKA)) {
                        try testing.expectEqual(Status.halt, status);
                    } else {
                        try testing.expectEqual(Status.success, status);
                    }
                }
            }
        }
    }
}

test "x86_64 differential: deep register pressure, DUP/SWAP, spills and carry chains" {
    const allocator = testing.allocator;
    // Load 24 distinct full-width 256-bit words from calldata (forcing heavy spilling),
    // exercise DUP1..DUP16, SWAP1..SWAP16, and multi-word carry-propagating ADD/SUB/MUL chains.
    var calldata: [24 * 32]u8 = undefined;
    for (0..24) |idx| {
        const base: u256 = (@as(u256, 0xFFFF_FFFF_FFFF_FFFF) << 192) |
            (@as(u256, 0xFFFF_FFFF_FFFF_FFFF) << 128) |
            (@as(u256, 0xFFFF_FFFF_FFFF_FFFF) << 64) |
            @as(u256, 0xFFFF_FFFF_FFFF_FF00 + idx);
        const val: u256 = if ((idx & 1) == 0) base else (@as(u256, idx + 1) << @intCast((idx * 11) % 240)) | 1;
        std.mem.writeInt(u256, calldata[idx * 32 ..][0..32], val, .big);
    }

    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();

    for (0..24) |idx| {
        try program.push(idx * 32);
        try program.op(&.{0x35});
    }
    // Exercise every DUP1..DUP16 and SWAP1..SWAP16 interleaved with carry-heavy ADD/SUB/MUL.
    for (0..16) |k| {
        const dup_op: u8 = @intCast(0x80 + k);
        const swap_op: u8 = @intCast(0x90 + k);
        const arith_op: u8 = switch (k % 3) {
            0 => 0x01, // ADD (carry chain)
            1 => 0x03, // SUB (borrow chain)
            else => 0x02, // MUL (cross-limb carries)
        };
        try program.op(&.{ dup_op, swap_op, arith_op });
    }
    // Collapse remaining stack items via ADD/XOR/SUB into one word and return it.
    for (0..23) |k| {
        const fold_op: u8 = switch (k % 3) {
            0 => 0x01,
            1 => 0x18,
            else => 0x03,
        };
        try program.op(&.{fold_op});
    }
    try program.op(&.{ 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 });
    const code = try program.finish();

    inline for (engines.forks) |fork| {
        for ([_]u64{ 50, 200, 1_000_000 }) |gas| {
            _ = try expectAgreement(fork, allocator, code, gas, &calldata);
        }
    }
}

test "x86_64 differential: internal calls mix static jumps with a polymorphic return" {
    const allocator = testing.allocator;
    inline for (.{ false, true }) |open_entry| {
        var builder = call_programs.Builder{ .allocator = allocator };
        defer builder.deinit();
        _ = try call_programs.fixed(&builder, open_entry);
        const code = try builder.finish();
        const kinds = jit.analysis.kindTable(engines.optionsFor(.OSAKA));
        const mode = try call_programs.modeOf(jit.analysis, allocator, code, &kinds);
        try testing.expectEqual(if (open_entry) call_programs.Mode.any else call_programs.Mode.mixed, mode);
        inline for (engines.forks) |fork| {
            var options = engines.optionsFor(fork);
            options.call_scan = true;
            for ([_]u256{ 0, 4, code.len, max_u256 }) |target| {
                for ([_]u256{ 0, 7, max_u256 }) |x| {
                    const calldata = calldataOf(.{ x, target & 1, target });
                    for ([_]u64{ 0, 40, 90, 130, 180, 250, 100_000 }) |gas| {
                        _ = try expectAgreementWith(fork, allocator, code, gas, &calldata, options);
                    }
                }
            }
            const calldata = calldataOf(.{ 5, 1, 4 });
            const status = try expectAgreementWith(fork, allocator, code, 100_000, &calldata, options);
            try testing.expectEqual(Status.success, status);
        }
    }
}

test "x86_64 differential: seeded random internal-call programs agree in every jump mode" {
    const allocator = testing.allocator;
    inline for (engines.forks, 0..) |fork, fork_index| {
        var prng = std.Random.DefaultPrng.init(0xCA11_8600 + fork_index);
        const random = prng.random();
        const kinds = jit.analysis.kindTable(engines.optionsFor(fork));
        var modes = [_]usize{ 0, 0, 0 };
        var successes: usize = 0;
        for (0..48) |_| {
            var builder = call_programs.Builder{ .allocator = allocator };
            defer builder.deinit();
            var generator = call_programs.Random{ .builder = &builder, .random = random };
            try generator.build();
            const code = try builder.finish();
            modes[@backingInt(try call_programs.modeOf(jit.analysis, allocator, code, &kinds))] += 1;
            var calldata: [64]u8 = undefined;
            random.bytes(&calldata);
            if (random.boolean()) @memset(calldata[32..64], 0);
            const gas: u64 = if (random.uintLessThan(u8, 4) == 0) random.uintLessThan(u64, 3000) else 400_000;
            // With the scan, and without it: every JUMPDEST a jump-table destination.
            inline for (.{ true, false }) |call_scan| {
                var options = engines.optionsFor(fork);
                options.call_scan = call_scan;
                const status = try expectAgreementWith(fork, allocator, code, gas, &calldata, options);
                successes += @intFromBool(call_scan and status == .success);
            }
        }
        try testing.expect(modes[@backingInt(call_programs.Mode.mixed)] >= 8);
        try testing.expect(modes[@backingInt(call_programs.Mode.any)] >= 2);
        try testing.expect(successes >= 16);
    }
}
