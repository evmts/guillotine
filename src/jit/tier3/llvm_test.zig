//! Tier 3 tests that need LLVM: compiled only when `llvm.enabled`.
//!
//! Each program runs as LLVM code and as Tier 2 code on identical frames; the
//! two must agree on the exit code, the gas left, the stack, the memory and
//! the output. Broader coverage comes from `test/jit`, where every program
//! of the execution and differential suites also runs through this backend.

const std = @import("std");
const root = @import("../root.zig");
const llvm = @import("root.zig");

const testing = std.testing;
const Engine = llvm.Engine;

const Outcome = struct {
    code: root.ExitCode,
    gas: i64,
    stack: []u256,
    memory: []u8,
    output: []u8,

    fn deinit(self: *Outcome) void {
        testing.allocator.free(self.stack);
        testing.allocator.free(self.memory);
        testing.allocator.free(self.output);
    }
};

fn runProgram(program: *const root.Program, gas: i64, calldata: []const u8) !Outcome {
    const frame = try testing.allocator.create(root.Frame);
    defer testing.allocator.destroy(frame);
    frame.init(gas, calldata, &root.default_helpers);
    defer frame.deinit();
    const code = try program.run(&frame.ctx);
    return .{
        .code = code,
        .gas = frame.ctx.gas_remaining,
        .stack = try testing.allocator.dupe(u256, frame.stackItems()),
        .memory = try testing.allocator.dupe(u8, frame.memory()),
        .output = try testing.allocator.dupe(u8, frame.output()),
    };
}

/// Runs `code` in both native tiers and requires identical results.
fn expectTiersAgree(engine: *Engine, code: []const u8, gas: i64, calldata: []const u8) !Outcome {
    const options = root.Options{ .clz = true };
    var tier2 = (try root.compile(testing.allocator, code, options)).?;
    defer tier2.deinit();
    const compiled = (try engine.compile(code, options)).?;
    defer engine.free(compiled);
    const tier3 = llvm.programOf(compiled, false);
    var want = try runProgram(&tier2, gas, calldata);
    defer want.deinit();
    var got = try runProgram(&tier3, gas, calldata);
    errdefer got.deinit();
    try testing.expectEqual(want.code, got.code);
    try testing.expectEqual(want.gas, got.gas);
    if (want.code.isExceptional()) return got;
    try testing.expectEqualSlices(u256, want.stack, got.stack);
    try testing.expectEqualSlices(u8, want.memory, got.memory);
    try testing.expectEqualSlices(u8, want.output, got.output);
    return got;
}

test "llvm: straight-line arithmetic returns through memory" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // PUSH1 3, PUSH1 4, ADD, PUSH1 5, MUL, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
    const code = [_]u8{ 0x60, 0x03, 0x60, 0x04, 0x01, 0x60, 0x05, 0x02, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    var out = try expectTiersAgree(engine, &code, 100_000, &.{});
    defer out.deinit();
    try testing.expectEqual(root.ExitCode.return_ok, out.code);
    try testing.expectEqual(@as(u8, 35), out.output[31]);
}

test "llvm: a counted loop with carried stack items agrees at every gas value" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // PUSH1 0 (acc), PUSH1 20 (i)
    // JUMPDEST(4): DUP1 ISZERO PUSH1 exit JUMPI; DUP1 SWAP2 ADD SWAP1; PUSH1 1 SWAP1 SUB; PUSH1 4 JUMP
    // JUMPDEST(exit): POP PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
    const code = [_]u8{
        0x60, 0x00, 0x60, 0x14, 0x5B, 0x80, 0x15, 0x60, 0x16, 0x57,
        0x80, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x60, 0x04,
        0x56, 0x00, 0x5B, 0x50, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3,
    };
    var gas: i64 = 0;
    while (gas < 1400) : (gas += 1) {
        var out = try expectTiersAgree(engine, &code, gas, &.{});
        out.deinit();
    }
    var out = try expectTiersAgree(engine, &code, 100_000, &.{});
    defer out.deinit();
    try testing.expectEqual(root.ExitCode.return_ok, out.code);
    try testing.expectEqual(@as(u8, 210), out.output[31]);
}

