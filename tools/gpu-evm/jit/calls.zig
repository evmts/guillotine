//! CALL, DELEGATECALL and STATICCALL.
//!
//! A call ends the function of the contract. The runtime runs the callee and enters the function again
//! at the block behind the call. Values that are needed there are saved before the call; constants and
//! what can be computed again from the frame are not.
const std = @import("std");
const flow = @import("flow.zig");
const ir = @import("ir.zig");
const fold = @import("fold.zig");
const memory = @import("memory.zig");
const storage = @import("storage.zig");
const program = @import("program.zig");
const opcode = @import("op.zig");
const Machine = @import("machine.zig").Machine;
const Builder = @import("build.zig").Builder;

const Id = ir.Id;
const no = ir.no;
const Region = program.Region;

/// Operands of a call node. The input words follow.
pub const Operand = enum(u32) { gas, to, value, in_at, in_len, out_at, out_len };
pub const operands: u32 = @typeInfo(Operand).@"enum".field_names.len;
/// Bit of `Node.imm` above the opcode: the input is given as words.
pub const by_words: u32 = 0x100;

/// Longest input that is passed as words, and longest output that becomes values.
const input_limit = 4 + 32 * 9;
const output_limit = 128;

/// Runs the opcode up to the start of the callee. The block ends with the call node.
pub fn run(m: *Machine, op: opcode.Op) !program.Call {
    const gas = m.pop();
    const to = m.pop();
    const value = if (op == .call) m.pop() else try m.int(0);
    const in_at = m.pop();
    const in_len = m.pop();
    const out_at = m.pop();
    const out_len = m.pop();
    if (op == .call) try payable(m, value);

    const words = try input(m, in_at, in_len);
    const out = try output(m, out_at, out_len);
    try m.settle();
    var list: std.ArrayList(Id) = .empty;
    const zero = try m.int(0);
    const lane = out == null;
    try list.appendSlice(m.v.arena, &.{ gas, to, value });
    try list.appendSlice(m.v.arena, &.{ if (words == null) in_at else zero, in_len });
    try list.appendSlice(m.v.arena, &.{ if (lane) out_at else zero, if (lane) out_len else zero });
    if (words) |some| try list.appendSlice(m.v.arena, some);
    const imm = @backingInt(op) | (if (words != null) by_words else 0);
    const used = if (m.s.real) m.s.words else zero;
    _ = try m.v.append(.{ .tag = .call, .block = 0, .a = used, .imm = imm }, list.items);
    return .{ .to = 0, .keeps = op == .staticcall, .out = out orelse .{ .at = 0, .len = 0 } };
}

/// A call that sends money halts in a static frame.
fn payable(m: *Machine, value: Id) !void {
    const range = m.v.range(value);
    if (range.max == 0 or m.s.writable) return;
    if (range.min > 0) return storage.writable(m);
    try m.settle();
    _ = try m.effect(.{ .tag = .unpaid, .block = 0, .a = value });
}

/// The input as chunks: four bytes, then 32 bytes each, so that the arguments of a function are whole
/// chunks. Null when the input has to be read from lane memory, which then holds it.
fn input(m: *Machine, off: Id, len: Id) !?[]Id {
    if (memory.small(m, len)) |n| {
        const at = memory.small(m, off) orelse if (n == 0) 0 else memory.top + 1;
        if (n <= input_limit and at <= memory.top) {
            if (n > 0) try memory.touch(m, at + n);
            if (try chunks(m, at, n)) |list| return list;
        }
    }
    if (m.v.constant(off) == null) try memory.guard(m, off);
    try memory.sync(m, off, len);
    return null;
}

fn chunks(m: *Machine, at: u32, len: u32) !?[]Id {
    if (len == 0) return &.{};
    if (m.s.real and !memory.covered(m.s, at, len)) return null;
    const count = 1 + (len -| 4 + 31) / 32;
    const list = try m.v.arena.alloc(Id, count);
    for (list, 0..) |*chunk, i| {
        const first: u32 = if (i == 0) 0 else @intCast(32 * i - 28);
        const size: u32 = if (i == 0) 4 else 32;
        const have = @min(len - first, size);
        const bytes = (try memory.peek(m.v, m.s, at + first, have)).?;
        chunk.* = try memory.shift(m.v, .shl, size - have, bytes);
    }
    return list;
}

