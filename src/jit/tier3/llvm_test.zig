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
    try testing.expect(std.mem.indexOf(u8, text, "define internal preserve_mostcc i64 @slow_store") != null);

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

test "llvm: within-capacity inline memory growth matches Tier 2 at every gas value" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // Loop growing memory across 32B -> 64B -> ... -> 512B (within 4096B capacity)
    // using MSTORE, MSTORE8, and MLOAD, then jumping past 4096B (> inline_grow_max_bytes)
    // to exercise both `@grow_mem` inline growth and `@slow_store` fallback.
    //  0: PUSH1 0 (off)
    //  2: JUMPDEST: DUP1 PUSH2 0x0200 GT ISZERO PUSH1 29 JUMPI
    // 12: DUP1 DUP1 MSTORE; DUP1 PUSH1 33 ADD PUSH1 0xAB SWAP1 MSTORE8
    // 23: PUSH1 64 ADD PUSH1 2 JUMP
    // 29: JUMPDEST: POP PUSH2 0x1100 MLOAD PUSH2 0x1100 MSTORE
    // 39: PUSH1 64 PUSH1 0 RETURN
    const code = [_]u8{
        0x60, 0x00, 0x5B, 0x80, 0x61, 0x02, 0x00, 0x11, 0x15, 0x60,
        0x1D, 0x57, 0x80, 0x80, 0x52, 0x80, 0x60, 0x21, 0x01, 0x60,
        0xAB, 0x90, 0x53, 0x60, 0x40, 0x01, 0x60, 0x02, 0x56, 0x5B,
        0x50, 0x61, 0x11, 0x00, 0x51, 0x61, 0x11, 0x00, 0x52, 0x60,
        0x40, 0x60, 0x00, 0xF3,
    };
    var gas: i64 = 0;
    while (gas < 1200) : (gas += 1) {
        var out = try expectTiersAgree(engine, &code, gas, &.{});
        out.deinit();
    }
    var full = try expectTiersAgree(engine, &code, 100_000, &.{});
    defer full.deinit();
    try testing.expectEqual(root.ExitCode.return_ok, full.code);
    try testing.expectEqual(@as(usize, 64), full.output.len);
    try testing.expectEqual(@as(u8, 0xAB), full.output[33]);
}

test "llvm: outlined grow_mem (>32 blocks) matches Tier 2 and respects custom memory_resize" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // Build a >32-block contract (36 JUMPDESTs) so `@grow_mem` stays out-of-line inside `@slow_*`.
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(testing.allocator);
    for (0..36) |_| try code.append(testing.allocator, 0x5B); // JUMPDEST
    // MSTORE at 0 (allocates 4096B cap), MSTORE at 64 (grows inline via @grow_mem),
    // MSTORE8 at 129 (grows inline via @grow_mem), MLOAD at 160 (grows inline via @grow_mem),
    // MSTORE at 0, RETURN 192 bytes.
    try code.appendSlice(testing.allocator, &.{
        0x60, 0x11, 0x5F, 0x52,
        0x60, 0x22, 0x60, 0x40,
        0x52, 0x60, 0x33, 0x60,
        0x81, 0x53, 0x60, 0xA0,
        0x51, 0x5F, 0x52, 0x60,
        0xC0, 0x5F, 0xF3,
    });
    var agreed = try expectTiersAgree(engine, code.items, 100_000, &.{});
    defer agreed.deinit();
    try testing.expectEqual(root.ExitCode.return_ok, agreed.code);
    try testing.expectEqual(@as(u8, 0x22), agreed.output[64 + 31]);
    try testing.expectEqual(@as(u8, 0x33), agreed.output[129]);

    // Verify a non-null `memory_resize` hook bypasses `@grow_mem` and is always invoked.
    const Hook = struct {
        var calls: u32 = 0;
        fn resize(ctx: *root.JitContext, new_len: usize) callconv(.c) u32 {
            calls += 1;
            const rc = root.default_helpers.memory_grow(ctx, new_len);
            if (rc != 0) return rc;
            const ptr = ctx.memory_ptr orelse return @backingInt(root.ExitCode.fallback);
            @memset(ptr[ctx.memory_len..new_len], 0);
            ctx.memory_len = new_len;
            return 0;
        }
    };
    Hook.calls = 0;
    var helpers = root.default_helpers;
    helpers.memory_resize = &Hook.resize;
    const compiled = (try engine.compile(code.items, .{ .clz = true })).?;
    defer engine.free(compiled);
    const tier3 = llvm.programOf(compiled, false);
    const frame = try testing.allocator.create(root.Frame);
    defer testing.allocator.destroy(frame);
    frame.init(100_000, &.{}, &helpers);
    defer frame.deinit();
    const exit = try tier3.run(&frame.ctx);
    try testing.expectEqual(root.ExitCode.return_ok, exit);
    try testing.expect(Hook.calls >= 4);
}

