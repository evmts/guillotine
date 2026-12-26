//! Prints a compiled contract as one Metal function.
//!
//! The function runs from block `f.entry` until the frame ends or calls another contract. Control flow
//! follows order.zig: `pc` names the pending block wherever ways meet again.
const std = @import("std");
const ir = @import("ir.zig");
const live = @import("live.zig");
const effect = @import("effect.zig");
const order_zig = @import("order.zig");
const program = @import("program.zig");
const text = @import("text.zig");

const Id = ir.Id;
const Allocator = std.mem.Allocator;
const Program = program.Program;
const Text = text.Text;
const Error = text.Error || Allocator.Error;

pub const Printer = struct {
    arena: Allocator,
    p: *const Program,
    t: Text,
    /// Nodes that are used outside of the lexical scope of their block.
    hoisted: std.DynamicBitSetUnmanaged,
    /// Word offset of every reloaded value among the values that were saved before the call.
    saved: []u32,
    /// Lane stack entries (8-word chunks) reserved for each resumed block's saved values.
    save_entries: []u32,

    /// Prints the function `name`.
    pub fn function(arena: Allocator, out: *std.Io.Writer, p: *const Program, name: []const u8) Error!void {
        try live.mark(p);
        var self: Printer = .{
            .arena = arena,
            .p = p,
            .t = .{ .out = out, .p = p, .kinds = try text.kinds(arena, p.values) },
            .hoisted = try .initEmpty(arena, p.values.nodes.items.len),
            .saved = try arena.alloc(u32, p.values.nodes.items.len),
            .save_entries = try arena.alloc(u32, p.blocks.len),
        };
        @memset(self.saved, std.math.maxInt(u32));
        @memset(self.save_entries, 0);
        self.t.saved = self.saved;
        try self.scopes();
        self.layoutSaved();
        try self.t.print("static void {s}(thread Lane& L, thread JFrame& f) {{\n", .{name});
        try self.t.print("const Space m = mem_space(L);\nconst uint chunk = f.mem >> 5;\n", .{});
        try self.t.print("const uint base = chunk << 5;\nint gas = f.gas;\nuint n = 0;\nuint pc = f.entry;\n", .{});
        try self.t.print("const Space st = j_stack(L);\nconst uint sp = f.save * 8u;\n", .{});
        try self.declarations();
        const root = p.order.root;
        for (p.order.place, 0..) |place, i| {
            if (place.nested and place.parent == root) try self.run(@intCast(i));
        }
        const place = p.order.place[root];
        try self.chain(place.merges, place.spin_merges);
        try self.chain(place.behind, place.spin_behind);
        try self.t.print("}}\n", .{});
    }

    // ---------------------------------------------------------------- variables

    fn used(self: *Printer, id: Id, block: u32) void {
        if (id == ir.no) return;
        const n = self.p.values.node(id);
        if (n.tag == .constant) return;
        if (n.tag == .param or !self.p.order.sees(n.block, block)) self.hoisted.set(id);
    }

    fn operands(self: *Printer, id: Id, block: u32) void {
        const n = self.p.values.node(id);
        if (!n.live) return;
        for ([_]Id{ n.a, n.b, n.c }) |operand| self.used(operand, block);
        for (self.p.values.list(id)) |operand| self.used(operand, block);
    }

    fn scopes(self: *Printer) !void {
        for (self.p.blocks, 0..) |*block, i| {
            if (!block.reached) continue;
            const b: u32 = @intCast(i);
            for (block.body.items) |id| self.operands(id, b);
            switch (block.exit) {
                .branch => |e| self.used(e.condition, b),
                .table => |e| self.used(e.value, b),
                .goto, .end => {},
                .call => |call| for (self.p.blocks[call.to].body.items) |id| {
                    const n = self.p.values.node(id);
                    if (n.tag == .reload and n.live) self.used(n.imm, b);
                },
            }
            for (block.ways.items) |way| {
                if (way.from == self.p.order.root) continue;
                for (way.effects.items) |id| self.operands(id, way.from);
                for (block.params.items, way.args) |param, arg| {
                    if (self.p.values.node(param.id).live) self.used(arg, way.from);
                }
            }
        }
    }

    fn declarations(self: *Printer) !void {
        const v = self.p.values;
        for (v.nodes.items, 0..) |n, i| {
            if (!n.live or n.tag == .constant) continue;
            if (n.tag != .param and !self.hoisted.isSet(i)) continue;
            try self.t.print("{s} v{d};\n", .{ self.t.kinds[i].name(), i });
        }
        // The frame starts with block 0.
        for (self.p.blocks) |*block| for (block.ways.items) |way| {
            if (way.from == self.p.order.root) try self.copies(block, way);
        };
    }

    // ---------------------------------------------------------------- control flow

    fn run(self: *Printer, node: u32) Error!void {
        if (!self.p.blocks[node].reached) return;
        const place = self.p.order.place[node];
        if (place.loop) try self.t.print("for (;;) {{\n", .{});
        try self.contents(node);
        try self.chain(place.merges, place.spin_merges);
        if (place.loop) {
            if (place.leaves) try self.t.print("if (pc != {d}u) break;\n", .{node});
            try self.t.print("}}\n", .{});
        }
        try self.chain(place.behind, place.spin_behind);
    }

    fn chain(self: *Printer, list: []const order_zig.Merge, spin: bool) Error!void {
        if (list.len == 0) return;
        if (spin) try self.t.print("for (;;) {{\n", .{});
        for (list) |merge| {
            if (!self.p.blocks[merge.node].reached) continue;
            if (merge.guarded) try self.t.print("if (pc == {d}u) {{\n", .{merge.node});
            try self.run(merge.node);
            if (merge.guarded) try self.t.print("}}\n", .{});
        }
        if (!spin) return;
        try self.t.print("if (", .{});
        for (list, 0..) |merge, i| {
            try self.t.print("{s}pc != {d}u", .{ if (i == 0) "" else " && ", merge.node });
        }
        try self.t.print(") break;\n}}\n", .{});
    }

    fn contents(self: *Printer, node: u32) Error!void {
        const b = &self.p.blocks[node];
        const source = self.p.graph.blocks[node];
        try self.t.print("// {d}: pc {d}\nn += {d}u;\n", .{ node, source.pc, source.ops });
        if (b.exit == .call) {
            const last = b.body.items.len - 1;
            try self.nodes(b.body.items[0..last]);
            try self.save(b.exit.call.to);
            return self.nodes(b.body.items[last..]);
        }
        try self.nodes(b.body.items);
        switch (b.exit) {
            .goto => |edge| try self.arm(node, edge),
            .branch => |e| try self.branch(node, e.condition, e.yes, e.no),
            .table => |e| {
                try self.t.print("switch (", .{});
                try self.t.sat(e.value);
                try self.t.print(") {{\n", .{});
                for (e.cases) |case| {
                    try self.t.print("case {d}u: {{\n", .{case.pc});
                    try self.arm(node, .{ .block = case.block });
                    try self.t.print("break;\n}}\n", .{});
                }
                try self.t.print("default: ", .{});
                try self.arm(node, .bad);
                try self.t.print("}}\n", .{});
            },
            .call, .end => {},
        }
    }

    /// Assigns lane-stack word offsets for every resumed block's live `.reload` nodes before any
    /// block is printed, because a resumed block can precede its caller in reverse postorder.
    fn layoutSaved(self: *Printer) void {
        for (self.p.blocks, 0..) |*block, i| {
            if (!block.reached or !self.p.graph.blocks[i].resumed) continue;
            var size: u32 = 0;
            for ([_]u32{ 8, 2, 1 }) |width| {
                for (block.body.items) |id| {
                    const n = self.p.values.node(id);
                    if (n.tag != .reload or !n.live) continue;
                    const words: u32 = switch (self.t.kinds[id]) {
                        .wide => 8,
                        .long => 2,
                        .word, .bit => 1,
                    };
                    if (words != width) continue;
                    self.saved[id] = size;
                    size += words;
                }
            }
            self.save_entries[i] = (size + 7) / 8;
        }
    }

    /// Saves what block `to` loads again using offsets precomputed by `layoutSaved`.
    fn save(self: *Printer, to: u32) Error!void {
        try self.t.print("f.entry = {d}u;\n", .{to});
        try self.t.print("if (!j_keep(L, f, {d}u)) return j_stop(L, f, gas, n);\n", .{self.save_entries[to]});
        for (self.p.blocks[to].body.items) |id| {
            const n = self.p.values.node(id);
            if (n.tag == .reload and n.live) try self.t.save(id, n.imm);
        }
    }

    fn nodes(self: *Printer, list: []const Id) Error!void {
        for (list) |id| {
            const n = self.p.values.node(id);
            if (!n.live or n.tag == .param) continue;
            try effect.statement(&self.t, id, self.hoisted.isSet(id));
        }
    }

    /// True when control does not continue behind the code of this arm.
    fn ends(self: *const Printer, node: u32, edge: program.Edge) bool {
        return switch (edge) {
            .bad, .cold => true,
            .block => |to| self.nested(node, to) and !self.p.order.place[to].falls,
        };
    }

    fn nested(self: *const Printer, node: u32, to: u32) bool {
        const place = self.p.order.place[to];
        return place.nested and place.parent == node;
    }

    fn branch(self: *Printer, node: u32, condition: Id, yes: program.Edge, no: program.Edge) Error!void {
        const swap = !self.ends(node, yes) and self.ends(node, no);
        try self.t.print("if ({s}", .{if (swap) "!" else ""});
        try self.t.use(condition, .bit);
        try self.t.print(") {{\n", .{});
        try self.arm(node, if (swap) no else yes);
        // An arm that returns needs no else, which keeps the nesting flat.
        const flat = self.ends(node, yes) or self.ends(node, no);
        try self.t.print("{s}", .{if (flat) "}\n" else "} else {\n"});
        try self.arm(node, if (swap) yes else no);
        if (!flat) try self.t.print("}}\n", .{});
    }

    /// Goes to another block, or prints it when this is the only way to it.
    fn arm(self: *Printer, node: u32, edge: program.Edge) Error!void {
        switch (edge) {
            .bad => try self.t.print("return j_halt(L, f, gas, n, GE_ST_INVALID_JUMP);\n", .{}),
            .cold => try self.t.print("return j_cold(L, f, gas, n, 0u);\n", .{}),
            .block => |to| {
                const target = &self.p.blocks[to];
                for (target.ways.items) |way| {
                    if (way.from != node) continue;
                    try self.nodes(way.effects.items);
                    try self.copies(target, way);
                }
                if (self.nested(node, to)) return self.run(to);
                try self.t.print("pc = {d}u;\n", .{to});
            },
        }
    }

    // ---------------------------------------------------------------- parameters

    const Move = struct { to: Id, from: Id };

    /// Assigns the parameters of a block, all at once.
    fn copies(self: *Printer, target: *const program.Block, way: program.Way) Error!void {
        var moves: std.ArrayList(Move) = .empty;
        for (target.params.items, way.args) |param, arg| {
            if (param.id == arg or !self.p.values.node(param.id).live) continue;
            try moves.append(self.arena, .{ .to = param.id, .from = arg });
        }
        while (moves.items.len > 0) {
            const free = for (moves.items, 0..) |move, i| {
                const needed = for (moves.items, 0..) |other, k| {
                    if (k != i and other.from == move.to) break true;
                } else false;
                if (!needed) break i;
            } else {
                try self.cycle(moves.items);
                return;
            };
            const move = moves.swapRemove(free);
            try self.t.print("v{d} = ", .{move.to});
            try self.t.use(move.from, self.t.kinds[move.to]);
            try self.t.print(";\n", .{});
        }
    }

    /// Parameters that exchange their values go through temporaries.
    fn cycle(self: *Printer, moves: []const Move) Error!void {
        try self.t.print("{{\n", .{});
        for (moves) |move| {
            try self.t.print("const {s} t{d} = ", .{ self.t.kinds[move.to].name(), move.to });
            try self.t.use(move.from, self.t.kinds[move.to]);
            try self.t.print(";\n", .{});
        }
        for (moves) |move| try self.t.print("v{d} = t{d};\n", .{ move.to, move.to });
        try self.t.print("}}\n", .{});
    }
};