test "llvm: dynamic jumps reach valid destinations and reject invalid ones" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // PUSH0 CALLDATALOAD JUMP; JUMPDEST(3) PUSH1 1 PUSH0 MSTORE STOP; JUMPDEST(9) PUSH1 2 PUSH0 MSTORE STOP
    const code = [_]u8{ 0x5F, 0x35, 0x56, 0x5B, 0x60, 0x01, 0x5F, 0x52, 0x00, 0x5B, 0x60, 0x02, 0x5F, 0x52, 0x00 };
    var target: u8 = 0;
    while (target < 20) : (target += 1) {
        var calldata: [32]u8 = @splat(0);
        calldata[31] = target;
        var out = try expectTiersAgree(engine, &code, 100_000, &calldata);
        defer out.deinit();
        const valid = target == 3 or target == 9;
        try testing.expectEqual(if (valid) root.ExitCode.stop else root.ExitCode.invalid_jump, out.code);
    }
}

test "llvm: division, shifts, BYTE, SIGNEXTEND and CLZ match Tier 2 on edge operands" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    const max: u256 = std.math.maxInt(u256);
    const operands = [_]u256{ 0, 1, 2, 31, 32, 255, 256, (1 << 63) - 1, 1 << 63, 1 << 64, 1 << 255, max - 1, max };
    const ops = [_]u8{ 0x04, 0x05, 0x06, 0x07, 0x0B, 0x1A, 0x1B, 0x1C, 0x1D, 0x10, 0x12, 0x13 };
    for (ops) |op| {
        for (operands) |second| {
            for (operands) |top| {
                var code: [72]u8 = undefined;
                code[0] = 0x7F;
                std.mem.writeInt(u256, code[1..33], second, .big);
                code[33] = 0x7F;
                std.mem.writeInt(u256, code[34..66], top, .big);
                // op, CLZ, PUSH0, MSTORE, STOP: operands arrive from calldata-free pushes.
                code[66..72].* = .{ op, 0x80, 0x1E, 0x5F, 0x52, 0x00 };
                var out = try expectTiersAgree(engine, &code, 100_000, &.{});
                out.deinit();
            }
        }
    }
}

test "llvm: stack underflow and overflow are caught at block entry" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    const underflow = [_]u8{ 0x01, 0x00 };
    var out = try expectTiersAgree(engine, &underflow, 1000, &.{});
    out.deinit();
    // JUMPDEST PUSH0 PUSH0 JUMP: pushes one net item per iteration until the stack is full.
    const overflow = [_]u8{ 0x5B, 0x5F, 0x5F, 0x56 };
    var out2 = try expectTiersAgree(engine, &overflow, 1_000_000, &.{});
    defer out2.deinit();
    try testing.expectEqual(root.ExitCode.stack_overflow, out2.code);
}

test "llvm: loop variables kept on the EVM stack never touch the in-memory stack" {
    const engine = try Engine.create(std.heap.c_allocator, .{ .preserve_stack = false });
    defer engine.destroy();
    // PUSH1 0 (acc), PUSH1 20 (i)
    // JUMPDEST(4): DUP1 SWAP2 ADD SWAP1; PUSH1 1 SWAP1 SUB; DUP1 PUSH1 4 JUMPI
    // POP PUSH0 MSTORE STOP
    const code = [_]u8{
        0x60, 0x00, 0x60, 0x14, 0x5B, 0x80, 0x91, 0x01, 0x90, 0x60,
        0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x5F, 0x52,
        0x00,
    };
    const options = root.Options{ .instruction_budget = false };
    const text = (try engine.printIr(testing.allocator, &code, options, true)).?;
    defer testing.allocator.free(text);
    // Both loop variables are phis. Stack slots are the only 32-byte-aligned
    // accesses, and the contract's function has none: the cold MSTORE helper
    // call after the loop writes its operands in the out-of-line function.
    const main_end = std.mem.indexOf(u8, text, "define internal") orelse text.len;
    const main = text[0..main_end];
    try testing.expect(std.mem.count(u8, main, "phi i256") >= 2);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, main, "align 32"));
    try testing.expect(std.mem.indexOf(u8, text, "define internal i64 @slow_store") != null);

    var agreed = try expectTiersAgree(engine, &code, 100_000, &.{});
    defer agreed.deinit();
    try testing.expectEqual(root.ExitCode.stop, agreed.code);
    try testing.expectEqual(@as(u8, 210), agreed.memory[31]);
}

