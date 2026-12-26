//! Metal source of a unit: the shader headers, one function per contract and the kernel.
const std = @import("std");
const flow = @import("flow.zig");
const builder = @import("build.zig");
const Code = @import("code.zig").Code;
const Printer = @import("print.zig").Printer;
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Header = struct { name: []const u8, text: []const u8 };

fn header(comptime name: []const u8) Header {
    return .{ .name = name, .text = @embedFile("../shaders/" ++ name) };
}

/// Runtime compilation has no include files, so the headers are pasted in.
const headers = [_]Header{
    header("abi.h"),           header("layout.h"),           header("u256.h"),
    header("u256_div.h"),      header("keccak.h"),           header("lane.h"),
    header("state.h"),         header("state_table.h"),      header("state_code.h"),
    header("state_journal.h"), header("state_log.h"),        header("state_overlay.h"),
    header("state_records.h"), header("tx.h"),               header("interp_mem.h"),
    header("interp_frame.h"),  header("precompile_input.h"), header("precompile_gas.h"),
    header("jit.h"),           header("jit_run.h"),
};

/// Writes a header with everything it includes. `seen` has a bit for every header.
fn paste(out: *Writer, name: []const u8, seen: *u32) !void {
    const index = for (headers, 0..) |h, i| {
        if (std.mem.eql(u8, h.name, name)) break i;
    } else return error.UnknownHeader;
    const bit = @as(u32, 1) << @intCast(index);
    if (seen.* & bit != 0) return;
    seen.* |= bit;
    var lines = std.mem.splitScalar(u8, headers[index].text, '\n');
    while (lines.next()) |line| {
        const start = "#include \"";
        if (std.mem.startsWith(u8, line, start)) {
            const rest = line[start.len..];
            const stop = std.mem.indexOfScalar(u8, rest, '"') orelse return error.UnknownHeader;
            try paste(out, rest[0..stop], seen);
        } else {
            try out.writeAll(line);
            try out.writeByte('\n');
        }
    }
}

pub const Options = struct {
    fork: types.Fork = .osaka,
    speculate: bool = true,
    /// Function selectors to compile per contract, all when empty.
    selectors: []const u32 = &.{},
    max_blocks: u32 = 6000,
};

/// Size of a compiled contract.
pub const Shape = struct {
    blocks: u32 = 0,
    ops: u32 = 0,
    nodes: u32 = 0,
    /// Reached external call blocks (`CALL`, `DELEGATECALL`, `STATICCALL`).
    calls: u32 = 0,
    /// Some paths are not compiled because of the limits in flow.zig.
    cut: bool = false,
};

/// Writes one contract as the function `name`.
pub fn contract(gpa: Allocator, out: *Writer, bytes: []const u8, name: []const u8, options: Options) !Shape {
    var lasting: std.heap.ArenaAllocator = .init(gpa);
    defer lasting.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = lasting.allocator();
    const code: Code = try .init(arena, bytes);
    const graph = try flow.build(arena, &code, .{
        .fork = options.fork,
        .selectors = options.selectors,
        .max_blocks = options.max_blocks,
    });
    const program = try builder.build(arena, &scratch, &code, graph, .{
        .fork = options.fork,
        .speculate = options.speculate,
    });
    try Printer.function(arena, out, &program, name);
    var shape: Shape = .{ .blocks = @intCast(program.blocks.len), .cut = graph.cut };
    for (program.graph.blocks) |block| shape.ops += block.ops;
    for (program.blocks) |block| shape.calls += @intFromBool(block.reached and block.exit == .call);
    for (program.values.nodes.items) |node| shape.nodes += @intFromBool(node.live);
    return shape;
}

/// What stands in front of the contracts.
pub fn begin(out: *Writer) !void {
    var seen: u32 = 0;
    try paste(out, "jit.h", &seen);
}

/// What follows the contracts jc0 .. jc(count - 1).
pub fn finish(out: *Writer, count: u32) !void {
    return finishWith(out, count, true);
}

/// Like `finish`, specializing the runtime when no contract in the unit executes external calls.
pub fn finishWith(out: *Writer, count: u32, has_calls: bool) !void {
    try out.print("#define J_HAS_CALLS {d}\n", .{@intFromBool(has_calls)});
    try out.writeAll("static inline void j_dispatch(thread Lane& L, thread JFrame& f) {\n");
    if (count == 1) {
        try out.writeAll("if (f.fn == 0u) return jc0(L, f);\nreturn j_cold(L, f, f.gas, 0u, 0x101u);\n}\n");
    } else {
        try out.writeAll("switch (f.fn) {\n");
        for (0..count) |i| try out.print("case {d}u: return jc{d}(L, f);\n", .{ i, i });
        try out.writeAll("default: return j_cold(L, f, f.gas, 0u, 0x101u);\n}\n}\n");
    }
    var seen: u32 = 0;
    try paste(out, "jit_run.h", &seen);
}
