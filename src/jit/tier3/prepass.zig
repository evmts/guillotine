//! Per-block planning for the Tier 3 emitter, on top of `analysis.zig`.
//!
//! One symbolic walk of every block decides, before any IR exists:
//!
//! - how the block ends: a JUMP or JUMPI whose destination is a PUSH that
//!   only moved on the stack (DUP, SWAP) is static, any other is dynamic;
//! - which entry stack items the block reads (`carry`). A static edge passes
//!   exactly those as SSA values (phi operands) and leaves every other item
//!   in the in-memory stack, so values cross blocks in registers;
//! - whether the block needs its own stack bounds check on static entry, or
//!   every static predecessor's check already implies it.
//!
//! The emitter follows `Plan.term` rather than deciding again, so the phis a
//! block was given always match the edges that reach it.

const std = @import("std");
const root = @import("../root.zig");
const analysis = @import("../analysis.zig");
const guess = @import("guess.zig");

const Instr = analysis.Instr;

/// Entry items deeper than this are never carried; they stay in memory.
pub const max_carry_depth = 32;

pub const Target = union(enum) {
    /// Index into `Analysis.blocks`.
    block: u32,
    /// A constant destination that is not a JUMPDEST.
    invalid,
};

pub const Term = union(enum) {
    /// The block ends without a jump: an exit, or fallthrough.
    none,
    jump: Target,
    jump_dynamic,
    jumpi: Target,
    jumpi_dynamic,
};

pub const Plan = struct {
    /// Bit `k`: the block reads the entry item at depth `k` (0 is the top).
    carry: u32 = 0,
    term: Term = .none,
    /// Reached by fallthrough or by a static jump.
    static_entry: bool = false,
    /// Reached from the dynamic dispatch (or, for block 0, from the caller).
    dynamic_entry: bool = false,
    /// Some static predecessor does not imply this block's stack bounds.
    static_check: bool = false,
    /// Net stack height change from block entry to its terminator's edges.
    delta: i32 = 0,
    /// Control can reach the block from block 0. Others get no IR.
    reachable: bool = false,
    /// Bit `k`: the entry item at depth `k` is inside the block's checked
    /// window and still in its slot, untouched, when the block ends.
    alive: u32 = 0,
    /// Bit `k`: the block POPs the entry item at depth `k` without reading
    /// it, so no predecessor has to write that item to memory.
    dead: u32 = 0,
    /// Likely destinations of the dynamic JUMP that ends the block (block
    /// numbers); the emitter tests each before the dispatch. See `guess.zig`.
    guesses: [guess.max_guesses]u32 = undefined,
    guess_count: u8 = 0,

    pub fn guessed(self: *const Plan) []const u32 {
        return self.guesses[0..self.guess_count];
    }
};

pub const Plans = struct {
    items: []Plan = &.{},
    has_dynamic_jump: bool = false,

    pub fn deinit(self: *Plans, allocator: std.mem.Allocator) void {
        allocator.free(self.items);
        self.items = &.{};
    }
};

const Sym = union(enum) {
    /// The entry item at this depth, never touched.
    entry: u16,
    /// A PUSH at this pc.
    konst: u16,
    other,
};

/// True for opcodes whose operands a context helper reads from the in-memory
/// stack: an untouched entry item is already there and is not a read.
fn helperReads(kind: analysis.Kind) bool {
    return switch (kind) {
        .exp, .keccak, .mcopy, .ret, .revert, .host, .host_exit => true,
        else => false,
    };
}