/// The bytes that receive the output, or null when the output goes to lane memory.
fn output(m: *Machine, off: Id, len: Id) !?Region {
    if (memory.small(m, len)) |n| {
        const at = memory.small(m, off) orelse if (n == 0) 0 else memory.top + 1;
        if (n <= output_limit and at <= memory.top) {
            if (n == 0) return .{ .at = 0, .len = 0 };
            try memory.touch(m, at + n);
            // The output can be shorter than its place, then the old bytes stay.
            var i: u32 = 0;
            while (i < n) : (i += 32) _ = try memory.read(m, at + i, @min(n - i, 32));
            return .{ .at = at, .len = n };
        }
    }
    try memory.spill(m, off, len);
    return null;
}

/// Sets up the machine at the start of block `b`, which runs after the call that ends block `from`.
pub fn enter(self: *Builder, b: u32, from: u32) !void {
    const v = &self.v;
    const block = &self.blocks[b];
    const old = &self.blocks[from].out;
    const s = &block.out;
    const call = self.blocks[from].exit.call;
    self.focus(b, &s.facts);
    var carry: Carry = .{ .v = v, .old = &old.facts, .new = &s.facts };
    for (old.stack.items) |id| try s.stack.append(v.arena, try carry.value(id));
    const ok = try v.share(.{ .tag = .called, .block = 0, .range = .below(1) }, &.{});
    try s.stack.append(v.arena, ok);
    s.words = try carry.value(old.words);
    s.real = old.real;
    s.writable = old.writable;
    for (old.pieces.items) |piece| {
        var copy = piece;
        copy.value = try carry.value(piece.value);
        try s.pieces.append(v.arena, copy);
    }
    for (old.slots.items) |slot| {
        const value = if (call.keeps and slot.value != no) try carry.value(slot.value) else no;
        try s.slots.append(v.arena, .{
            .key = try carry.value(slot.key),
            .index = try carry.value(slot.index),
            .value = value,
        });
    }
    var m: Machine = .{ .v = v, .s = s, .low = self.low };
    try receive(&m, call.out);
    block.entry = try s.clone(v.arena);
}

/// Puts the output of the call into memory.
fn receive(m: *Machine, out: Region) !void {
    var i: u32 = 0;
    while (32 * i < out.len) : (i += 1) {
        const at = out.at + 32 * i;
        const n = @min(out.len - 32 * i, 32);
        const old = try memory.shift(m.v, .shl, 32 - n, (try memory.peek(m.v, m.s, at, n)).?);
        const word = try m.v.share(.{ .tag = .returned_over, .block = 0, .a = old, .imm = i }, &.{});
        const value = try memory.shift(m.v, .shr, 32 - n, word);
        try memory.put(m, .{ .at = at, .len = n, .value = value, .dirty = true });
    }
}

/// Brings values over a call.
const Carry = struct {
    v: *ir.Values,
    /// What was known before the call, and what is known behind it.
    old: *std.ArrayList(ir.Fact),
    new: *std.ArrayList(ir.Fact),

    fn value(self: *Carry, id: Id) !Id {
        self.v.facts = self.old;
        const range = self.v.range(id);
        self.v.facts = self.new;
        if (range.single()) |x| return self.v.int(x);
        const made = try self.again(id, 0) orelse
            try self.v.share(.{ .tag = .reload, .block = 0, .imm = id, .range = range }, &.{});
        try self.v.learn(made, range);
        return made;
    }

    /// Computes a cheap value again, or returns null.
    fn again(self: *Carry, id: Id, depth: u32) error{OutOfMemory}!?Id {
        var n = self.v.node(id);
        if (n.tag == .constant) return id;
        switch (n.tag) {
            .address, .origin, .caller, .callvalue, .calldatasize, .gasprice, .coinbase, .timestamp => {},
            .number, .prevrandao, .gaslimit, .chainid, .basefee, .blobbasefee => {},
            .calldata, .add, .sub, .@"and", .@"or", .xor, .not, .shl, .shr, .lt, .eq, .iszero => {
                if (depth == 3) return null;
                if (n.a != no) n.a = try self.again(n.a, depth + 1) orelse return null;
                if (n.b != no) n.b = try self.again(n.b, depth + 1) orelse return null;
            },
            else => return null,
        }
        return try self.v.share(.{ .tag = n.tag, .block = 0, .a = n.a, .b = n.b, .imm = n.imm, .range = n.range }, &.{});
    }
};