test "llvm: signed-i64 narrow dynamic MUL matches Tier 2 on edge and random operands" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // PUSH1 32 CALLDATALOAD PUSH0 CALLDATALOAD MUL PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
    const code = [_]u8{ 0x60, 0x20, 0x35, 0x5F, 0x35, 0x02, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const options = root.Options{ .clz = true };
    var tier2 = (try root.compile(testing.allocator, &code, options)).?;
    defer tier2.deinit();
    const compiled = (try engine.compile(&code, options)).?;
    defer engine.free(compiled);
    const tier3 = llvm.programOf(compiled, false);

    const max: u256 = std.math.maxInt(u256);
    const neg_min_i64: u256 = max - ((@as(u256, 1) << 63) - 1); // -2^63 in two's complement
    const edges = [_]u256{
        0,
        1,
        max, // -1
        (@as(u256, 1) << 63) - 1, // maxInt(i64)
        @as(u256, 1) << 63, // first unsigned outside signed i64
        neg_min_i64, // minInt(i64)
        neg_min_i64 - 1, // -2^63 - 1 (just outside signed i64)
        (@as(u256, 1) << 64) - 1,
        @as(u256, 1) << 64,
        @as(u256, 1) << 127,
        @as(u256, 1) << 255,
    };
    for (edges) |a| {
        for (edges) |b| {
            var calldata: [64]u8 = undefined;
            std.mem.writeInt(u256, calldata[0..32], a, .big);
            std.mem.writeInt(u256, calldata[32..64], b, .big);
            var want = try runProgram(&tier2, 100_000, &calldata);
            defer want.deinit();
            var got = try runProgram(&tier3, 100_000, &calldata);
            defer got.deinit();
            try testing.expectEqual(want.code, got.code);
            try testing.expectEqual(want.gas, got.gas);
            try testing.expectEqualSlices(u8, want.output, got.output);
            try testing.expectEqual(a *% b, std.mem.readInt(u256, got.output[0..32], .big));
        }
    }
    var prng = std.Random.DefaultPrng.init(0x71e3_0001_5a17_c0de);
    const rand = prng.random();
    for (0..128) |i| {
        const a: u256 = if (i % 2 == 0) @bitCast(@as(i256, rand.int(i64))) else rand.int(u256);
        const b: u256 = if (i % 3 == 0) @bitCast(@as(i256, rand.int(i64))) else rand.int(u256);
        var calldata: [64]u8 = undefined;
        std.mem.writeInt(u256, calldata[0..32], a, .big);
        std.mem.writeInt(u256, calldata[32..64], b, .big);
        var got = try runProgram(&tier3, 100_000, &calldata);
        defer got.deinit();
        try testing.expectEqual(root.ExitCode.return_ok, got.code);
        try testing.expectEqual(a *% b, std.mem.readInt(u256, got.output[0..32], .big));
    }
}

test "llvm: frame-invariant calldata and env loads survive memory growth" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // CALLDATASIZE, PUSH0 CALLDATALOAD, ADD, PUSH1 0 MSTORE (grows mem),
    // CALLDATASIZE, PUSH0 CALLDATALOAD, ADD, PUSH1 32 MSTORE (grows mem),
    // PUSH1 0 MLOAD, PUSH1 32 MLOAD, SUB (must be 0!), PUSH1 64 MSTORE, PUSH1 32 PUSH1 64 RETURN
    const code = [_]u8{
        0x36, 0x5F, 0x35, 0x01, 0x5F, 0x52,
        0x36, 0x5F, 0x35, 0x01, 0x60, 0x20,
        0x52, 0x5F, 0x51, 0x60, 0x20, 0x51,
        0x03, 0x60, 0x40, 0x52, 0x60, 0x20,
        0x60, 0x40, 0xF3,
    };
    var calldata: [40]u8 = @splat(0x42);
    var out = try expectTiersAgree(engine, &code, 100_000, &calldata);
    defer out.deinit();
    try testing.expectEqual(root.ExitCode.return_ok, out.code);
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, out.output[0..32], .big));
}

