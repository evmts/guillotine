//! Compile time of contracts on the compiled tier.
//!
//!     tools/gpu-evm/dev.sh run tests/jit_compile.zig -- Token mainnet/WETH9 Router+Pair+Token FILE.metal
//!
//! A name is a contract of workloads/bytecode; names joined by + share one unit. A file is Metal source
//! with the kernel exec_unit, for experiments. The unit id is random, so the system cache of pipelines
//! does not hide the work.
const std = @import("std");
const gpu = @import("gpu");

const Allocator = std.mem.Allocator;
const source = gpu.jit.source;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var dev: gpu.device.Device = try .init(init.gpa);
    defer dev.deinit();
    var seed: u64 = undefined;
    init.io.random(std.mem.asBytes(&seed));
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    while (args.next()) |name| {
        const text = if (std.mem.endsWith(u8, name, ".metal"))
            try std.Io.Dir.cwd().readFileAlloc(init.io, name, arena, .limited(64 << 20))
        else
            try emit(init, arena, name);
        seed +%= 1;
        try measure(init, &dev, name, text, @intCast(seed % 60000 + 1));
    }
}

fn since(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(@divTrunc(start.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// Source of a unit with the contracts `names`.
fn emit(init: std.process.Init, arena: Allocator, names: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try source.begin(&out.writer);
    var count: u32 = 0;
    var it = std.mem.splitScalar(u8, names, '+');
    while (it.next()) |name| : (count += 1) {
        const path = try std.fmt.allocPrint(arena, "tools/gpu-evm/workloads/bytecode/{s}.hex", .{name});
        const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1 << 20));
        const hex = std.mem.trimEnd(u8, raw, "\n");
        const bytes = try std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);
        const function = try std.fmt.allocPrint(arena, "jc{d}", .{count});
        const start = std.Io.Clock.awake.now(init.io);
        const before = out.written().len;
        const shape = try source.contract(init.gpa, &out.writer, bytes, function, .{});
        std.debug.print("{s}: {d} blocks, {d} opcodes, {d} nodes, {d} bytes, {d} ms\n", .{
            name, shape.blocks, shape.ops, shape.nodes, out.written().len - before, since(init.io, start),
        });
    }
    try source.finish(&out.writer, count);
    return out.written();
}

fn measure(init: std.process.Init, dev: *gpu.device.Device, name: []const u8, text: []const u8, unit: u32) !void {
    const start = std.Io.Clock.awake.now(init.io);
    var library = dev.compile(text) catch |err| {
        std.debug.print("{s}: {s}\n", .{ name, dev.diagnostics() });
        return err;
    };
    defer library.deinit();
    const front = since(init.io, start);
    const middle = std.Io.Clock.awake.now(init.io);
    const fork: u32 = @backingInt(gpu.types.Fork.osaka);
    var pipeline = dev.pipeline(library, "exec_unit", &.{ fork, 0, unit }) catch |err| {
        std.debug.print("{s}: {s}\n", .{ name, dev.diagnostics() });
        return err;
    };
    defer pipeline.deinit();
    std.debug.print("{s}: {d} bytes of source, library {d} ms, pipeline {d} ms, {any}\n", .{
        name, text.len, front, since(init.io, middle), pipeline,
    });
}
