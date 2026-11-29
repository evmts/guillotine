//! The `ExitCode.fallback` contract of `RunGuard` (src/jit/compiler.zig): a
//! fallback restores gas, stack pointer, memory length, memory cost and the
//! output range, so a call entered with an empty stack and no memory can be
//! re-executed by an interpreter as if the JIT had never run.

const std = @import("std");
const jit = @import("jit");
const support = @import("support.zig").Support(jit);

const testing = std.testing;
const ExitCode = jit.ExitCode;
const Frame = jit.Frame;
const JitContext = jit.JitContext;

const fallback_code: u32 = @backingInt(ExitCode.fallback);

// a=0 b=1 n=32; loop: (a, b) = (b, a + b) n times; MSTORE a; RETURN 32 bytes.
const fibonacci = [_]u8{
    0x60, 0x00, 0x60, 0x01, 0x60, 0x20, 0x5B, 0x80, 0x15, 0x60, 0x18, 0x57,
    0x60, 0x01, 0x90, 0x03, 0x91, 0x81, 0x01, 0x90, 0x91, 0x60, 0x06, 0x56,
    0x5B, 0x50, 0x50, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
};

fn expectEntryState(ctx: *const JitContext, gas: i64) !void {
    try testing.expectEqual(gas, ctx.gas_remaining);
    try testing.expectEqual(ctx.stack_base, ctx.stack_ptr);
    try testing.expectEqual(@as(usize, 0), ctx.memory_len);
    try testing.expectEqual(@as(u64, 0), ctx.memory_cost);
    try testing.expectEqual(@as(usize, 0), ctx.output_offset);
    try testing.expectEqual(@as(usize, 0), ctx.output_len);
    try testing.expectEqual(fallback_code, ctx.exit_code);
}

test "a budget fallback leaves a fresh call re-executable with identical results" {
    const allocator = testing.allocator;
    var loaded = (try support.Loaded.init(allocator, &fibonacci, .{})).?;
    defer loaded.deinit();
    var fresh = try support.runReference(allocator, &fibonacci, 1_000_000, &.{}, .{});
    defer fresh.deinit(allocator);
    try testing.expectEqual(ExitCode.return_ok, fresh.code);

    // Each budget stops the native code at a different point of the loop.
    for ([_]u64{ 0, 1, 3, 4, 50, 100, 262 }) |budget| {
        const frame = try allocator.create(Frame);
        defer allocator.destroy(frame);
        frame.init(1_000_000, &.{}, &jit.default_helpers);
        defer frame.deinit();
        frame.ctx.instruction_budget = budget;
        try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
        try expectEntryState(&frame.ctx, 1_000_000);

        // The host's interpreter now runs the call on the very same context.
        const exit = try support.reference.run(allocator, frame, &fibonacci, .{});
        var replayed = try support.Outcome.capture(allocator, frame, exit);
        defer replayed.deinit(allocator);
        try testing.expectEqual(fresh.code, replayed.code);
        try testing.expectEqual(fresh.gas, replayed.gas);
        try testing.expectEqualSlices(u256, fresh.stack, replayed.stack);
        try testing.expectEqualSlices(u8, fresh.memory, replayed.memory);
        try testing.expectEqualSlices(u8, fresh.output, replayed.output);
    }

    // With exactly the instructions the call executes, the JIT finishes.
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(1_000_000, &.{}, &jit.default_helpers);
    defer frame.deinit();
    // Blocks: 3 setup, 32 turns of 5 + 10, the last check of 5, 8 to return.
    frame.ctx.instruction_budget = 3 + 32 * 15 + 5 + 8;
    try testing.expectEqual(ExitCode.return_ok, try loaded.run(&frame.ctx));
    try testing.expectEqual(fresh.gas, frame.ctx.gas_remaining);
    frame.ctx.helpers.memory_free(&frame.ctx);
    frame.init(1_000_000, &.{}, &jit.default_helpers);
    frame.ctx.instruction_budget = 3 + 32 * 15 + 5 + 8 - 1;
    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
}