const Walk = struct {
    allocator: std.mem.Allocator,
    /// Entry items at this depth or deeper are never carried.
    limit: u8 = max_carry_depth,
    syms: std.ArrayList(Sym) = .empty,
    /// Per item of `syms`: where its value came from. Unlike `syms`, reading
    /// an item does not forget this.
    from: std.ArrayList(Sym) = .empty,
    tracked: u16 = 0,
    carry: u32 = 0,
    dead: u32 = 0,

    fn reset(self: *Walk) void {
        self.syms.clearRetainingCapacity();
        self.from.clearRetainingCapacity();
        self.tracked = 0;
        self.carry = 0;
        self.dead = 0;
    }

    fn need(self: *Walk, count: usize) error{OutOfMemory}!void {
        while (self.syms.items.len < count) {
            try self.syms.insert(self.allocator, 0, .{ .entry = self.tracked });
            try self.from.insert(self.allocator, 0, .{ .entry = self.tracked });
            self.tracked += 1;
        }
    }

    fn read(self: *Walk, index: usize) void {
        switch (self.syms.items[index]) {
            .entry => |depth| {
                if (depth < self.limit) self.carry |= @as(u32, 1) << @intCast(depth);
                self.syms.items[index] = .other;
            },
            else => {},
        }
    }

    fn step(self: *Walk, instr: Instr) error{OutOfMemory}!void {
        const shape = instr.shape();
        switch (instr.kind) {
            .push => {
                try self.syms.append(self.allocator, .{ .konst = instr.pc });
                try self.from.append(self.allocator, .{ .konst = instr.pc });
            },
            .pop => {
                try self.need(1);
                switch (self.syms.items[self.syms.items.len - 1]) {
                    .entry => |depth| if (depth < 32) {
                        self.dead |= @as(u32, 1) << @intCast(depth);
                    },
                    else => {},
                }
                self.syms.items.len -= 1;
                self.from.items.len -= 1;
            },
            .dup => {
                const depth: usize = instr.op - 0x7F;
                try self.need(depth);
                const index = self.syms.items.len - depth;
                self.read(index);
                try self.syms.append(self.allocator, self.syms.items[index]);
                try self.from.append(self.allocator, self.from.items[index]);
            },
            .swap => {
                const depth: usize = instr.op - 0x8F;
                try self.need(depth + 1);
                const top = self.syms.items.len - 1;
                self.read(top);
                self.read(top - depth);
                std.mem.swap(Sym, &self.syms.items[top], &self.syms.items[top - depth]);
                std.mem.swap(Sym, &self.from.items[top], &self.from.items[top - depth]);
            },
            else => {
                try self.need(shape.pops);
                const len = self.syms.items.len;
                if (!helperReads(instr.kind)) {
                    for (len - shape.pops..len) |index| self.read(index);
                }
                self.syms.items.len = len - shape.pops;
                self.from.items.len = len - shape.pops;
                try self.syms.appendNTimes(self.allocator, .other, shape.pushes);
                try self.from.appendNTimes(self.allocator, .other, shape.pushes);
            },
        }
    }

    /// The entry items that are still untouched in their slots.
    fn alive(self: *const Walk) u32 {
        var mask: u32 = 0;
        const window = @min(self.syms.items.len, self.tracked);
        for (self.syms.items[0..window], 0..) |sym, index| {
            const depth = self.tracked - 1 - index;
            if (sym == .entry and depth < self.limit) mask |= @as(u32, 1) << @intCast(depth);
        }
        return mask;
    }

    /// The origin of the item `depth` below the top, for `guess.zig`.
    fn origin(self: *const Walk, depth: usize, resolver: Resolver) guess.Origin {
        const len = self.from.items.len;
        if (depth >= len) {
            // Below everything the block touched: an entry item, shifted by
            // the block's net height change.
            const entry = @as(i64, @intCast(depth)) - self.delta();
            return if (entry >= 0 and entry < guess.width) .{ .entry = @intCast(entry) } else .other;
        }
        return switch (self.from.items[len - 1 - depth]) {
            .entry => |entry| if (entry < guess.width) .{ .entry = entry } else .other,
            .konst => |pc| if (resolver.dest(pc)) |block| .{ .dest = block } else .other,
            .other => .other,
        };
    }

    fn summary(self: *const Walk, resolver: Resolver) guess.Summary {
        var out = guess.Summary{};
        for (&out.exit, 0..) |*slot, depth| slot.* = self.origin(depth, resolver);
        return out;
    }

    fn delta(self: *const Walk) i32 {
        return @as(i32, @intCast(self.syms.items.len)) - @as(i32, self.tracked);
    }
};

/// Resolves the PUSH at a pc to the JUMPDEST block it names, if any.
const Resolver = struct {
    code: []const u8,
    kinds: *const analysis.KindTable,
    an: *const analysis.Analysis,

    fn dest(self: Resolver, pc: u16) ?u32 {
        const value = Instr.decode(self.code, self.kinds, pc).immediate(self.code);
        return self.an.destBlock(value);
    }
};

fn targetOf(an: *const analysis.Analysis, code: []const u8, kinds: *const analysis.KindTable, sym: Sym) ?Target {
    const pc = switch (sym) {
        .konst => |at| at,
        else => return null,
    };
    const value = Instr.decode(code, kinds, pc).immediate(code);
    const index = an.destBlock(value) orelse return .invalid;
    return .{ .block = index };
}

