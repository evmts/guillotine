//! Control flow of one contract as a graph of block instances.
//!
//! A block instance is a piece of straight-line code together with its stack height and the jump
//! destinations that lie on its stack. Code that is reached with other return addresses gets its
//! own instance, so internal function calls are cloned per call site and their return jumps have
//! one constant target. The height is part of the identity, so every stack slot is a compile-time
//! position. A jump whose target stays unknown becomes a table over all jump destinations.
const std = @import("std");
const types = @import("../types.zig");
const opcode = @import("op.zig");
const eval = @import("eval.zig");
const selector = @import("selector.zig");
const Code = @import("code.zig").Code;

const Op = opcode.Op;
const Allocator = std.mem.Allocator;

pub const stack_limit = 1024;

/// Limits against code that calls itself: instances of one block, and copies of one jump destination
/// on the stack. What lies beyond is left to the interpreter.
const max_instances = 96;
const max_repeats = 4;

pub const Options = struct {
    fork: types.Fork = .osaka,
    /// Function selectors to compile, at most 127; all when empty. A call with another selector
    /// leaves the compiled subset at run time. Calls without a selector are always compiled.
    selectors: []const u32 = &.{},
    max_blocks: u32 = 6000,
    /// Compile jumps with an unknown target as tables. Otherwise they leave the compiled subset.
    tables: bool = true,
};

/// What is known about a stack slot without looking at the state.
pub const Abs = struct {
    kind: enum { unknown, constant, word0, size, selector, truth } = .unknown,
    /// Pushed as a constant and a valid jump destination.
    label: bool = false,
    /// The constant, or for `truth` the selectors for which the condition may hold (low half)
    /// and may fail (high half).
    value: u256 = 0,

    pub fn constant(value: u256) Abs {
        return .{ .kind = .constant, .value = value };
    }
};

pub const Case = struct { pc: u32, block: u32 };

pub const Target = union(enum) {
    block: u32,
    /// The destination is not a JUMPDEST.
    bad,
    /// Not compiled: the transaction leaves the compiled subset.
    cold,
    /// Unknown destination.
    table: []const Case,
};

pub const Leave = enum { stop, ret, revert, invalid, underflow, overflow, unsupported };

pub const Exit = union(enum) {
    /// A jump, or running into the next block.
    goto: Target,
    branch: struct { yes: Target, no: Target },
    leave: Leave,
    /// An external call. The frame continues in the given block.
    call: u32,
};

pub const Block = struct {
    pc: u32,
    /// Offset after the last executed opcode.
    end: u32 = 0,
    /// Executed opcodes.
    ops: u32 = 0,
    /// Stack at the entry, bottom first.
    entry: []Abs,
    live: u128,
    exit: Exit = .{ .leave = .stop },
    /// Entered when an external call returns.
    resumed: bool,
    queued: bool = false,
    next: u32 = none,
};
const none: u32 = 0xffff_ffff;

pub const Graph = struct {
    /// Block 0 is the entry of the contract.
    blocks: []Block,
    /// True when a limit was reached. The paths behind it leave the compiled subset.
    cut: bool,
};

/// Builds the graph of the code that can be reached. Results live in `arena`.
pub fn build(arena: Allocator, code: *const Code, options: Options) !Graph {
    if (options.selectors.len > 127) return error.TooManySelectors;
    var flow: Flow = .{ .arena = arena, .code = code, .options = options };
    try flow.run();
    if (flow.cut and options.tables and flow.tabled) {
        var plain = options;
        plain.tables = false;
        flow = .{ .arena = arena, .code = code, .options = plain };
        try flow.run();
    }
    return .{ .blocks = try compact(arena, flow.blocks.items), .cut = flow.cut };
}

/// Calls `visit` with every block that control may reach directly from `exit`.
pub fn successors(exit: Exit, context: anytype, comptime visit: fn (@TypeOf(context), u32) error{OutOfMemory}!void) !void {
    switch (exit) {
        .goto => |to| try each(to, context, visit),
        .branch => |b| {
            try each(b.yes, context, visit);
            try each(b.no, context, visit);
        },
        .leave, .call => {},
    }
}

