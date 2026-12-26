//! The machine at one place of a contract, as far as it is known at compile time.
const std = @import("std");
const ir = @import("ir.zig");
const fold = @import("fold.zig");
const Range = @import("range.zig").Range;
const Op = @import("op.zig").Op;

const Id = ir.Id;
const no = ir.no;
const Allocator = std.mem.Allocator;

/// Memory bytes with a known value.
pub const Piece = struct {
    at: u32,
    /// 1 to 32 bytes.
    len: u32,
    /// The bytes as a number, the first byte most significant.
    value: Id,
    /// Lane memory may hold other bytes.
    dirty: bool,

    pub fn end(self: Piece) u32 {
        return self.at + self.len;
    }
};

/// A storage slot that this frame has accessed.
pub const Slot = struct { key: Id, index: Id, value: Id };

pub const State = struct {
    /// Bottom first.
    stack: std.ArrayList(Id) = .empty,
    /// Sorted by offset, without overlaps.
    pieces: std.ArrayList(Piece) = .empty,
    /// Size of memory in words.
    words: Id = no,
    /// Lane memory holds the bytes that no piece covers. Before that those bytes are zero.
    real: bool = false,
    slots: std.ArrayList(Slot) = .empty,
    facts: std.ArrayList(ir.Fact) = .empty,
    /// The frame may change the state.
    writable: bool = false,

    pub fn clone(self: *const State, arena: Allocator) !State {
        var out = self.*;
        out.stack = try self.stack.clone(arena);
        out.pieces = try self.pieces.clone(arena);
        out.slots = try self.slots.clone(arena);
        out.facts = try self.facts.clone(arena);
        return out;
    }
};

pub const Machine = struct {
    v: *ir.Values,
    s: *State,
    /// Gas of the opcodes since the last charge.
    gas: u64 = 0,
    /// Memory below this offset is not reached through computed offsets. The generated code checks it.
    low: u32 = 0,

    pub fn int(self: *Machine, value: u256) !Id {
        return self.v.int(value);
    }

    pub fn make(self: *Machine, op: Op, a: Id, b: Id) !Id {
        return fold.make(self.v, op, a, b, no);
    }

    /// A pure value without operands.
    pub fn leaf(self: *Machine, tag: ir.Tag, imm: u32, range: Range) !Id {
        return self.v.share(.{ .tag = tag, .block = 0, .imm = imm, .range = range }, &.{});
    }

    pub fn effect(self: *Machine, node: ir.Node) !Id {
        return self.v.append(node, &.{});
    }

    /// Charges the gas of the opcodes so far. Needed before every place that observes gas or exits.
    pub fn settle(self: *Machine) !void {
        if (self.gas == 0) return;
        const amount: u32 = @intCast(@min(self.gas, 1 << 30));
        _ = try self.effect(.{ .tag = .charge, .block = 0, .imm = amount });
        self.gas = 0;
    }

    pub fn push(self: *Machine, id: Id) !void {
        try self.s.stack.append(self.v.arena, id);
    }

    pub fn pop(self: *Machine) Id {
        const top = self.s.stack.items.len - 1;
        const id = self.s.stack.items[top];
        self.s.stack.items.len = top;
        return id;
    }
};
