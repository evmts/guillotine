//! Tests of flow.zig.
const std = @import("std");
const flow = @import("flow.zig");
const Code = @import("code.zig").Code;

const Allocator = std.mem.Allocator;
const Graph = flow.Graph;
const Leave = flow.Leave;
const Options = flow.Options;
const testing = std.testing;

test {
    _ = @import("build_test.zig");
}

fn graph(arena: Allocator, bytes: []const u8, options: Options) !Graph {
    const code = try arena.create(Code);
    code.* = try .init(arena, bytes);
    return flow.build(arena, code, options);
}

test "an internal function gets one instance per call site" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // f() called twice: PUSH ret PUSH f JUMP; ret1: JUMPDEST PUSH ret PUSH f JUMP; ret2: STOP; f: JUMPDEST JUMP
    const code = [_]u8{ 0x60, 5, 0x60, 13, 0x56, 0x5b, 0x60, 11, 0x60, 13, 0x56, 0x5b, 0x00, 0x5b, 0x56 };
    const g = try graph(arena_state.allocator(), &code, .{});
    var functions: u32 = 0;
    for (g.blocks) |block| {
        if (block.pc == 13) functions += 1;
        if (block.pc == 13) try testing.expect(block.exit.goto == .block);
    }
    try testing.expectEqual(@as(u32, 2), functions);
    try testing.expect(!g.cut);
}

test "loops close, constant branches fold and unknown jumps become tables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // i = 10; do { i -= 1 } while (i): PUSH 10 JUMPDEST(2) PUSH 1 SWAP1 SUB DUP1 PUSH 2 JUMPI STOP
    const loop = try graph(arena, &.{ 0x60, 10, 0x5b, 0x60, 1, 0x90, 0x03, 0x80, 0x60, 2, 0x57, 0x00 }, .{});
    try testing.expectEqual(@as(usize, 3), loop.blocks.len);
    try testing.expect(loop.blocks[1].entry[0].kind == .unknown);
    try testing.expectEqual(@as(u32, 1), loop.blocks[1].exit.branch.yes.block);
    // PUSH 1 PUSH 6 JUMPI INVALID JUMPDEST STOP
    const fold = try graph(arena, &.{ 0x60, 1, 0x60, 6, 0x57, 0xfe, 0x5b, 0x00 }, .{});
    try testing.expectEqual(@as(usize, 2), fold.blocks.len);
    try testing.expectEqual(Leave.stop, fold.blocks[1].exit.leave);
    // PUSH0 CALLDATALOAD JUMP JUMPDEST STOP JUMPDEST INVALID
    const table = try graph(arena, &.{ 0x5f, 0x35, 0x56, 0x5b, 0x00, 0x5b, 0xfe }, .{});
    try testing.expectEqual(@as(usize, 2), table.blocks[0].exit.goto.table.len);
    try testing.expectEqual(@as(u32, 5), table.blocks[0].exit.goto.table[1].pc);
}

test "stack errors and bad jumps are found at compile time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const under = try graph(arena, &.{ 0x5f, 0x01 }, .{});
    try testing.expectEqual(Leave.underflow, under.blocks[0].exit.leave);
    try testing.expectEqual(@as(u32, 1), under.blocks[0].ops);
    var pushes: [1025]u8 = @splat(0x5f);
    const over = try graph(arena, &pushes, .{});
    try testing.expectEqual(Leave.overflow, over.blocks[0].exit.leave);
    try testing.expectEqual(@as(u32, 1024), over.blocks[0].ops);
    const bad = try graph(arena, &.{ 0x60, 3, 0x56, 0x60, 0x5b }, .{});
    try testing.expect(bad.blocks[0].exit.goto == .bad);
    // A loop that grows the stack ends at the block limit.
    const grow = try graph(arena, &.{ 0x5b, 0x5f, 0x5f, 0x56 }, .{ .max_blocks = 50 });
    try testing.expect(grow.cut);
}

test "recursion is cut after a few levels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // f: JUMPDEST CALLDATASIZE PUSH 9 JUMPI PUSH 9 PUSH 0 JUMP; 9: JUMPDEST JUMP
    const code = [_]u8{ 0x5b, 0x36, 0x60, 9, 0x57, 0x60, 9, 0x5f, 0x56, 0x5b, 0x56 };
    const g = try graph(arena_state.allocator(), &code, .{});
    try testing.expect(g.cut);
    try testing.expect(g.blocks.len < 60);
}

test "only the wanted selectors are compiled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const code = [_]u8{
        0x60, 4, 0x36, 0x10, 0x60, 38, 0x57, // if calldatasize < 4 goto 38
        0x5f, 0x35, 0x60, 0xe0, 0x1c, // selector
        0x80, 0x63, 1, 2, 3, 4, 0x14, 0x60, 40, 0x57, // 0x01020304 -> 40
        0x80, 0x63, 5, 6, 7, 8, 0x14, 0x60, 42, 0x57, // 0x05060708 -> 42
        0x50, 0x5f, 0x5f, 0xfd, 0x00, 0x00, // revert
        0x5b, 0x00, 0x5b, 0x00, 0x5b, 0x00,
    };
    const all = try graph(arena, &code, .{});
    try testing.expectEqual(@as(usize, 7), all.blocks.len);
    const one = try graph(arena, &code, .{ .selectors = &.{0x05060708} });
    var seen: [3]bool = @splat(false);
    for (one.blocks) |block| {
        for ([_]u32{ 38, 40, 42 }, &seen) |pc, *flag| flag.* = flag.* or block.pc == pc;
    }
    try testing.expectEqual([3]bool{ true, false, true }, seen);
}

test "a call splits the block and keeps constants" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const code = [_]u8{ 0x60, 9, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0xfa, 0x50, 0x00 };
    const g = try graph(arena_state.allocator(), &code, .{});
    try testing.expectEqual(@as(usize, 2), g.blocks.len);
    const after = g.blocks[g.blocks[0].exit.call];
    try testing.expect(after.resumed);
    try testing.expectEqual(@as(u256, 9), after.entry[0].value);
    try testing.expectEqual(@as(usize, 2), after.entry.len);
}
