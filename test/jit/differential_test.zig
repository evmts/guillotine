//! Fixed regression programs run in the JIT, Frame and MinimalEvm; the three
//! must agree on status, gas left and output for every fork in
//! `engines.forks`. See `engines.zig` for how each implementation is driven.

const std = @import("std");
const jit = @import("jit_evm.zig").jit;
const support = @import("support.zig").Support(jit);
const engines = @import("engines.zig");
const call_programs = @import("call_programs.zig");

const testing = std.testing;
const Status = engines.Status;

const max_u256: u256 = std.math.maxInt(u256);
const sign_bit: u256 = 1 << 255;

const operands = [_]u256{ 0, 1, 2, 31, 32, 255, 256, (1 << 64) - 1, 1 << 64, 1 << 128, sign_bit - 1, sign_bit, max_u256 - 1, max_u256 };

fn arity(op: u8) u8 {
    return switch (op) {
        0x08, 0x09 => 3,
        0x15, 0x19, 0x1E => 1,
        else => 2,
    };
}

/// For each op: push its operands (`a` on top), run it, and store the result
/// in its own memory word. Returns all words.
fn appendOps(program: *support.Asm, ops: []const u8, a: u256, b: u256, c: u256) !void {
    for (ops, 0..) |op, index| {
        if (arity(op) == 3) try program.push(c);
        if (arity(op) >= 2) try program.push(b);
        try program.push(a);
        try program.op(&.{op});
        try program.push(index * 32);
        try program.op(&.{0x52});
    }
    try program.push(ops.len * 32);
    try program.push(0);
    try program.op(&.{0xF3});
}

test "differential: arithmetic, comparison and bitwise ops on edge operands" {
    const allocator = testing.allocator;
    const ops = [_]u8{
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0B,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19,
        0x1A,
    };
    inline for (engines.forks) |fork| {
        for (operands, 0..) |a, i| {
            for (operands, 0..) |b, j| {
                var program = support.Asm{ .allocator = allocator };
                defer program.deinit();
                try appendOps(&program, &ops, a, b, operands[(i + 2 * j + 3) % operands.len]);
                const status = try engines.expectAgreementOnCode(fork, allocator, try program.finish(), 1_000_000, &.{});
                try testing.expectEqual(Status.success, status);
            }
        }
    }
}

test "differential: shifts exist from Constantinople and CLZ from Osaka" {
    const allocator = testing.allocator;
    inline for (engines.forks) |fork| {
        for (operands) |shift| {
            for ([_]u256{ 1, sign_bit, max_u256, 0x1234_5678_9ABC_DEF0 << 100 }) |value| {
                var shifts = support.Asm{ .allocator = allocator };
                defer shifts.deinit();
                try appendOps(&shifts, &.{ 0x1B, 0x1C, 0x1D }, shift, value, 0);
                const shift_status = try engines.expectAgreementOnCode(fork, allocator, try shifts.finish(), 100_000, &.{});
                const has_shifts = comptime fork.isAtLeast(.CONSTANTINOPLE);
                try testing.expectEqual(if (has_shifts) Status.success else Status.halt, shift_status);
            }
            var clz = support.Asm{ .allocator = allocator };
            defer clz.deinit();
            try appendOps(&clz, &.{0x1E}, shift, 0, 0);
            const clz_status = try engines.expectAgreementOnCode(fork, allocator, try clz.finish(), 100_000, &.{});
            try testing.expectEqual(if (comptime fork.isAtLeast(.OSAKA)) Status.success else Status.halt, clz_status);
        }
    }
}