fn each(to: Target, context: anytype, comptime visit: fn (@TypeOf(context), u32) error{OutOfMemory}!void) !void {
    switch (to) {
        .block => |id| try visit(context, id),
        .table => |cases| for (cases) |case| try visit(context, case.block),
        .bad, .cold => {},
    }
}

const Flow = struct {
    arena: Allocator,
    code: *const Code,
    options: Options,
    blocks: std.ArrayList(Block) = .empty,
    index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Blocks to simulate, first in first out, so that a cut hits the deepest code.
    work: std.ArrayList(u32) = .empty,
    head: usize = 0,
    /// Instances per code offset.
    count: []u16 = &.{},
    stack: std.ArrayList(Abs) = .empty,
    cut: bool = false,
    tabled: bool = false,

    fn run(self: *Flow) !void {
        self.count = try self.arena.alloc(u16, self.code.bytes.len + 1);
        @memset(self.count, 0);
        _ = try self.enter(0, selector.all(self.options.selectors));
        while (self.head < self.work.items.len) {
            const id = self.work.items[self.head];
            self.head += 1;
            self.blocks.items[id].queued = false;
            try self.simulate(id);
        }
    }

    fn simulate(self: *Flow, id: u32) !void {
        const start = self.blocks.items[id];
        self.stack.clearRetainingCapacity();
        try self.stack.appendSlice(self.arena, start.entry);
        var pc = start.pc;
        var ops: u32 = 0;
        const exit: Exit = while (true) {
            if ((ops > 0 or start.resumed) and self.code.dest(pc)) {
                break .{ .goto = try self.enter(pc, start.live) };
            }
            const byte = self.code.at(pc);
            const op: Op = @fromBackingInt(byte);
            const at = pc;
            pc += 1 + opcode.immediate(byte);
            const info = opcode.info(self.options.fork, byte) orelse break .{ .leave = .invalid };
            const height = self.stack.items.len;
            if (height < info.in) break .{ .leave = .underflow };
            if (height - info.in + info.out > stack_limit) break .{ .leave = .overflow };
            ops += 1;
            if (try self.finish(id, op, pc, start.live)) |exit| break exit;
            try self.step(op, byte, at);
        };
        const block = &self.blocks.items[id];
        block.end = pc;
        block.ops = ops;
        block.exit = exit;
    }

    /// The exit of an opcode that ends a block.
    fn finish(self: *Flow, id: u32, op: Op, next: u32, live: u128) !?Exit {
        switch (op) {
            .stop => return .{ .leave = .stop },
            .ret => return .{ .leave = .ret },
            .revert => return .{ .leave = .revert },
            .create, .create2, .selfdestruct, .callcode => return .{ .leave = .unsupported },
            .jump => {
                const to = self.pop();
                return .{ .goto = try self.jump(to, live) };
            },
            .jumpi => {
                const to = self.pop();
                const condition = self.pop();
                return try self.branch(to, condition, next, live);
            },
            .call, .delegatecall, .staticcall => {
                self.stack.items.len -= opcode.info(self.options.fork, @backingInt(op)).?.in;
                try self.stack.append(self.arena, .{});
                return .{ .call = try self.returned(id, next, live) };
            },
            else => return null,
        }
    }

    fn branch(self: *Flow, to: Abs, condition: Abs, next: u32, live: u128) !Exit {
        if (condition.kind == .constant) {
            const target = if (condition.value != 0) try self.jump(to, live) else try self.enter(next, live);
            return .{ .goto = target };
        }
        var yes = live;
        var no = live;
        if (condition.kind == .truth) {
            yes &= @truncate(condition.value);
            no &= @truncate(condition.value >> 128);
        }
        const taken: Target = if (yes == 0) .cold else try self.jump(to, yes);
        const other: Target = if (no == 0) .cold else try self.enter(next, no);
        return .{ .branch = .{ .yes = taken, .no = other } };
    }

    fn jump(self: *Flow, to: Abs, live: u128) !Target {
        if (to.kind == .constant) {
            if (!self.code.dest(to.value)) return .bad;
            return self.enter(@intCast(to.value), live);
        }
        if (!self.options.tables) return .cold;
        self.tabled = true;
        var cases: std.ArrayList(Case) = .empty;
        var it = self.code.dests.iterator(.{});
        while (it.next()) |pc| {
            switch (try self.enter(@intCast(pc), live)) {
                .block => |id| try cases.append(self.arena, .{ .pc = @intCast(pc), .block = id }),
                else => return .cold,
            }
        }
        return .{ .table = cases.items };
    }

    /// The block that continues after an external call of block `id`.
    fn returned(self: *Flow, id: u32, pc: u32, live: u128) !u32 {
        switch (self.blocks.items[id].exit) {
            .call => |old| {
                try self.join(old, live);
                return old;
            },
            else => return self.create(pc, live, true),
        }
    }

    /// Finds or creates the instance of `pc` for the current stack.
    fn enter(self: *Flow, pc: u32, live: u128) !Target {
        const slot = try self.index.getOrPut(self.arena, self.key(pc));
        if (!slot.found_existing) slot.value_ptr.* = none;
        var id = slot.value_ptr.*;
        while (id != none) : (id = self.blocks.items[id].next) {
            if (!self.matches(id, pc)) continue;
            try self.join(id, live);
            return .{ .block = id };
        }
        const count = &self.count[@min(pc, self.count.len - 1)];
        if (self.blocks.items.len >= self.options.max_blocks or count.* >= max_instances or self.repeats()) {
            self.cut = true;
            return .cold;
        }
        count.* += 1;
        const first = slot.value_ptr.*;
        const made = try self.create(pc, live, false);
        self.blocks.items[made].next = first;
        self.index.getPtr(self.key(pc)).?.* = made;
        return .{ .block = made };
    }

    /// True when a jump destination lies on the stack too often, which only recursion does.
    fn repeats(self: *const Flow) bool {
        const items = self.stack.items;
        for (items, 0..) |slot, i| {
            if (!slot.label) continue;
            var same: u32 = 0;
            for (items[0..i]) |other| same += @intFromBool(other.label and other.value == slot.value);
            if (same >= max_repeats) return true;
        }
        return false;
    }

    fn create(self: *Flow, pc: u32, live: u128, resumed: bool) !u32 {
        const id: u32 = @intCast(self.blocks.items.len);
        const entry = try self.arena.dupe(Abs, self.stack.items);
        try self.blocks.append(self.arena, .{ .pc = pc, .entry = entry, .live = live, .resumed = resumed });
        try self.queue(id);
        return id;
    }

    fn queue(self: *Flow, id: u32) !void {
        if (self.blocks.items[id].queued) return;
        self.blocks.items[id].queued = true;
        try self.work.append(self.arena, id);
    }

    fn key(self: *const Flow, pc: u32) u64 {
        var hash: std.hash.Wyhash = .init(pc);
        hash.update(std.mem.asBytes(&self.stack.items.len));
        for (self.stack.items, 0..) |slot, i| {
            if (!slot.label) continue;
            const place = [2]u64{ i, @truncate(slot.value) };
            hash.update(std.mem.asBytes(&place));
        }
        return hash.final();
    }

    fn matches(self: *const Flow, id: u32, pc: u32) bool {
        const block = self.blocks.items[id];
        if (block.pc != pc or block.resumed or block.entry.len != self.stack.items.len) return false;
        for (block.entry, self.stack.items) |a, b| {
            if (a.label != b.label) return false;
            if (a.label and a.value != b.value) return false;
        }
        return true;
    }

    /// Merges the current stack into the entry of a block and queues it when that changed.
    fn join(self: *Flow, id: u32, live: u128) !void {
        const block = &self.blocks.items[id];
        var changed = false;
        for (block.entry, self.stack.items) |*old, new| {
            if (old.kind == new.kind and old.value == new.value) continue;
            if (old.kind == .unknown) continue;
            const both = old.kind == .truth and new.kind == .truth;
            const value = old.value | new.value;
            if (both and value == old.value) continue;
            old.* = if (both) .{ .kind = .truth, .value = value } else .{};
            changed = true;
        }
        if (live & ~block.live != 0) {
            block.live |= live;
            changed = true;
        }
        if (changed) try self.queue(id);
    }

    fn pop(self: *Flow) Abs {
        const top = self.stack.items.len - 1;
        defer self.stack.items.len = top;
        return self.stack.items[top];
    }

    fn step(self: *Flow, op: Op, byte: u8, pc: u32) !void {
        const items = self.stack.items;
        if (byte >= 0x60 and byte < 0x80 or op == .push0) {
            const value = self.code.push(pc);
            var slot: Abs = .constant(value);
            slot.label = self.code.dest(value);
            return self.stack.append(self.arena, slot);
        }
        if (byte >= 0x80 and byte < 0x90) return self.stack.append(self.arena, items[items.len - (byte - 0x7f)]);
        if (byte >= 0x90 and byte < 0xa0) {
            std.mem.swap(Abs, &items[items.len - 1], &items[items.len - 1 - (byte - 0x8f)]);
            return;
        }
        const info = opcode.info(self.options.fork, byte).?;
        var args: [3]Abs = @splat(.{});
        for (0..@min(info.in, 3)) |i| args[i] = items[items.len - 1 - i];
        self.stack.items.len -= info.in;
        if (info.out == 0) return;
        const value: Abs = switch (op) {
            .pc => .constant(pc),
            .codesize => .constant(self.code.bytes.len),
            else => self.result(op, info.in, args),
        };
        try self.stack.append(self.arena, value);
    }

    fn result(self: *const Flow, op: Op, in: u8, args: [3]Abs) Abs {
        const known = for (args[0..@min(in, 3)]) |arg| {
            if (arg.kind != .constant) break false;
        } else in > 0;
        if (known) {
            const value = eval.apply(op, args[0].value, args[1].value, args[2].value);
            if (value) |v| return .constant(v);
        }
        if (self.options.selectors.len == 0) return .{};
        return selector.follow(self.options.selectors, op, args[0], args[1]);
    }
};

