//! Runs a contract on known and unknown values and records what is left to do at run time.
//!
//! Blocks are visited so that every block has a visited predecessor. Where ways meet, a part of the
//! machine that differs between them becomes a parameter. A block that heads a loop is entered with
//! the assumption that the loop changes nothing. Every wrong assumption is remembered in the plan of
//! the block and the contract is built again, until all assumptions hold.
const std = @import("std");
const types = @import("../types.zig");
const flow = @import("flow.zig");
const ir = @import("ir.zig");
const opcode = @import("op.zig");
const order_zig = @import("order.zig");
const lower = @import("lower.zig");
const assume = @import("assume.zig");
const join = @import("join.zig");
const program = @import("program.zig");
const machine = @import("machine.zig");
const storage = @import("storage.zig");
const calls = @import("calls.zig");
const Code = @import("code.zig").Code;

const Allocator = std.mem.Allocator;
const Id = ir.Id;
const Block = program.Block;
const Edge = program.Edge;
const Op = opcode.Op;
const Status = types.Status;

pub const Options = struct {
    fork: types.Fork = .osaka,
    /// Assume that computed memory offsets stay above the memory that Solidity reserves. The
    /// generated code checks it.
    speculate: bool = true,
};

/// Passes until the builder gives up.
const pass_limit = 48;

pub const Builder = struct {
    /// Lives as long as the result.
    lasting: Allocator,
    /// Emptied before every pass.
    scratch: *std.heap.ArenaAllocator,
    code: *const Code,
    options: Options,
    graph: flow.Graph,
    order: *const order_zig.Order,
    /// Visiting order and its inverse.
    sequence: []const u32,
    position: []const u32,
    plans: []join.Plan,
    /// Blocks with SSTORE.
    stores: []const bool,
    /// The block with the call before a block that runs after a call.
    callers: []const u32,
    low: u32,
    passes: u32 = 0,

    v: ir.Values = undefined,
    blocks: []Block = undefined,
    start: machine.State = .{},
    nowhere: std.ArrayList(Id) = .empty,

    /// Points the value table to the place where new nodes go.
    pub fn focus(self: *Builder, block: u32, facts: *std.ArrayList(ir.Fact)) void {
        const list = if (block == self.order.root) &self.nowhere else &self.blocks[block].body;
        self.v.block = block;
        self.v.body = list;
        self.v.effects = list;
        self.v.facts = facts;
    }

    fn run(self: *Builder) !void {
        while (!try self.pass()) {
            self.passes += 1;
            if (self.passes > pass_limit) return error.Unstable;
        }
        for (self.sequence) |b| if (self.blocks[b].reached) try join.ways(self, b);
    }

    fn pass(self: *Builder) !bool {
        _ = self.scratch.reset(.retain_capacity);
        const arena = self.scratch.allocator();
        self.blocks = try arena.alloc(Block, self.graph.blocks.len);
        @memset(self.blocks, .{});
        self.start = .{};
        self.nowhere = .empty;
        self.v = .{
            .arena = arena,
            .order = self.order,
            .body = &self.nowhere,
            .effects = &self.nowhere,
            .block = self.order.root,
            .facts = &self.start.facts,
        };
        self.start.words = try self.v.int(0);
        for (self.sequence) |b| {
            if (self.graph.blocks[b].resumed) {
                const from = self.callers[b];
                if (!self.blocks[from].reached or self.blocks[from].exit != .call) continue;
                try calls.enter(self, b, from);
            } else if (!try join.enter(self, b)) continue;
            self.blocks[b].reached = true;
            self.focus(b, &self.blocks[b].out.facts);
            try self.walk(b);
        }
        var stable = true;
        for (self.sequence) |b| {
            if (self.blocks[b].reached and !try join.verify(self, b)) stable = false;
        }
        return stable;
    }

    fn walk(self: *Builder, b: u32) !void {
        const block = &self.blocks[b];
        const source = self.graph.blocks[b];
        var m: machine.Machine = .{ .v = &self.v, .s = &block.out, .low = self.low };
        if (self.order.place[b].back) _ = try m.effect(.{ .tag = .bound, .block = b });
        var pc = source.pc;
        var target: Id = ir.no;
        var condition: Id = ir.no;
        for (0..source.ops) |_| {
            const byte = self.code.at(pc);
            const op: Op = @fromBackingInt(byte);
            const gas = opcode.info(self.options.fork, byte).?.gas;
            switch (op) {
                .stop => return lower.finish(&m, .success, try m.int(0), try m.int(0)),
                .ret, .revert => {
                    const off = m.pop();
                    const result: Status = if (op == .ret) .success else .revert;
                    return lower.finish(&m, result, off, m.pop());
                },
                .jump => {
                    m.gas += gas;
                    target = m.pop();
                },
                .jumpi => {
                    m.gas += gas;
                    target = m.pop();
                    condition = m.pop();
                },
                .call, .delegatecall, .staticcall => {
                    block.exit = .{ .call = try calls.run(&m, op) };
                    block.exit.call.to = source.exit.call;
                    return;
                },
                .callcode, .create, .create2, .selfdestruct => return lower.leave(&m, byte),
                else => if (!try lower.run(&m, self.code, op, byte, pc, gas)) return,
            }
            pc += 1 + opcode.immediate(byte);
        }
        try self.finish(b, &m, target, condition);
    }

    fn finish(self: *Builder, b: u32, m: *machine.Machine, target: Id, condition: Id) !void {
        const block = &self.blocks[b];
        switch (self.graph.blocks[b].exit) {
            .goto => |to| {
                try m.settle();
                block.exit = switch (to) {
                    .table => |cases| .{ .table = .{ .value = target, .cases = cases } },
                    else => .{ .goto = way(to) },
                };
            },
            .branch => |to| {
                try m.settle();
                if (self.v.constant(condition)) |value| {
                    block.exit = .{ .goto = way(if (value != 0) to.yes else to.no) };
                    return;
                }
                if (to.yes == .table or to.no == .table) return lower.leave(m, 0x57);
                block.exit = .{ .branch = .{ .condition = condition, .yes = way(to.yes), .no = way(to.no) } };
                block.yes = try block.out.facts.clone(self.v.arena);
                block.no = try block.out.facts.clone(self.v.arena);
                self.v.facts = &block.yes;
                try assume.condition(&self.v, condition, true);
                self.v.facts = &block.no;
                try assume.condition(&self.v, condition, false);
                self.v.facts = &block.out.facts;
            },
            .leave => |why| switch (why) {
                .invalid => try lower.halt(m, .invalid_opcode),
                .underflow => try lower.halt(m, .stack_underflow),
                .overflow => try lower.halt(m, .stack_overflow),
                else => try lower.leave(m, 0),
            },
            .call => return error.UnexpectedOpcode,
        }
    }
};