test "differential: EXP byte gas is 10 before Spurious Dragon and 50 from it" {
    const allocator = testing.allocator;
    const exponents = [_]u256{ 0, 1, 0xFF, 0x100, 0xFFFF, 1 << 64, (1 << 248) - 1, 1 << 248, max_u256 };
    inline for (engines.forks) |fork| {
        const byte_gas: u64 = if (comptime fork.isAtLeast(.SPURIOUS_DRAGON)) 50 else 10;
        try testing.expectEqual(byte_gas, engines.optionsFor(fork).exp_byte_gas);
        for (exponents) |exponent| {
            var program = support.Asm{ .allocator = allocator };
            defer program.deinit();
            try appendOps(&program, &.{0x0A}, 3, exponent, 0);
            const code = try program.finish();
            var loaded = (try support.Loaded.init(allocator, code, engines.optionsFor(fork))).?;
            defer loaded.deinit();

            // PUSH exponent, PUSH base, EXP, PUSH 0, MSTORE (+3 memory), PUSH 32, PUSH 0, RETURN.
            const bytes: u64 = jit.helpers.exponentBytes(exponent);
            const cost = 3 + 3 + 10 + byte_gas * bytes + 3 + 3 + 3 + 3 + 3;
            var exact = try engines.runJit(allocator, &loaded, cost, &.{});
            defer exact.deinit(allocator);
            try testing.expectEqual(Status.success, exact.status);
            try testing.expectEqual(@as(u64, 0), exact.gas_left);

            // Both sides of the static charge, the dynamic charge and the total.
            const dynamic = 16 + byte_gas * bytes;
            for ([_]u64{ 0, 15, 16, dynamic - 1, dynamic, dynamic + 1, cost - 1, cost, cost + 1 }) |gas| {
                const status = try engines.expectAgreement(fork, allocator, &loaded, code, gas, &.{});
                try testing.expectEqual(if (gas >= cost) Status.success else Status.halt, status);
            }
        }
    }
}

test "differential: memory, hashing, calldata and both return paths" {
    const allocator = testing.allocator;
    const calldata = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF } ++ @as([40]u8, @splat(0x5A));
    const programs = [_][]const u8{
        // MSTORE 0, MSTORE8 40, MLOAD 9, MSIZE, MSTORE 64, RETURN 0..96
        &.{ 0x64, 0x11, 0x22, 0x33, 0x44, 0x55, 0x60, 0x00, 0x52, 0x60, 0xEE, 0x60, 0x28, 0x53, 0x60, 0x09, 0x51, 0x59, 0x01, 0x60, 0x40, 0x52, 0x60, 0x60, 0x60, 0x00, 0xF3 },
        // KECCAK256 of memory 0..64 after two stores, returned
        &.{ 0x60, 0x07, 0x60, 0x00, 0x52, 0x60, 0x09, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 },
        // KECCAK256 of the empty range at a huge offset
        &([_]u8{ 0x60, 0x00, 0x7F } ++ @as([32]u8, @splat(0xFF)) ++ [_]u8{ 0x20, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 }),
        // CALLDATASIZE, CALLDATALOAD 0, 2, 30, 100 stored and returned
        &.{ 0x36, 0x60, 0x00, 0x52, 0x60, 0x00, 0x35, 0x60, 0x20, 0x52, 0x60, 0x02, 0x35, 0x60, 0x40, 0x52, 0x60, 0x1E, 0x35, 0x60, 0x60, 0x52, 0x60, 0x64, 0x35, 0x60, 0x80, 0x52, 0x60, 0xA0, 0x60, 0x00, 0xF3 },
        // RETURN with size 0 at a huge offset: no expansion
        &([_]u8{ 0x60, 0x00, 0x7F } ++ @as([32]u8, @splat(0xFF)) ++ [_]u8{0xF3}),
        // RETURN of 5 bytes at offset 1000: expansion only
        &.{ 0x60, 0x05, 0x61, 0x03, 0xE8, 0xF3 },
        // MLOAD at an offset that cannot be paid for
        &.{ 0x63, 0xFF, 0xFF, 0xFF, 0xFF, 0x51, 0x00 },
        // MSTORE8 at 2^64: beyond any memory
        &.{ 0x60, 0x01, 0x68, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0x53, 0x00 },
        // GAS before and after an expansion, MSIZE, PC
        &.{ 0x5A, 0x60, 0x00, 0x52, 0x5A, 0x60, 0x20, 0x52, 0x59, 0x60, 0x40, 0x52, 0x58, 0x60, 0x60, 0x52, 0x60, 0x80, 0x60, 0x00, 0xF3 },
    };
    inline for (engines.forks) |fork| {
        for (programs) |code| {
            for ([_]u64{ 100_000, 60, 25, 9 }) |gas| {
                _ = try engines.expectAgreementOnCode(fork, allocator, code, gas, &calldata);
            }
        }
        // REVERT with data: a revert from Byzantium, an invalid opcode before.
        const revert = [_]u8{ 0x60, 0x2A, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xFD };
        const status = try engines.expectAgreementOnCode(fork, allocator, &revert, 1000, &.{});
        try testing.expectEqual(if (comptime fork.isAtLeast(.BYZANTIUM)) Status.revert else Status.halt, status);
        _ = try engines.expectAgreementOnCode(fork, allocator, &revert, 17, &.{});
        // REVERT(0, 0) that ends with exactly no gas left.
        _ = try engines.expectAgreementOnCode(fork, allocator, &.{ 0x60, 0x00, 0x60, 0x00, 0xFD }, 6, &.{});
    }
}