/// Drops the blocks that cannot be reached and numbers the others in the order of discovery.
pub fn compact(arena: Allocator, blocks: []const Block) ![]Block {
    const map = try arena.alloc(u32, blocks.len);
    @memset(map, none);
    var order: std.ArrayList(u32) = .empty;
    const Visit = struct {
        arena: Allocator,
        map: []u32,
        order: *std.ArrayList(u32),
        fn add(v: @This(), id: u32) error{OutOfMemory}!void {
            if (v.map[id] != none) return;
            v.map[id] = @intCast(v.order.items.len);
            try v.order.append(v.arena, id);
        }
    };
    const visit: Visit = .{ .arena = arena, .map = map, .order = &order };
    try visit.add(0);
    var at: usize = 0;
    while (at < order.items.len) : (at += 1) {
        const exit = blocks[order.items[at]].exit;
        try successors(exit, visit, Visit.add);
        if (exit == .call) try visit.add(exit.call);
    }
    const out = try arena.alloc(Block, order.items.len);
    for (order.items, out) |id, *block| {
        block.* = blocks[id];
        block.exit = try rename(arena, blocks[id].exit, map);
    }
    return out;
}

fn rename(arena: Allocator, exit: Exit, map: []const u32) !Exit {
    return switch (exit) {
        .goto => |to| .{ .goto = try renamed(arena, to, map) },
        .branch => |b| .{ .branch = .{
            .yes = try renamed(arena, b.yes, map),
            .no = try renamed(arena, b.no, map),
        } },
        .call => |id| .{ .call = map[id] },
        .leave => exit,
    };
}

fn renamed(arena: Allocator, to: Target, map: []const u32) !Target {
    switch (to) {
        .block => |id| return .{ .block = map[id] },
        .table => |cases| {
            const out = try arena.dupe(Case, cases);
            for (out) |*case| case.block = map[case.block];
            return .{ .table = out };
        },
        .bad, .cold => return to,
    }
}