fn way(to: flow.Target) Edge {
    return switch (to) {
        .block => |id| .{ .block = id },
        .bad => .bad,
        .cold, .table => .cold,
    };
}

/// Builds the values of a contract. The result lives in `lasting` and in `scratch`.
pub fn build(
    lasting: Allocator,
    scratch: *std.heap.ArenaAllocator,
    code: *const Code,
    graph: flow.Graph,
    options: Options,
) !program.Program {
    var current = graph;
    for (0..8) |_| {
        const builder = try prepare(lasting, scratch, code, current, options);
        try builder.run();
        const smaller = try join.prune(builder) orelse return .{
            .graph = builder.graph,
            .order = builder.order,
            .values = &builder.v,
            .blocks = builder.blocks,
        };
        current = smaller;
    }
    return error.Unstable;
}

fn prepare(
    lasting: Allocator,
    scratch: *std.heap.ArenaAllocator,
    code: *const Code,
    graph: flow.Graph,
    options: Options,
) !*Builder {
    const n: u32 = @intCast(graph.blocks.len);
    const order = try lasting.create(order_zig.Order);
    order.* = try order_zig.analyze(lasting, try edges(lasting, graph), n);
    const sequence = try visiting(lasting, graph);
    const position = try lasting.alloc(u32, n);
    for (sequence, 0..) |b, i| position[b] = @intCast(i);
    const plans = try lasting.alloc(join.Plan, n);
    @memset(plans, .{});
    const stores = try lasting.alloc(bool, n);
    for (graph.blocks, stores) |block, *flag| flag.* = hasStore(code, block);
    const callers = try lasting.alloc(u32, n);
    @memset(callers, 0);
    for (graph.blocks, 0..) |block, i| if (block.exit == .call) {
        callers[block.exit.call] = @intCast(i);
    };
    const builder = try lasting.create(Builder);
    builder.* = .{
        .lasting = lasting,
        .scratch = scratch,
        .code = code,
        .options = options,
        .graph = graph,
        .order = order,
        .sequence = sequence,
        .position = position,
        .plans = plans,
        .stores = stores,
        .callers = callers,
        .low = if (options.speculate and solidity(code)) 0x80 else 0,
    };
    return builder;
}

/// Solidity starts with PUSH 0x80 (or 0x60) PUSH 0x40 MSTORE and keeps what lies below for itself.
fn solidity(code: *const Code) bool {
    const n = @min(code.bytes.len, 8);
    return std.mem.indexOf(u8, code.bytes[0..n], &.{ 0x60, 0x40, 0x52 }) != null;
}

fn hasStore(code: *const Code, block: flow.Block) bool {
    var pc = block.pc;
    for (0..block.ops) |_| {
        const byte = code.at(pc);
        if (byte == @backingInt(Op.sstore)) return true;
        pc += 1 + opcode.immediate(byte);
    }
    return false;
}

const Lists = struct {
    arena: Allocator,
    list: *std.ArrayList(u32),

    fn add(self: Lists, id: u32) error{OutOfMemory}!void {
        try self.list.append(self.arena, id);
    }
};

/// Successors of every block. An extra node at the end enters block 0 and the blocks behind calls.
fn edges(arena: Allocator, graph: flow.Graph) ![]const []const u32 {
    const out = try arena.alloc([]const u32, graph.blocks.len + 1);
    var root: std.ArrayList(u32) = .empty;
    for (graph.blocks, 0..) |block, i| {
        var list: std.ArrayList(u32) = .empty;
        try flow.successors(block.exit, Lists{ .arena = arena, .list = &list }, Lists.add);
        out[i] = list.items;
        if (block.resumed) try root.append(arena, @intCast(i));
    }
    // The depth-first search numbers the last one first.
    try root.append(arena, 0);
    out[graph.blocks.len] = root.items;
    return out;
}

/// Reverse postorder of the graph with the ways through calls.
fn visiting(arena: Allocator, graph: flow.Graph) ![]const u32 {
    const n = graph.blocks.len;
    const lists = try arena.alloc([]const u32, n);
    for (graph.blocks, lists) |block, *out| {
        var list: std.ArrayList(u32) = .empty;
        const visit: Lists = .{ .arena = arena, .list = &list };
        try flow.successors(block.exit, visit, Lists.add);
        if (block.exit == .call) try visit.add(block.exit.call);
        out.* = list.items;
    }
    const order = try order_zig.analyze(arena, lists, 0);
    return order.rpo;
}
