//! Tests of build.zig: what the builder assumes about loops and lane memory.
const std = @import("std");
const build = @import("build.zig");
const flow = @import("flow.zig");
const ir = @import("ir.zig");
const program = @import("program.zig");
const Code = @import("code.zig").Code;
const Range = @import("range.zig").Range;

const testing = std.testing;

/// The memory of one compiled contract.
const Compiler = struct {
    lasting: std.heap.ArenaAllocator,
    scratch: std.heap.ArenaAllocator,

    fn init() Compiler {
        return .{ .lasting = .init(testing.allocator), .scratch = .init(testing.allocator) };
    }

    fn deinit(self: *Compiler) void {
        self.scratch.deinit();
        self.lasting.deinit();
    }

    fn run(self: *Compiler, bytes: []const u8) !program.Program {
        const arena = self.lasting.allocator();
        const code = try arena.create(Code);
        code.* = try .init(arena, bytes);
        const graph = try flow.build(arena, code, .{});
        return build.build(arena, &self.scratch, code, graph, .{});
    }
};

/// The interval of the lowest stack slot at the start of the block at `pc`.
fn lowest(p: program.Program, pc: u32) !Range {
    for (p.blocks, p.graph.blocks) |block, source| {
        if (source.pc != pc) continue;
        for (block.params.items) |param| {
            if (param.place == .stack and param.place.stack == 0) return p.values.node(param.id).range;
        }
    }
    return error.TestUnexpectedResult;
}

/// The first output word of the only RETURN.
fn output(p: program.Program) !ir.Node {
    for (p.blocks) |block| {
        for (block.body.items) |id| {
            if (p.values.node(id).tag == .finish) return p.values.node(p.values.list(id)[0]);
        }
    }
    return error.TestUnexpectedResult;
}

/// Number of words that are zeroed. The zeroed ranges do not overlap.
fn cleared(p: program.Program) !u256 {
    var sum: u256 = 0;
    for (p.blocks) |block| {
        for (block.body.items) |id| {
            const n = p.values.node(id);
            if (n.tag != .zero) continue;
            const from = p.values.constant(n.a) orelse return error.TestUnexpectedResult;
            const to = p.values.constant(n.b) orelse return error.TestUnexpectedResult;
            sum += to - from;
        }
    }
    return sum;
}

test "a counter that another way back sets climbs from there" {
    var compiler: Compiler = .init();
    defer compiler.deinit();
    // i = 0; k = 0; loop: if (k == 0) { i = calldata & 0xffffffff; k = 1 } else if (k != 2) { i++; k++ }
    // else return i >> 32
    const p = try compiler.run(&.{
        0x5f, 0x5f, 0x5b, 0x80, 0x60, 0x16, 0x57, // 2: if k goto 22
        0x50, 0x50, 0x5f, 0x35, 0x63, 0xff, 0xff, 0xff, 0xff, 0x16, 0x60, 1, 0x60, 2, 0x56, // reset
        0x5b, 0x80, 0x60, 2, 0x14, 0x60, 0x29, 0x57, // 22: if k == 2 goto 41
        0x90, 0x60, 1, 0x01, 0x90, 0x60, 1, 0x01, 0x60, 2, 0x56, // count
        0x5b, 0x50, 0x60, 0x20, 0x1c, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // 41: return
    });
    try testing.expect((try lowest(p, 2)).max >= 1 << 32);
    try testing.expectEqual(ir.Tag.shr, (try output(p)).tag);
}

test "a counter with one way back stays small" {
    var compiler: Compiler = .init();
    defer compiler.deinit();
    // i = 0; do { i += 1 } while (calldatasize > i)
    const p = try compiler.run(&.{ 0x5f, 0x5b, 0x60, 1, 0x01, 0x80, 0x36, 0x11, 0x60, 1, 0x57, 0x00 });
    try testing.expect((try lowest(p, 1)).max <= 1 << 31);
}

test "lane memory is cleared up to its size when it opens" {
    for ([_]u24{ 2047, 2048, 2049 }) |words| {
        var compiler: Compiler = .init();
        defer compiler.deinit();
        const at: u24 = 32 * (words - 1);
        // MLOAD(at) POP, MSTORE(CALLDATALOAD(0), 1)
        const p = try compiler.run(&.{ 0x62, @truncate(at >> 16), @truncate(at >> 8), @truncate(at), 0x51, 0x50, 0x60, 1, 0x5f, 0x35, 0x52, 0x00 });
        try testing.expectEqual(@as(u256, words), try cleared(p));
    }
    var compiler: Compiler = .init();
    defer compiler.deinit();
    // MSTORE8(0x10000, 0xff), MSTORE(CALLDATALOAD(0), 1): the other bytes of the last word are zero.
    const p = try compiler.run(&.{ 0x60, 0xff, 0x62, 1, 0, 0, 0x53, 0x60, 1, 0x5f, 0x35, 0x52, 0x00 });
    try testing.expectEqual(@as(u256, 2049), try cleared(p));
}