test "llvm: a static jump into a block that needs more stack than exists underflows" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // PUSH1 4, JUMP, STOP, JUMPDEST, DUP16, ADD, STOP: the target reads 16 items of an empty stack.
    const code = [_]u8{ 0x60, 0x04, 0x56, 0x00, 0x5B, 0x8F, 0x01, 0x00 };
    var out = try expectTiersAgree(engine, &code, 100_000, &.{});
    defer out.deinit();
    try testing.expectEqual(root.ExitCode.stack_underflow, out.code);
}

/// The counted loop of the tests above: sums 20..1 into memory word 0.
const loop_code = [_]u8{
    0x60, 0x00, 0x60, 0x14, 0x5B, 0x80, 0x91, 0x01, 0x90, 0x60,
    0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x5F, 0x52,
    0x00,
};

fn expectLoopResult(program: *const root.Program) !void {
    var out = try runProgram(program, 100_000, &.{});
    defer out.deinit();
    try testing.expectEqual(root.ExitCode.stop, out.code);
    try testing.expectEqual(@as(u8, 210), out.memory[31]);
}

test "llvm: JitCache swaps a hot Tier 2 program to LLVM code on the calling thread" {
    var cache = try root.JitCache.init(testing.allocator, .{
        .capacity = 4,
        .hot_threshold = 1,
        .tier3 = .{ .mode = .sync, .threshold = 2 },
    });
    defer cache.deinit();
    const hash: [32]u8 = @splat(0x11);
    const first = (try cache.lookup(&hash, &loop_code)).?;
    const tier2_entry = first.entry;
    try expectLoopResult(first);
    try testing.expectEqual(@as(u64, 0), cache.tier3_stats.installed);
    _ = try cache.lookup(&hash, &loop_code);
    const hot = (try cache.lookup(&hash, &loop_code)).?;
    // The same `Program` now enters different code: one pointer changed.
    try testing.expectEqual(first, hot);
    try testing.expectEqual(@as(u64, 1), cache.tier3_stats.installed);
    try testing.expect(hot.entry != tier2_entry);
    try expectLoopResult(hot);
    try testing.expect(cache.isConsistent());
}

test "llvm: JitCache upgrades in the background while Tier 2 code keeps running" {
    var cache = try root.JitCache.init(testing.allocator, .{
        .capacity = 4,
        .hot_threshold = 1,
        .tier3 = .{ .mode = .background, .threshold = 1, .workers = 2 },
    });
    defer cache.deinit();
    const hash: [32]u8 = @splat(0x22);
    const first = (try cache.lookup(&hash, &loop_code)).?;
    const tier2_entry = first.entry;
    // This lookup queues the job; the program it returns still runs.
    const queued = (try cache.lookup(&hash, &loop_code)).?;
    try expectLoopResult(queued);
    cache.settleTier3();
    try testing.expectEqual(@as(u64, 1), cache.tier3_stats.installed);
    const upgraded = (try cache.lookup(&hash, &loop_code)).?;
    try testing.expectEqual(first, upgraded);
    try testing.expect(upgraded.entry != tier2_entry);
    try expectLoopResult(upgraded);
}