test "differential: MCOPY exists from Cancun and PUSH0 from Shanghai" {
    const allocator = testing.allocator;
    // MSTORE 0; MCOPY dest 33 src 0 size 40; MCOPY size 0 at a huge offset; RETURN 0..96
    const mcopy = [_]u8{0x7F} ++ @as([32]u8, @splat(0xA7)) ++
        [_]u8{ 0x60, 0x00, 0x52, 0x60, 0x28, 0x60, 0x00, 0x60, 0x21, 0x5E } ++
        [_]u8{ 0x60, 0x00, 0x63, 0xFF, 0xFF, 0xFF, 0xFF, 0x80, 0x5E, 0x60, 0x60, 0x60, 0x00, 0xF3 };
    // PUSH0 PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
    const push0 = [_]u8{ 0x5F, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    inline for (engines.forks) |fork| {
        for ([_]u64{ 100_000, 40, 30, 20 }) |gas| {
            const status = try engines.expectAgreementOnCode(fork, allocator, &mcopy, gas, &.{});
            if (comptime !fork.isAtLeast(.CANCUN)) try testing.expectEqual(Status.halt, status);
            if (gas == 100_000 and comptime fork.isAtLeast(.CANCUN)) try testing.expectEqual(Status.success, status);
        }
        const status = try engines.expectAgreementOnCode(fork, allocator, &push0, 1000, &.{});
        try testing.expectEqual(if (comptime fork.isAtLeast(.SHANGHAI)) Status.success else Status.halt, status);
    }
}

// n = calldata word 0; a=0 b=1; loop n times (a, b) = (b, a + b); return a.
const fibonacci = [_]u8{
    0x60, 0x00, 0x60, 0x01, 0x60, 0x00, 0x35, 0x5B, 0x80, 0x15, 0x60, 0x19, 0x57, 0x60,
    0x01, 0x90, 0x03, 0x91, 0x81, 0x01, 0x90, 0x91, 0x60, 0x07, 0x56, 0x5B, 0x50, 0x50,
    0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
};

test "differential: a static-jump loop agrees at every gas value" {
    const allocator = testing.allocator;
    const calldata = @as([31]u8, @splat(0)) ++ [_]u8{6};
    inline for (.{ engines.Hardfork.TANGERINE_WHISTLE, engines.Hardfork.CANCUN }) |fork| {
        var loaded = (try support.Loaded.init(allocator, &fibonacci, engines.optionsFor(fork))).?;
        defer loaded.deinit();
        try testing.expectEqual(@as(usize, 0), loaded.assembly.tableLen());
        var full = try engines.runJit(allocator, &loaded, 100_000, &calldata);
        defer full.deinit(allocator);
        try testing.expectEqual(@as(u256, 8), std.mem.readInt(u256, full.output[0..32], .big));
        const cost = 100_000 - full.gas_left;
        var successes: usize = 0;
        for (0..cost + 3) |gas| {
            const status = try engines.expectAgreement(fork, allocator, &loaded, &fibonacci, gas, &calldata);
            try testing.expectEqual(if (gas >= cost) Status.success else Status.halt, status);
            successes += @intFromBool(status == .success);
        }
        try testing.expectEqual(@as(usize, 3), successes);
    }
}

// Computed dispatch: target = 13 + 7 * (calldata word 0), then JUMP.
// 13: JUMPDEST PUSH1 0xA1 JUMP(33)   20: JUMPDEST PUSH1 0xB2 JUMP(33)
// 27: JUMPDEST PUSH1 0xC3 JUMP(33)   33: JUMPDEST PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN
// Selectors 0..2 return their constant; 3 lands on a PUSH, 4 on RETURN, more is out of range.
const dispatch = [_]u8{
    0x60, 0x00, 0x35, 0x60, 0x07, 0x02, 0x60, 0x0D, 0x01, 0x56, 0xFE, 0xFE, 0xFE,
    0x5B, 0x60, 0xA1, 0x60, 0x21, 0x56, 0xFE, 0x5B, 0x60, 0xB2, 0x60, 0x21, 0x56,
    0xFE, 0x5B, 0x60, 0xC3, 0x60, 0x21, 0x56, 0x5B, 0x60, 0x00, 0x52, 0x60, 0x20,
    0x60, 0x00, 0xF3,
};

test "differential: dynamic jumps to every destination, valid and invalid, at every gas value" {
    const allocator = testing.allocator;
    inline for (.{ engines.Hardfork.SPURIOUS_DRAGON, engines.Hardfork.OSAKA }) |fork| {
        var loaded = (try support.Loaded.init(allocator, &dispatch, engines.optionsFor(fork))).?;
        defer loaded.deinit();
        // The table ends at the last JUMPDEST (pc 33).
        try testing.expectEqual(@as(usize, 34 * 4), loaded.assembly.tableLen());

        // A direct dynamic jump to every byte offset, past the end included.
        // 13, 20 and 27 return; 33 is a JUMPDEST reached with an empty stack.
        var valid: usize = 0;
        for (0..dispatch.len + 4) |target| {
            const direct = [_]u8{ 0x60, @intCast(target), 0x80, 0x50, 0x56 } ++ dispatch[5..].*;
            const status = try engines.expectAgreementOnCode(fork, allocator, &direct, 1000, &.{});
            valid += @intFromBool(status == .success);
        }
        try testing.expectEqual(@as(usize, 3), valid);

        for ([_]u8{ 0, 1, 2, 3, 4, 5, 200 }) |selector| {
            const calldata = @as([31]u8, @splat(0)) ++ [_]u8{selector};
            var full = try engines.runJit(allocator, &loaded, 10_000, &calldata);
            defer full.deinit(allocator);
            const cost = if (full.status == .success) 10_000 - full.gas_left else 60;
            for (0..cost + 2) |gas| _ = try engines.expectAgreement(fork, allocator, &loaded, &dispatch, gas, &calldata);
        }
        // A destination with every limb set.
        const huge = @as([32]u8, @splat(0x40));
        _ = try engines.expectAgreement(fork, allocator, &loaded, &dispatch, 1000, &huge);
    }
}

test "differential: dynamic JUMPI, taken and not taken, to valid and invalid targets" {
    const allocator = testing.allocator;
    // cond = calldata word 0, target = calldata word 1; JUMPI; the fallthrough
    // returns 1 through 15; 12: JUMPDEST pushes 2 and falls into 15.
    const code = [_]u8{
        0x60, 0x00, 0x35, 0x60, 0x20, 0x35, 0x57, 0x60, 0x01, 0x60, 0x0F, 0x56, 0x5B, 0x60,
        0x02, 0x5B, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
    };
    inline for (engines.forks) |fork| {
        var loaded = (try support.Loaded.init(allocator, &code, engines.optionsFor(fork))).?;
        defer loaded.deinit();
        for ([_]u256{ 0, 1, 1 << 64, 1 << 255, max_u256 }) |cond| {
            for ([_]u256{ 0, 6, 12, 13, 15, 24, 25, 1 << 32, 1 << 64, (1 << 192) + 12, max_u256 }) |target| {
                var calldata: [64]u8 = undefined;
                std.mem.writeInt(u256, calldata[0..32], cond, .big);
                std.mem.writeInt(u256, calldata[32..64], target, .big);
                const status = try engines.expectAgreement(fork, allocator, &loaded, &code, 1000, &calldata);
                const lands = cond == 0 or target == 12;
                try testing.expectEqual(if (lands) Status.success else Status.halt, status);
            }
        }
    }
}

test "differential: stack underflow and overflow" {
    const allocator = testing.allocator;
    inline for (.{ engines.Hardfork.TANGERINE_WHISTLE, engines.Hardfork.CONSTANTINOPLE, engines.Hardfork.OSAKA }) |fork| {
        // Every opcode of the subset on an empty stack and on a one-item stack.
        for ([_]u8{ 0x01, 0x08, 0x0A, 0x15, 0x20, 0x35, 0x50, 0x51, 0x52, 0x53, 0x56, 0x57, 0x80, 0x8F, 0x90, 0x9F, 0xF3 }) |op| {
            _ = try engines.expectAgreementOnCode(fork, allocator, &.{ op, 0x00 }, 10_000, &.{});
            _ = try engines.expectAgreementOnCode(fork, allocator, &.{ 0x60, 0x00, op, 0x00 }, 10_000, &.{});
            _ = try engines.expectAgreementOnCode(fork, allocator, &.{ 0x60, 0x01, 0x5B, 0x60, 0x00, op, 0x00 }, 10_000, &.{});
        }
        // 1024 pushes fit; the 1025th overflows, also across a block boundary.
        for ([_]usize{ 1023, 1024, 1025 }) |pushes| {
            for ([_]usize{ 0, 1, 500 }) |split| {
                var code: std.ArrayList(u8) = .empty;
                defer code.deinit(allocator);
                for (0..pushes) |index| {
                    if (index == split and split != 0) try code.append(allocator, 0x5B);
                    try code.appendSlice(allocator, &.{ 0x60, 0x01 });
                }
                try code.append(allocator, 0x00);
                const status = try engines.expectAgreementOnCode(fork, allocator, code.items, 100_000, &.{});
                try testing.expectEqual(if (pushes <= 1024) Status.success else Status.halt, status);
            }
        }
        // A loop that grows the stack until it overflows: JUMPDEST PUSH1 1 PUSH1 0 JUMP.
        const grow = [_]u8{ 0x5B, 0x60, 0x01, 0x60, 0x00, 0x56 };
        try testing.expectEqual(Status.halt, try engines.expectAgreementOnCode(fork, allocator, &grow, 1_000_000, &.{}));
        // DUP16 and SWAP16 with exactly 16 and 17 items.
        for ([_]usize{ 15, 16, 17 }) |items| {
            for ([_]u8{ 0x8F, 0x9F }) |op| {
                var code: std.ArrayList(u8) = .empty;
                defer code.deinit(allocator);
                for (0..items) |index| try code.appendSlice(allocator, &.{ 0x60, @intCast(index) });
                try code.appendSlice(allocator, &.{ op, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 });
                _ = try engines.expectAgreementOnCode(fork, allocator, code.items, 100_000, &.{});
            }
        }
    }
}

test "differential: a fallback hands the call to the interpreters unchanged" {
    const allocator = testing.allocator;
    const calldata = @as([31]u8, @splat(0)) ++ [_]u8{40};
    inline for (.{ engines.Hardfork.TANGERINE_WHISTLE, engines.Hardfork.CANCUN }) |fork| {
        var loaded = (try support.Loaded.init(allocator, &fibonacci, engines.optionsFor(fork))).?;
        defer loaded.deinit();
        const frame = try allocator.create(jit.Frame);
        defer allocator.destroy(frame);
        frame.init(50_000, &calldata, &jit.default_helpers);
        defer frame.deinit();
        frame.ctx.instruction_budget = 100;
        try testing.expectEqual(jit.ExitCode.fallback, try loaded.run(&frame.ctx));
        try testing.expectEqual(@as(i64, 50_000), frame.ctx.gas_remaining);
        try testing.expectEqual(frame.ctx.stack_base, frame.ctx.stack_ptr);
        try testing.expectEqual(@as(usize, 0), frame.ctx.memory_len);

        // The host interprets the call with the gas the context still holds.
        const gas: u64 = @intCast(frame.ctx.gas_remaining);
        var interpreted = try engines.runFrame(fork, allocator, &fibonacci, gas, &calldata);
        defer interpreted.deinit(allocator);
        var minimal = try engines.runMinimal(fork, allocator, &fibonacci, gas, &calldata);
        defer minimal.deinit(allocator);
        try testing.expectEqual(Status.success, interpreted.status);
        try testing.expectEqual(@as(u256, 102334155), std.mem.readInt(u256, interpreted.output[0..32], .big));
        try testing.expectEqual(interpreted.gas_left, minimal.gas_left);
        try testing.expectEqualSlices(u8, interpreted.output, minimal.output);

        // Without the budget cut the JIT reaches the same answer by itself.
        try testing.expectEqual(Status.success, try engines.expectAgreement(fork, allocator, &loaded, &fibonacci, gas, &calldata));
    }
}

test "differential: internal calls mix static jumps with a polymorphic return at every gas value" {
    const allocator = testing.allocator;
    var builder = call_programs.Builder{ .allocator = allocator };
    defer builder.deinit();
    const layout = try call_programs.fixed(&builder, false);
    const code = try builder.finish();

    const kinds = jit.analysis.kindTable(engines.optionsFor(.OSAKA));
    var an: jit.analysis.Analysis = .{ .call_scan = true };
    defer an.deinit(allocator);
    try testing.expect(try jit.analysis.analyze(allocator, code, &kinds, &an));
    try testing.expect(an.has_dynamic_jump);
    try testing.expect(an.resolved_jumps.count() >= 5);
    for (layout.returns) |pc| try testing.expect(an.dynamicDest(an.blocks.items[an.destBlock(pc).?]));
    for ([_]u16{ layout.skip, layout.double, layout.add3 }) |pc| {
        try testing.expect(!an.dynamicDest(an.blocks.items[an.destBlock(pc).?]));
    }

    inline for (engines.forks) |fork| {
        var options = engines.optionsFor(fork);
        options.call_scan = true;
        var loaded = (try support.Loaded.init(allocator, code, options)).?;
        defer loaded.deinit();
        for ([_]u256{ 0, 5, sign_bit + 1, max_u256 }) |x| {
            for ([_]u256{ 0, 1, max_u256 }) |twice| {
                var calldata: [64]u8 = undefined;
                std.mem.writeInt(u256, calldata[0..32], x, .big);
                std.mem.writeInt(u256, calldata[32..64], twice, .big);
                var full = try engines.runJit(allocator, &loaded, 100_000, &calldata);
                defer full.deinit(allocator);
                try testing.expectEqual(Status.success, full.status);
                const doubled = if (twice != 0) x *% 4 else x *% 2;
                try testing.expectEqual(doubled *% 2 +% 3, std.mem.readInt(u256, full.output[0..32], .big));
                const cost = 100_000 - full.gas_left;
                for (0..cost + 2) |gas| {
                    const status = try engines.expectAgreement(fork, allocator, &loaded, code, gas, &calldata);
                    try testing.expectEqual(if (gas >= cost) Status.success else Status.halt, status);
                }
            }
        }
    }
}

test "differential: a computed jump beside internal calls can enter every JUMPDEST" {
    const allocator = testing.allocator;
    var builder = call_programs.Builder{ .allocator = allocator };
    defer builder.deinit();
    _ = try call_programs.fixed(&builder, true);
    const code = try builder.finish();

    const kinds = jit.analysis.kindTable(engines.optionsFor(.OSAKA));
    try testing.expectEqual(call_programs.Mode.any, try call_programs.modeOf(jit.analysis, allocator, code, &kinds));

    inline for (engines.forks) |fork| {
        var options = engines.optionsFor(fork);
        options.call_scan = true;
        var loaded = (try support.Loaded.init(allocator, code, options)).?;
        defer loaded.deinit();
        var successes: usize = 0;
        for (0..code.len + 2) |target| {
            var calldata: [96]u8 = undefined;
            std.mem.writeInt(u256, calldata[0..32], 3, .big);
            std.mem.writeInt(u256, calldata[32..64], target & 1, .big);
            std.mem.writeInt(u256, calldata[64..96], target, .big);
            const status = try engines.expectAgreement(fork, allocator, &loaded, code, 100_000, &calldata);
            successes += @intFromBool(status == .success);
        }
        // Only the JUMPDEST after the computed jump runs the program with a sound stack.
        try testing.expectEqual(@as(usize, 1), successes);
    }
}

test "differential: seeded random internal-call programs agree in every jump mode" {
    const allocator = testing.allocator;
    inline for (engines.forks, 0..) |fork, fork_index| {
        var prng = std.Random.DefaultPrng.init(0xCA11_0000 + fork_index);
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
                var loaded = (try support.Loaded.init(allocator, code, options)) orelse return error.NotCompiled;
                defer loaded.deinit();
                const status = try engines.expectAgreement(fork, allocator, &loaded, code, gas, &calldata);
                successes += @intFromBool(call_scan and status == .success);
            }
        }
        try testing.expect(modes[@backingInt(call_programs.Mode.mixed)] >= 8);
        try testing.expect(modes[@backingInt(call_programs.Mode.any)] >= 2);
        try testing.expect(successes >= 16);
    }
}