test "llvm: multi-caller internal subroutine emits proven_mph dense jump table and matches Tier 2" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // Shared helper at end: JUMPDEST(sub), PUSH1 1, ADD, SWAP1, JUMP.
    // Call it from 6 distinct sparse call sites so `jump_scan` proves 6 return PCs
    // and `emitProvenMph` builds a `@proven_mph` dense jump table.
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(testing.allocator);
    try code.appendSlice(testing.allocator, &.{ 0x60, 0x00 }); // initial acc = 0
    const num_calls = 6;
    // Each call site is: PUSH2 ret_pc (3), SWAP1 (1), PUSH2 sub_pc (3), JUMP (1), JUMPDEST (1) = 9 bytes.
    // Plus 2 bytes initial PUSH1 0, plus 7 bytes epilogue (PUSH0 MSTORE PUSH1 32 PUSH0 RETURN).
    const sub_pc: u16 = 2 + num_calls * 9 + 7;
    for (0..num_calls) |i| {
        const ret_pc: u16 = @intCast(2 + i * 9 + 8);
        try code.appendSlice(testing.allocator, &.{
            0x61, @truncate(ret_pc >> 8), @truncate(ret_pc),
            0x90, // SWAP1: (acc, ret) -> (ret, acc)
            0x61,
            @truncate(sub_pc >> 8),
            @truncate(sub_pc),
            0x56, // JUMP to sub
            0x5B, // JUMPDEST (ret_pc)
        });
    }
    try code.appendSlice(testing.allocator, &.{ 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, 0x00 });
    // Helper at sub_pc: JUMPDEST, PUSH1 7, ADD, SWAP1, JUMP
    try code.appendSlice(testing.allocator, &.{ 0x5B, 0x60, 0x07, 0x01, 0x90, 0x56 });

    const ir_text = (try engine.printIr(testing.allocator, code.items, .{ .clz = true }, true)).?;
    defer testing.allocator.free(ir_text);
    try testing.expect(std.mem.indexOf(u8, ir_text, "@proven_mph") != null);

    var gas: i64 = 0;
    while (gas < 300) : (gas += 1) {
        var step = try expectTiersAgree(engine, code.items, gas, &.{});
        step.deinit();
    }
    var full = try expectTiersAgree(engine, code.items, 100_000, &.{});
    defer full.deinit();
    try testing.expectEqual(root.ExitCode.return_ok, full.code);
    try testing.expectEqual(@as(u256, num_calls * 7), std.mem.readInt(u256, full.output[0..32], .big));
}

test "llvm: RETURNDATASIZE is mutable context load without invariant.load while TIMESTAMP stays invariant" {
    const engine = try Engine.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    // Pre-opt IR check: RETURNDATASIZE (0x3D) must NOT attach `!invariant.load`, while
    // TIMESTAMP (0x42) MUST attach `!invariant.load`.
    const rds_code = [_]u8{ 0x3D, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const rds_ir = (try engine.printIr(testing.allocator, &rds_code, .{ .stateful = true, .clz = true }, false)).?;
    defer testing.allocator.free(rds_ir);
    // Look up the GEP/load for `returndata_len` offset and verify that line has no `!invariant.load`.
    var off_buf: [32]u8 = undefined;
    const rds_off = try std.fmt.bufPrint(&off_buf, "i64 {d}", .{@offsetOf(root.JitContext, "returndata_len")});
    try testing.expect(std.mem.indexOf(u8, rds_ir, rds_off) != null);
    var lines = std.mem.splitScalar(u8, rds_ir, '\n');
    var saw_rds_gep = false;
    var checked_rds_load = false;
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, rds_off) != null) {
            saw_rds_gep = true;
            continue;
        }
        if (saw_rds_gep and std.mem.indexOf(u8, line, "load i64,") != null) {
            try testing.expect(std.mem.indexOf(u8, line, "!invariant.load") == null);
            checked_rds_load = true;
            break;
        }
    }
    try testing.expect(checked_rds_load);

    const ts_code = [_]u8{ 0x42, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const ts_ir = (try engine.printIr(testing.allocator, &ts_code, .{ .stateful = true, .clz = true }, false)).?;
    defer testing.allocator.free(ts_ir);
    try testing.expect(std.mem.indexOf(u8, ts_ir, "!invariant.load") != null);
}
