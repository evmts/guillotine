//! Test root of the compiler front end.
const std = @import("std");
const Code = @import("jit/code.zig").Code;
const flow = @import("jit/flow.zig");
const order = @import("jit/order.zig");
const unit = @import("jit/unit.zig");

test {
    _ = @import("jit/op.zig");
    _ = @import("jit/code.zig");
    _ = @import("jit/eval.zig");
    _ = @import("jit/flow_test.zig");
    _ = @import("jit/order.zig");
    _ = @import("jit/range.zig");
    _ = @import("jit/ir.zig");
    _ = @import("jit/fold.zig");
}

fn load(arena: std.mem.Allocator, comptime path: []const u8) ![]u8 {
    const text = std.mem.trimEnd(u8, @embedFile("workloads/bytecode/" ++ path ++ ".hex"), "\n");
    const out = try arena.alloc(u8, text.len / 2);
    return std.fmt.hexToBytes(out, text);
}

const names = .{
    "Token",               "Pair",              "Router",                 "Staking",               "OrderBook",
    "Hasher",              "MathLab",           "Airdrop",                "Disperse",              "mainnet/WETH9",
    "mainnet/TetherToken", "mainnet/FiatToken", "mainnet/FiatTokenProxy", "mainnet/UniswapV2Pair",
};

test "write units" {
    try std.Io.Dir.cwd().createDirPath(std.testing.io, ".scratch/jit/out");
    inline for (names) |name| {
        write(name) catch |err| std.debug.print("{s}: {t}\n", .{ name, err });
    }
}

fn write(comptime name: []const u8) !void {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try load(arena, name);
    var out: std.Io.Writer.Allocating = .init(arena);
    try unit.begin(&out.writer);
    const before = out.written().len;
    const started = std.Io.Clock.awake.now(io);
    const shape = try unit.contract(std.testing.allocator, &out.writer, bytes, "jc0", .{});
    const ns = started.untilNow(io, .awake).nanoseconds;
    const size = out.written().len - before;
    try unit.finish(&out.writer, 1);
    const file = ".scratch/jit/out/" ++ comptime std.fs.path.basename(name) ++ ".metal";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = out.written() });
    std.debug.print("{s}: {d} blocks, {d} ops, {d} nodes, {d} bytes of source, {d} ms\n", .{
        name, shape.blocks, shape.ops, shape.nodes, size, @divTrunc(ns, 1_000_000),
    });
    try instances(arena, name, bytes);
}

/// Prints how often the most cloned block occurs.
fn instances(arena: std.mem.Allocator, name: []const u8, bytes: []const u8) !void {
    const code: Code = try .init(arena, bytes);
    const graph = try flow.build(arena, &code, .{});
    const count = try arena.alloc(u32, bytes.len + 1);
    @memset(count, 0);
    var most: u32 = 0;
    var different: u32 = 0;
    for (graph.blocks) |block| {
        const slot = &count[@min(block.pc, bytes.len)];
        different += @intFromBool(slot.* == 0);
        slot.* += 1;
        if (slot.* > count[most]) most = @min(block.pc, @as(u32, @intCast(bytes.len)));
    }
    std.debug.print("  {s}: {d} offsets, at most {d} instances (pc {d}), cut {any}\n", .{
        name, different, count[most], most, graph.cut,
    });
}