/// The blocks a block reaches on static edges: its constant jump target,
/// the block it falls into, and the guessed destinations of a dynamic JUMP.
const Successors = struct {
    list: [2 + guess.max_guesses]u32 = undefined,
    len: u8 = 0,
    at: u8 = 0,

    fn of(blocks: []const analysis.Block, plans: []const Plan, index: usize) Successors {
        var out = Successors{};
        switch (plans[index].term) {
            .jump, .jumpi => |target| switch (target) {
                .block => |to| out.push(to),
                .invalid => {},
            },
            else => {},
        }
        if (blocks[index].falls_through and index + 1 < blocks.len) out.push(@intCast(index + 1));
        for (plans[index].guessed()) |to| out.push(to);
        return out;
    }

    fn push(self: *Successors, to: u32) void {
        self.list[self.len] = to;
        self.len += 1;
    }

    fn next(self: *Successors) ?u32 {
        if (self.at == self.len) return null;
        self.at += 1;
        return self.list[self.at - 1];
    }
};

/// Fills `Plan.guesses` for every reachable dynamic JUMP: a fixpoint of
/// `guess.Flow` over the static edges, which grow as guesses appear.
fn guessJumps(
    allocator: std.mem.Allocator,
    blocks: []const analysis.Block,
    plans: []Plan,
    summaries: []const guess.Summary,
) error{OutOfMemory}!void {
    var flow = try guess.Flow.init(allocator, summaries);
    defer flow.deinit();
    for (0..blocks.len) |index| {
        if (plans[index].reachable) try flow.enqueue(@intCast(index));
    }
    while (flow.next()) |index| {
        if (plans[index].term == .jump_dynamic) {
            const found = flow.guesses(index);
            const targets = found.slice();
            @memcpy(plans[index].guesses[0..targets.len], targets);
            plans[index].guess_count = @intCast(targets.len);
        }
        var successors = Successors.of(blocks, plans, index);
        while (successors.next()) |to| try flow.propagate(index, to);
    }
}

/// The entry depths of a block that its successor's carried depths `carry`
/// correspond to, when the block changes the stack height by `delta`.
fn shifted(carry: u32, delta: i32) u32 {
    if (delta >= 32 or delta <= -32) return 0;
    return if (delta >= 0) carry >> @intCast(delta) else carry << @intCast(-delta);
}

/// Extends `carry` backwards: an item a block leaves untouched in its slot
/// and a static successor reads is carried into the block as well, so a
/// value live around a loop stays in SSA through blocks that do not use it.
/// Only depths inside the block's own checked window qualify, so the load a
/// dynamic entry performs for them is always inside the stack.
fn passThrough(blocks: []const analysis.Block, plans: []Plan) void {
    var changed = true;
    while (changed) {
        changed = false;
        var index = blocks.len;
        while (index > 0) {
            index -= 1;
            const here = &plans[index];
            if (!here.reachable) continue;
            var wanted: u32 = 0;
            var successors = Successors.of(blocks, plans, index);
            while (successors.next()) |to| wanted |= shifted(plans[to].carry, here.delta);
            const grown = here.carry | (wanted & here.alive);
            if (grown == here.carry) continue;
            here.carry = grown;
            changed = true;
        }
    }
}

/// Marks the static edge `from -> to` taken at height change `delta`.
fn link(blocks: []const analysis.Block, plans: []Plan, from: usize, to: usize, delta: i32) void {
    const pred = blocks[from];
    const succ = blocks[to];
    plans[to].static_entry = true;
    const have = @as(i32, pred.min_stack) + delta;
    const room = @as(i32, pred.max_growth) - delta;
    if (have < succ.min_stack or room < succ.max_growth) plans[to].static_check = true;
}

/// The destination `analysis.zig` proved for the jump at `pc`: its abstract
/// stack follows constants across blocks, which the per-block walk does not.
fn resolvedOf(an: *const analysis.Analysis, pc: u16) ?Target {
    const value = an.resolvedTarget(pc) orelse return null;
    const index = an.destBlock(value) orelse return .invalid;
    return .{ .block = index };
}

/// Marks the blocks reachable from block 0 and sets `has_dynamic_jump` when
/// a reachable block jumps dynamically, which reaches every JUMPDEST block.
fn markReachable(
    allocator: std.mem.Allocator,
    blocks: []const analysis.Block,
    out: *Plans,
) error{ OutOfMemory, Layout }!void {
    const plans = out.items;
    if (blocks.len == 0) return;
    var work: std.ArrayList(u32) = .empty;
    defer work.deinit(allocator);
    plans[0].reachable = true;
    try work.append(allocator, 0);
    while (work.pop()) |index| {
        const block = blocks[index];
        switch (plans[index].term) {
            .jump, .jumpi => |target| switch (target) {
                .block => |to| try reach(allocator, plans, &work, to),
                .invalid => {},
            },
            .jump_dynamic, .jumpi_dynamic => if (!out.has_dynamic_jump) {
                out.has_dynamic_jump = true;
                for (blocks, 0..) |other, to| {
                    if (other.is_dest) try reach(allocator, plans, &work, @intCast(to));
                }
            },
            .none => {},
        }
        if (!block.falls_through or index + 1 == blocks.len) continue;
        if (blocks[index + 1].start_pc != block.end_pc) return error.Layout;
        try reach(allocator, plans, &work, index + 1);
    }
}