test "saved reload offsets are initialized even when resumed blocks precede their callers" {
    const unit = @import("unit.zig");
    const gpa = std.testing.allocator;
    // Two sequential CALLs carrying the first call's result across the second call.
    const two_calls = [_]u8{
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x33, 0x5a, 0xf1, // CALL(gas, caller, 0, 0, 0, 0, 0) -> ok1
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x33, 0x5a, 0xf1, // CALL(gas, caller, 0, 0, 0, 0, 0) -> ok2
        0x5f, 0x52, 0x60, 0x20, 0x52, 0x60, 0x40, 0x5f, 0xf3, // MSTORE(0, ok2); MSTORE(32, ok1); RETURN(0, 64)
    };
    var out1: std.Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    const shape1 = try unit.contract(gpa, &out1.writer, &two_calls, "jc0", .{});
    try std.testing.expectEqual(@as(u32, 2), shape1.calls);
    try std.testing.expect(std.mem.indexOf(u8, out1.written(), "j_save_word(st, sp + 0u, ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out1.written(), "j_saved_word(st, sp + 0u)") != null);

    // Loop with a CALL inside carrying the loop counter across the call.
    const loop_call = [_]u8{
        0x5f, // 0x00: PUSH0 (i = 0)
        0x5b, // 0x01: JUMPDEST
        0x80, 0x5f, 0x35, 0x14, 0x60, 0x18, 0x57, // 0x02..0x08: if i == calldataload(0) goto 0x18
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x33, 0x5a, 0xf1, // 0x09..0x10: CALL
        0x50, 0x60, 0x01, 0x01, 0x60, 0x01, 0x56, // 0x11..0x17: POP; i += 1; JUMP 0x01
        0x5b, 0x50, 0x00, // 0x18..0x1a: JUMPDEST; POP; STOP
    };
    var out2: std.Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    const shape2 = try unit.contract(gpa, &out2.writer, &loop_call, "jc0", .{});
    try std.testing.expectEqual(@as(u32, 1), shape2.calls);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "space_store(st, sp + 0u, ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "space_load(st, sp + 0u)") != null);
}