test "a budget fallback after memory writes hides them from the re-execution" {
    const allocator = testing.allocator;
    // JUMPDEST PUSH32 ff..ff MSIZE MSTORE PUSH0 JUMP: appends a word per turn.
    const code = [_]u8{ 0x5B, 0x7F } ++ @as([32]u8, @splat(0xFF)) ++ [_]u8{ 0x59, 0x52, 0x5F, 0x56 };
    var loaded = (try support.Loaded.init(allocator, &code, .{})).?;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(1_000_000, &.{}, &jit.default_helpers);
    defer frame.deinit();
    frame.ctx.instruction_budget = 6 * 40;
    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
    try expectEntryState(&frame.ctx, 1_000_000);
    try testing.expect(frame.ctx.memory_cap >= 39 * 32);
    try testing.expectEqual(@as(u8, 0xFF), frame.ctx.memory_ptr.?[0]);

    // PUSH1 64 MLOAD: the re-execution expands memory and must read zeros.
    const exit = try support.reference.run(allocator, frame, &.{ 0x60, 0x40, 0x51, 0x00 }, .{});
    try testing.expectEqual(ExitCode.stop, exit);
    try testing.expectEqualSlices(u256, &.{0}, frame.stackItems());
    for (frame.memory()) |byte| try testing.expectEqual(@as(u8, 0), byte);
}

const RefusingHost = struct {
    fn grow(ctx: *JitContext, new_len: usize) callconv(.c) u32 {
        if (new_len > 4096) return fallback_code;
        return jit.helpers.memoryGrow(ctx, new_len);
    }
};

test "a host that refuses to grow memory causes a clean fallback" {
    const allocator = testing.allocator;
    var table = jit.default_helpers;
    table.memory_grow = &RefusingHost.grow;
    // PUSH1 7 PUSH0 MSTORE (fits) ; PUSH1 9 PUSH2 0x2000 MSTORE (refused) ; STOP
    const code = [_]u8{ 0x60, 0x07, 0x5F, 0x52, 0x60, 0x09, 0x61, 0x20, 0x00, 0x52, 0x00 };
    var loaded = (try support.Loaded.init(allocator, &code, .{})).?;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(50_000, &.{}, &table);
    defer frame.deinit();
    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
    try expectEntryState(&frame.ctx, 50_000);

    // With the default grower the same code finishes.
    var done = try support.expectSame(allocator, &code, 50_000, &.{}, .{});
    defer done.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, done.code);
}

test "a missing KECCAK256 helper falls back before any native code runs" {
    const allocator = testing.allocator;
    var table = jit.default_helpers;
    table.keccak256 = null;
    // PUSH1 1 PUSH0 MSTORE PUSH1 32 PUSH0 KECCAK256 STOP
    const code = [_]u8{ 0x60, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0x20, 0x00 };
    var loaded = (try support.Loaded.init(allocator, &code, .{})).?;
    defer loaded.deinit();
    try testing.expect(loaded.assembly.uses_keccak);
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(1000, &.{}, &table);
    defer frame.deinit();
    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
    try expectEntryState(&frame.ctx, 1000);
    try testing.expectEqual(@as(usize, 0), frame.ctx.memory_cap);
}

test "replayed exceptional halts fall back with the entry state, normal exits do not" {
    const allocator = testing.allocator;
    const replay = jit.Options{ .replay_exceptional_halts = true };
    const Case = struct { code: []const u8, gas: i64 };
    const cases = [_]Case{
        .{ .code = &.{ 0x60, 0x01, 0x5F, 0x52, 0xFE }, .gas = 1000 }, // invalid opcode after MSTORE
        .{ .code = &.{ 0x60, 0x01, 0x5F, 0x52, 0x01 }, .gas = 1000 }, // stack underflow
        .{ .code = &.{ 0x60, 0x01, 0x5F, 0x52, 0x60, 0x03, 0x56 }, .gas = 1000 }, // invalid jump
        .{ .code = &.{ 0x60, 0x01, 0x5F, 0x52, 0x5F, 0x5F, 0x01 }, .gas = 14 }, // out of gas mid-run
        .{ .code = &.{ 0x60, 0x01, 0x5F, 0x52 }, .gas = -1 }, // negative gas on entry
    };
    for (cases) |case| {
        var loaded = (try support.Loaded.init(allocator, case.code, replay)).?;
        defer loaded.deinit();
        const frame = try allocator.create(Frame);
        defer allocator.destroy(frame);
        frame.init(case.gas, &.{}, &jit.default_helpers);
        defer frame.deinit();
        try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
        try expectEntryState(&frame.ctx, case.gas);
    }

    var loaded = (try support.Loaded.init(allocator, &.{ 0x60, 0x01, 0x5F, 0x52, 0x00 }, replay)).?;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(1000, &.{}, &jit.default_helpers);
    defer frame.deinit();
    try testing.expectEqual(ExitCode.stop, try loaded.run(&frame.ctx));
    try testing.expectEqual(@as(usize, 32), frame.ctx.memory_len);
    try testing.expectEqual(@as(i64, 1000 - 11), frame.ctx.gas_remaining);
}