fn reach(allocator: std.mem.Allocator, plans: []Plan, work: *std.ArrayList(u32), to: u32) error{OutOfMemory}!void {
    if (plans[to].reachable) return;
    plans[to].reachable = true;
    try work.append(allocator, to);
}

pub const Options = struct {
    /// Entry items at this depth or deeper stay in memory.
    carry_depth: u8 = max_carry_depth,
    /// Give dynamic JUMPs guessed destinations (`guess.zig`).
    guess_jumps: bool = false,
};

/// Plans every block of `an`. `error.Layout` reports a fallthrough whose
/// successor is not the next block, which `analysis.analyze` never produces.
pub fn plan(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const analysis.KindTable,
    an: *const analysis.Analysis,
    options: Options,
) error{ OutOfMemory, Layout }!Plans {
    const blocks = an.blocks.items;
    const plans = try allocator.alloc(Plan, blocks.len);
    errdefer allocator.free(plans);
    @memset(plans, .{});
    var out = Plans{ .items = plans };
    var walk = Walk{ .allocator = allocator, .limit = @min(options.carry_depth, max_carry_depth) };
    defer walk.syms.deinit(allocator);
    defer walk.from.deinit(allocator);
    const summaries = try allocator.alloc(guess.Summary, blocks.len);
    defer allocator.free(summaries);
    const resolver = Resolver{ .code = code, .kinds = kinds, .an = an };

    for (blocks, 0..) |block, index| {
        walk.reset();
        var pc: u32 = block.start_pc;
        var term: Term = .none;
        var jump_origin: guess.Origin = .other;
        while (pc < block.end_pc) {
            const instr = Instr.decode(code, kinds, pc);
            pc = instr.next();
            if (instr.kind == .jump or instr.kind == .jumpi) {
                try walk.need(if (instr.kind == .jump) 1 else 2);
                const dest = walk.syms.items[walk.syms.items.len - 1];
                const target = targetOf(an, code, kinds, dest) orelse resolvedOf(an, instr.pc);
                jump_origin = if (instr.kind == .jump and target == null) walk.origin(0, resolver) else .other;
                term = if (instr.kind == .jump)
                    (if (target) |t| Term{ .jump = t } else .jump_dynamic)
                else
                    (if (target) |t| Term{ .jumpi = t } else .jumpi_dynamic);
            }
            try walk.step(instr);
        }
        plans[index].carry = walk.carry;
        plans[index].term = term;
        plans[index].delta = walk.delta();
        plans[index].alive = walk.alive();
        plans[index].dead = walk.dead;
        summaries[index] = walk.summary(resolver);
        summaries[index].jump = jump_origin;
    }

    try markReachable(allocator, blocks, &out);
    if (options.guess_jumps) try guessJumps(allocator, blocks, plans, summaries);
    for (0..blocks.len) |index| {
        if (!plans[index].reachable) continue;
        var successors = Successors.of(blocks, plans, index);
        while (successors.next()) |to| link(blocks, plans, index, to, plans[index].delta);
    }
    passThrough(blocks, plans);
    for (blocks, 0..) |block, index| {
        plans[index].dynamic_entry = plans[index].reachable and
            (index == 0 or (block.is_dest and out.has_dynamic_jump));
    }
    return out;
}

const testing = std.testing;

fn planOf(code: []const u8, an: *analysis.Analysis) !Plans {
    const kinds = analysis.kindTable(.{});
    try testing.expect(try analysis.analyze(testing.allocator, code, &kinds, an));
    return plan(testing.allocator, code, &kinds, an, .{ .guess_jumps = true });
}

test "a PUSH that only moves on the stack makes a static jump" {
    // PUSH1 7, PUSH1 1, SWAP1, JUMP, STOP, JUMPDEST, STOP
    const code = [_]u8{ 0x60, 0x07, 0x60, 0x01, 0x90, 0x56, 0x00, 0x5B, 0x00 };
    var an: analysis.Analysis = .{};
    defer an.deinit(testing.allocator);
    var plans = try planOf(&code, &an);
    defer plans.deinit(testing.allocator);
    try testing.expect(!plans.has_dynamic_jump);
    try testing.expectEqual(Term{ .jump = .{ .block = 1 } }, plans.items[0].term);
    try testing.expect(plans.items[1].static_entry);
    try testing.expect(!plans.items[1].dynamic_entry);
}

