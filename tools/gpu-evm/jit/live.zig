//! Marks the nodes that matter: effects, exits, and everything they are computed from.
const std = @import("std");
const ir = @import("ir.zig");
const program = @import("program.zig");

const Id = ir.Id;
const Program = program.Program;

const Marker = struct {
    p: *const Program,
    work: std.ArrayList(Id) = .empty,

    fn add(self: *Marker, id: Id) !void {
        if (id == ir.no) return;
        const node = &self.p.values.nodes.items[id];
        if (node.live) return;
        node.live = true;
        try self.work.append(self.p.values.arena, id);
    }

    fn effects(self: *Marker, list: []const Id) !void {
        for (list) |id| {
            if (!self.p.values.node(id).tag.removable()) try self.add(id);
        }
    }

    fn operands(self: *Marker, id: Id) !void {
        const n = self.p.values.node(id);
        for ([_]Id{ n.a, n.b, n.c }) |operand| try self.add(operand);
        for (self.p.values.list(id)) |operand| try self.add(operand);
        if (n.tag == .reload) return self.add(n.imm);
        if (n.tag != .param) return;
        for (self.p.blocks[n.block].ways.items) |way| try self.add(way.args[n.imm]);
    }
};

pub fn mark(p: *const Program) !void {
    var marker: Marker = .{ .p = p };
    for (p.blocks) |*block| {
        if (!block.reached) continue;
        try marker.effects(block.body.items);
        for (block.ways.items) |way| try marker.effects(way.effects.items);
        switch (block.exit) {
            .branch => |b| try marker.add(b.condition),
            .table => |t| try marker.add(t.value),
            .goto, .call, .end => {},
        }
    }
    while (marker.work.pop()) |id| try marker.operands(id);
}
