//! A compiled contract between the builder and the printer.
const std = @import("std");
const flow = @import("flow.zig");
const ir = @import("ir.zig");
const Order = @import("order.zig").Order;
const Range = @import("range.zig").Range;
const State = @import("machine.zig").State;

const Id = ir.Id;

pub const Edge = union(enum) {
    block: u32,
    /// The jump target is not a JUMPDEST.
    bad,
    /// This way is not compiled.
    cold,
};

pub const Exit = union(enum) {
    goto: Edge,
    branch: struct { condition: Id, yes: Edge, no: Edge },
    table: struct { value: Id, cases: []const flow.Case },
    /// An external call.
    call: Call,
    /// The last node of the block leaves the function.
    end,
};

pub const Region = struct { at: u32, len: u32 };

pub const Call = struct {
    /// The block that runs afterwards.
    to: u32,
    /// The callee cannot change storage.
    keeps: bool,
    /// The bytes of memory that receive the output as values.
    out: Region,
};

/// The part of the machine that a block parameter stands for.
pub const Place = union(enum) { stack: u32, words, bytes: Region };

pub const Param = struct {
    id: Id,
    place: Place,
    /// Values from the predecessors that come first.
    start: Range,
};

/// What happens on the way from a predecessor into a block.
pub const Way = struct {
    from: u32,
    /// Stores to lane memory.
    effects: std.ArrayList(Id) = .empty,
    /// One source for every parameter of the block.
    args: []Id = &.{},
};

pub const Block = struct {
    /// Nodes in execution order.
    body: std.ArrayList(Id) = .empty,
    exit: Exit = .end,
    params: std.ArrayList(Param) = .empty,
    ways: std.ArrayList(Way) = .empty,
    reached: bool = false,
    /// The machine at the start and at the end of the block.
    entry: State = .{},
    out: State = .{},
    /// Facts on the two ways out of a branch.
    yes: std.ArrayList(ir.Fact) = .empty,
    no: std.ArrayList(ir.Fact) = .empty,

    /// The facts on the way to block `to`, or null when this block does not go there.
    pub fn way(self: *Block, to: u32) ?*std.ArrayList(ir.Fact) {
        if (!self.reached) return null;
        switch (self.exit) {
            .goto => |edge| return if (leads(edge, to)) &self.out.facts else null,
            .branch => |b| {
                const yes = leads(b.yes, to);
                const other = leads(b.no, to);
                if (yes and other) return &self.out.facts;
                if (yes) return &self.yes;
                return if (other) &self.no else null;
            },
            .table => |t| {
                for (t.cases) |case| if (case.block == to) return &self.out.facts;
                return null;
            },
            .call, .end => return null,
        }
    }
};

fn leads(edge: Edge, to: u32) bool {
    return edge == .block and edge.block == to;
}

pub const Program = struct {
    graph: flow.Graph,
    order: *const Order,
    values: *ir.Values,
    blocks: []Block,
};