test "carry holds the entry items a block reads, not the ones a helper takes from memory" {
    // JUMPDEST, DUP2, ADD, PUSH1 0, JUMP: reads depth 1 (DUP2) and depth 0 (ADD).
    const code = [_]u8{ 0x5B, 0x81, 0x01, 0x60, 0x00, 0x56 };
    var an: analysis.Analysis = .{};
    defer an.deinit(testing.allocator);
    var plans = try planOf(&code, &an);
    defer plans.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0b11), plans.items[0].carry);
    try testing.expectEqual(@as(i32, 0), plans.items[0].delta);

    // JUMPDEST, KECCAK256, STOP: both operands stay in the in-memory stack.
    const hash = [_]u8{ 0x5B, 0x20, 0x00 };
    var an2: analysis.Analysis = .{};
    defer an2.deinit(testing.allocator);
    var plans2 = try planOf(&hash, &an2);
    defer plans2.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), plans2.items[0].carry);
}

test "a computed destination is dynamic and makes every JUMPDEST a dispatch target" {
    // PUSH1 3, PUSH1 3, ADD, JUMP, JUMPDEST, STOP
    const code = [_]u8{ 0x60, 0x03, 0x60, 0x03, 0x01, 0x56, 0x5B, 0x00 };
    var an: analysis.Analysis = .{};
    defer an.deinit(testing.allocator);
    var plans = try planOf(&code, &an);
    defer plans.deinit(testing.allocator);
    try testing.expect(plans.has_dynamic_jump);
    try testing.expectEqual(Term.jump_dynamic, plans.items[0].term);
    try testing.expect(plans.items[1].dynamic_entry);
}

test "a static predecessor that cannot prove the successor's bounds requests a check" {
    // PUSH1 4, JUMP, STOP, JUMPDEST, ADD, STOP: the target needs two items.
    const code = [_]u8{ 0x60, 0x04, 0x56, 0x00, 0x5B, 0x01, 0x00 };
    var an: analysis.Analysis = .{};
    defer an.deinit(testing.allocator);
    var plans = try planOf(&code, &an);
    defer plans.deinit(testing.allocator);
    try testing.expect(plans.items[1].static_check);
}

test "an item a block passes through untouched is carried when its successor reads it" {
    // PUSH1 1, PUSH1 2, PUSH1 8, JUMP, STOP, JUMPDEST(8), DUP2, POP, PUSH1 15, JUMP, STOP, JUMPDEST(15), ADD, STOP.
    // Block 1 reads depth 1 (DUP2) and leaves depth 0 alone; block 2 reads both.
    const code = [_]u8{
        0x60, 0x01, 0x60, 0x02, 0x60, 0x08, 0x56, 0x00, 0x5B, 0x81,
        0x50, 0x60, 0x0F, 0x56, 0x00, 0x5B, 0x01, 0x00,
    };
    var an: analysis.Analysis = .{};
    defer an.deinit(testing.allocator);
    var plans = try planOf(&code, &an);
    defer plans.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0b11), plans.items[2].carry);
    try testing.expectEqual(@as(u32, 0b11), plans.items[1].carry);
}

test "return addresses pushed by two callers become the guesses of the callee's return jump" {
    //  0: PUSH1 9, PUSH1 17, JUMP             caller 1: return to 9, call 17
    //  5: STOP (four bytes of dead code)
    //  9: JUMPDEST, PUSH1 15, PUSH1 17, JUMP  caller 2: return to 15, call 17
    // 15: JUMPDEST, STOP
    // 17: JUMPDEST, JUMP                      the callee returns to its entry top
    // Two destinations reach the JUMP at 18, so `analysis.zig` leaves it dynamic.
    const program = [_]u8{
        0x60, 0x09, 0x60, 0x11, 0x56, 0x00, 0x00, 0x00, 0x00, 0x5B,
        0x60, 0x0F, 0x60, 0x11, 0x56, 0x5B, 0x00, 0x5B, 0x56,
    };
    var an: analysis.Analysis = .{};
    defer an.deinit(testing.allocator);
    var plans = try planOf(&program, &an);
    defer plans.deinit(testing.allocator);
    const callee = an.destBlock(17).?;
    try testing.expectEqual(Term.jump_dynamic, plans.items[callee].term);
    try testing.expectEqual(@as(usize, 2), plans.items[callee].guessed().len);
    for (plans.items[callee].guessed()) |to| try testing.expect(plans.items[to].static_entry);
}