test "differential: sparse hash jump table matches reference on valid, colliding, and invalid targets" {
    const allocator = testing.allocator;
    // Build a sparse contract (> 512 bytes, 10 spaced JUMPDESTs) so the JIT selects
    // the open-addressed hash jump table instead of a dense 4*table_len array.
    var code_buf = std.ArrayList(u8).empty;
    defer code_buf.deinit(allocator);
    // PC 0: PUSH1 0; CALLDATALOAD; JUMP
    try code_buf.appendSlice(allocator, &[_]u8{ 0x60, 0x00, 0x35, 0x56 });
    var dest_pcs: [10]usize = undefined;
    for (0..10) |i| {
        // Pad with PUSH32 <zeros> + POP to create sparse gaps between JUMPDESTs.
        try code_buf.append(allocator, 0x7F);
        try code_buf.appendNTimes(allocator, 0x5B, 32); // 0x5B inside PUSH32 data: must NOT be valid JUMPDEST!
        try code_buf.append(allocator, 0x50);
        try code_buf.append(allocator, 0x7F);
        try code_buf.appendNTimes(allocator, 0x00, 32);
        try code_buf.append(allocator, 0x50);
        dest_pcs[i] = code_buf.items.len;
        // JUMPDEST; PUSH1 (i + 1); PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN
        try code_buf.appendSlice(allocator, &[_]u8{
            0x5B, 0x60, @intCast(i + 1), 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
        });
    }
    const code = code_buf.items;
    var loaded = (try support.Loaded.init(allocator, code, engines.optionsFor(.OSAKA))).?;
    defer loaded.deinit();
    // Sparse hash table must be strictly smaller than the old 4 * table_len dense table.
    try testing.expect(loaded.assembly.tableLen() > 0);
    try testing.expect(loaded.assembly.tableLen() < code.len);

    // Every valid JUMPDEST, nearby invalid byte, embedded 0x5B push byte, and out-of-range PC must agree.
    for (dest_pcs) |pc| {
        for ([_]u256{ pc, pc - 1, pc + 1, pc - 40 }) |target| {
            var cd: [32]u8 = undefined;
            std.mem.writeInt(u256, &cd, target, .big);
            _ = try engines.expectAgreement(.OSAKA, allocator, &loaded, code, 10_000, &cd);
        }
    }
    for ([_]u256{ 0, 5, code.len, code.len + 100, std.math.maxInt(u32), max_u256 }) |target| {
        var cd: [32]u8 = undefined;
        std.mem.writeInt(u256, &cd, target, .big);
        _ = try engines.expectAgreement(.OSAKA, allocator, &loaded, code, 10_000, &cd);
    }
}