test "llvm: a background result whose entry was evicted is freed, not installed" {
    var cache = try root.JitCache.init(testing.allocator, .{
        .capacity = 1,
        .hot_threshold = 1,
        .tier3 = .{ .mode = .background, .threshold = 1, .workers = 1 },
    });
    defer cache.deinit();
    const hash: [32]u8 = @splat(0x33);
    _ = try cache.lookup(&hash, &loop_code);
    _ = try cache.lookup(&hash, &loop_code);
    // A second contract takes the only slot before the job is collected.
    const other: [32]u8 = @splat(0x44);
    const stop = [_]u8{0x00};
    _ = try cache.lookup(&other, &stop);
    cache.settleTier3();
    try testing.expectEqual(@as(u64, 0), cache.tier3_stats.installed);
    try testing.expectEqual(@as(u64, 1), cache.tier3_stats.stale);
    try testing.expect(cache.isConsistent());
}

test "llvm: standalone mode compiles with LLVM on admission and maps no Tier 2 code" {
    var cache = try root.JitCache.init(testing.allocator, .{
        .capacity = 4,
        .hot_threshold = 1,
        .tier3 = .{ .standalone = true },
    });
    defer cache.deinit();
    const hash: [32]u8 = @splat(0x55);
    const program = (try cache.lookup(&hash, &loop_code)).?;
    try testing.expectEqual(@as(usize, 0), program.mem.bytes.len);
    try testing.expectEqual(@as(u64, 1), cache.tier3_stats.installed);
    try expectLoopResult(program);
}

test "llvm: an internal call returns through its guessed destination at every gas value" {
    const engine = try Engine.create(std.heap.c_allocator, .{ .guess_jumps = true });
    defer engine.destroy();
    // square(5), then square of that, each returning to a pushed address:
    //  0: PUSH1 7, PUSH1 5, PUSH1 21, JUMP
    //  7: JUMPDEST, PUSH1 14, SWAP1, PUSH1 21, JUMP
    // 14: JUMPDEST, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
    // 21: JUMPDEST, DUP1, MUL, SWAP1, JUMP
    const code = [_]u8{
        0x60, 0x07, 0x60, 0x05, 0x60, 0x15, 0x56, 0x5B, 0x60, 0x0E,
        0x90, 0x60, 0x15, 0x56, 0x5B, 0x5F, 0x52, 0x60, 0x20, 0x5F,
        0xF3, 0x5B, 0x80, 0x02, 0x90, 0x56,
    };
    var gas: i64 = 0;
    while (gas < 120) : (gas += 1) {
        var out = try expectTiersAgree(engine, &code, gas, &.{});
        out.deinit();
    }
    var out = try expectTiersAgree(engine, &code, 100_000, &.{});
    defer out.deinit();
    try testing.expectEqual(root.ExitCode.return_ok, out.code);
    try testing.expectEqual(@as(u256, 625), std.mem.readInt(u256, out.output[0..32], .big));
}

test "llvm: a destination that matches no guess still goes through the dispatch" {
    const engine = try Engine.create(std.heap.c_allocator, .{ .guess_jumps = true });
    defer engine.destroy();
    // The JUMP at 20 takes whatever is on top. Pushed constants (11 and 19)
    // reach it and become guesses; the calldata word read at 16 reaches it
    // too and matches a guess, another JUMPDEST, or nothing.
    //  0: PUSH1 32, CALLDATALOAD, PUSH1 14, JUMPI
    //  6: PUSH1 11, PUSH1 19, JUMP
    // 11: JUMPDEST, PUSH1 1
    // 14: JUMPDEST, PUSH0, CALLDATALOAD, PUSH1 19
    // 19: JUMPDEST, JUMP
    const code = [_]u8{
        0x60, 0x20, 0x35, 0x60, 0x0E, 0x57, 0x60, 0x0B, 0x60, 0x13,
        0x56, 0x5B, 0x60, 0x01, 0x5B, 0x5F, 0x35, 0x60, 0x13, 0x5B,
        0x56,
    };
    var target: u8 = 0;
    while (target < 24) : (target += 1) {
        inline for (.{ 0, 1 }) |second| {
            var calldata: [64]u8 = @splat(0);
            calldata[31] = target;
            calldata[63] = second;
            var out = try expectTiersAgree(engine, &code, 100_000, &calldata);
            out.deinit();
        }
    }
}