test "a fallback from a non-empty entry restores the stack pointer and memory accounting" {
    const allocator = testing.allocator;
    // POP POP PUSH1 5 PUSH1 6 PUSH1 1 PUSH2 0x0100 MSTORE ; 12: JUMPDEST PUSH1 12 JUMP
    const code = [_]u8{ 0x50, 0x50, 0x60, 0x05, 0x60, 0x06, 0x60, 0x01, 0x61, 0x01, 0x00, 0x52, 0x5B, 0x60, 0x0C, 0x56 };
    var loaded = (try support.Loaded.init(allocator, &code, .{})).?;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(1_000_000, &.{}, &jit.default_helpers);
    defer frame.deinit();
    try frame.push(111);
    try frame.push(222);
    try testing.expectEqual(@as(u32, 0), jit.helpers.expand(&frame.ctx, 0, 64));
    const entry = frame.ctx;
    frame.ctx.instruction_budget = 1000;

    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
    try testing.expectEqual(entry.gas_remaining, frame.ctx.gas_remaining);
    try testing.expectEqual(entry.stack_ptr, frame.ctx.stack_ptr);
    try testing.expectEqual(@as(usize, 2), frame.stackItems().len);
    try testing.expectEqual(@as(usize, 64), frame.ctx.memory_len);
    try testing.expectEqual(entry.memory_cost, frame.ctx.memory_cost);
    try testing.expectEqual(@as(usize, 0), frame.ctx.output_len);
    try testing.expectEqual(fallback_code, frame.ctx.exit_code);
}

test "run validates the context and handles negative gas" {
    const allocator = testing.allocator;
    var loaded = (try support.Loaded.init(allocator, &.{ 0x60, 0x01, 0x00 }, .{})).?;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(-5, &.{}, &jit.default_helpers);
    defer frame.deinit();
    try testing.expectEqual(ExitCode.out_of_gas, try loaded.run(&frame.ctx));
    try testing.expectEqual(@as(i64, 0), frame.ctx.gas_remaining);
    try testing.expectEqual(@as(u32, @backingInt(ExitCode.out_of_gas)), frame.ctx.exit_code);

    frame.ctx.stack_ptr = frame.ctx.stack_base + 1;
    try testing.expectError(error.InvalidContext, loaded.run(&frame.ctx));
    frame.ctx.stack_ptr = frame.ctx.stack_base;
    frame.ctx.memory_len = 31;
    try testing.expectError(error.InvalidContext, loaded.run(&frame.ctx));
    frame.ctx.memory_len = 32;
    try testing.expectError(error.InvalidContext, loaded.run(&frame.ctx));
    frame.ctx.memory_len = 0;
    frame.ctx.memory_cost = 3;
    try testing.expectError(error.InvalidContext, loaded.run(&frame.ctx));
    frame.ctx.memory_cost = 0;
    frame.ctx.memory_cap = 64;
    try testing.expectError(error.InvalidContext, loaded.run(&frame.ctx));
    frame.ctx.memory_cap = 0;
    frame.ctx.gas_remaining = 100;
    try testing.expectEqual(ExitCode.stop, try loaded.run(&frame.ctx));
}

test "the instruction budget interrupts a loop with gas remaining" {
    const allocator = testing.allocator;
    var loaded = (try support.Loaded.init(allocator, &.{ 0x5b, 0x5f, 0x56 }, .{})).?;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(1000, &.{}, &jit.default_helpers);
    defer frame.deinit();
    frame.ctx.instruction_budget = 3;
    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
    try testing.expectEqual(@as(usize, 0), frame.stackItems().len);
    try testing.expectEqual(@as(i64, 1000), frame.ctx.gas_remaining);
}
