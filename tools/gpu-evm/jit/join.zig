//! Joins the machines of the predecessors at the start of a block, and checks afterwards that the
//! predecessors that came later agree with what was assumed.
const std = @import("std");
const flow = @import("flow.zig");
const ir = @import("ir.zig");
const fold = @import("fold.zig");
const memory = @import("memory.zig");
const machine = @import("machine.zig");
const program = @import("program.zig");
const ranges = @import("range.zig");
const Builder = @import("build.zig").Builder;

const Id = ir.Id;
const no = ir.no;
const Place = program.Place;
const Region = program.Region;
const Range = ranges.Range;
const State = machine.State;

/// Assumptions about the entry of a block that turned out to be wrong.
pub const Plan = struct {
    /// Parts that change, with the interval they need.
    params: std.AutoHashMapUnmanaged(Place, Range) = .empty,
    /// Bytes that some predecessor only has in lane memory.
    dropped: std.ArrayList(Region) = .empty,
    /// Bytes that some later predecessor stored.
    extra: std.ArrayList(Region) = .empty,
    /// Lane memory is in use.
    real: bool = false,
    /// Nothing is known about memory.
    wild: bool = false,
};

/// A way into a block. `facts` hold on this way; `state.facts` hold on all ways out of `from`.
const In = struct { from: u32, state: *State, facts: *std.ArrayList(ir.Fact) };

const Join = struct {
    self: *Builder,
    b: u32,
    ins: std.ArrayList(In) = .empty,
    /// Some predecessors have not been visited.
    open: bool = false,
    /// All of those lie inside the loop that this block heads.
    natural: bool = true,

    fn collect(j: *Join) !void {
        const self = j.self;
        const preds = self.order.preds[j.b];
        for (preds, 0..) |p, i| {
            if (std.mem.indexOfScalar(u32, preds[0..i], p) != null) continue;
            if (p == self.order.root) {
                try j.ins.append(self.v.arena, .{ .from = p, .state = &self.start, .facts = &self.start.facts });
            } else if (self.position[p] >= self.position[j.b]) {
                j.open = true;
                if (!self.order.dominates(j.b, p)) j.natural = false;
            } else if (self.blocks[p].way(j.b)) |facts| {
                try j.ins.append(self.v.arena, .{ .from = p, .state = &self.blocks[p].out, .facts = facts });
            }
        }
    }

    /// A node that exists on every path to the block.
    fn visible(j: *const Join, id: Id) bool {
        const n = j.self.v.node(id);
        return n.tag == .constant or j.self.order.dominates(n.block, j.b);
    }

    fn merge(j: *Join, place: Place) !Id {
        const self = j.self;
        const block = &self.blocks[j.b];
        var first: Id = no;
        var same = j.ins.items.len > 0;
        var start: ?Range = null;
        for (j.ins.items) |in| {
            const id = (try incoming(self, in, place)).?;
            const r = self.v.range(id);
            start = if (start) |old| old.join(r) else r;
            if (first == no) first = id;
            if (id != first) same = false;
        }
        self.focus(j.b, &block.out.facts);
        const sticky = self.plans[j.b].params.get(place);
        if (same and sticky == null and j.visible(first)) return first;
        const begin = start orelse Range{};
        const range = if (sticky) |s| begin.join(s) else begin;
        const imm: u32 = @intCast(block.params.items.len);
        const id = try self.v.append(.{ .tag = .param, .block = j.b, .imm = imm, .range = range }, &.{});
        try block.params.append(self.v.arena, .{ .id = id, .place = place, .start = begin });
        return id;
    }

    fn enterMemory(j: *Join) !void {
        const self = j.self;
        const s = &self.blocks[j.b].out;
        const plan = &self.plans[j.b];
        s.real = plan.real or plan.wild or j.ins.items.len == 0;
        for (j.ins.items) |in| s.real = s.real or in.state.real;
        s.words = try j.merge(.words);
        if (plan.wild or j.ins.items.len == 0) return;
        for (try j.regions()) |region| {
            if (contains(plan.dropped.items, region)) continue;
            const place: Place = .{ .bytes = region };
            var dirty = j.open;
            const known = for (j.ins.items) |in| {
                if (try incoming(self, in, place) == null) break false;
                if (stale(in.state, region)) dirty = true;
            } else true;
            if (!known) continue;
            const value = try j.merge(place);
            const piece: machine.Piece = .{ .at = region.at, .len = region.len, .value = value, .dirty = dirty };
            try s.pieces.append(self.v.arena, piece);
        }
    }

    /// Disjoint regions that cover the pieces of all predecessors, in order.
    fn regions(j: *Join) ![]Region {
        const arena = j.self.v.arena;
        var all: std.ArrayList(Region) = .empty;
        for (j.ins.items) |in| for (in.state.pieces.items) |piece| {
            const region: Region = .{ .at = piece.at, .len = piece.len };
            if (!contains(all.items, region)) try all.append(arena, region);
        };
        for (j.self.plans[j.b].extra.items) |region| {
            if (!contains(all.items, region)) try all.append(arena, region);
        }
        std.mem.sort(Region, all.items, {}, before);
        var out: std.ArrayList(Region) = .empty;
        var i: usize = 0;
        while (i < all.items.len) {
            const first = all.items[i];
            var end = first.at + first.len;
            var count: usize = 1;
            while (i + count < all.items.len and all.items[i + count].at < end) : (count += 1) {
                end = @max(end, all.items[i + count].at + all.items[i + count].len);
            }
            i += count;
            var at = first.at;
            while (at < end) : (at += 32) try out.append(arena, .{ .at = at, .len = @min(end - at, 32) });
        }
        return out.items;
    }

    /// Intervals that hold on every way into the block.
    fn enterFacts(j: *Join) !void {
        const self = j.self;
        const s = &self.blocks[j.b].out;
        const ins = j.ins.items;
        s.writable = ins.len > 0 and (!j.open or j.natural);
        for (ins) |in| s.writable = s.writable and in.state.writable;
        if (ins.len == 0 or (j.open and !j.natural)) return;
        for (ins[0].facts.items) |fact| {
            if (!j.visible(fact.id)) continue;
            var range: ?Range = null;
            for (ins) |in| {
                self.v.facts = in.facts;
                const r = self.v.range(fact.id);
                range = if (range) |old| old.join(r) else r;
            }
            self.v.facts = &s.facts;
            try self.v.learn(fact.id, range.?);
        }
        const keep = !j.open or !j.changes();
        for (ins[0].state.slots.items) |slot| {
            if (!j.visible(slot.key) or !j.visible(slot.index)) continue;
            var value = slot.value;
            const shared = for (ins[1..]) |in| {
                const other = for (in.state.slots.items) |other| {
                    if (other.key == slot.key and other.index == slot.index) break other;
                } else break false;
                if (other.value != value) value = no;
            } else true;
            if (!shared) continue;
            if (value != no and (!keep or !j.visible(value))) value = no;
            try s.slots.append(self.v.arena, .{ .key = slot.key, .index = slot.index, .value = value });
        }
    }

    /// True when the loop of this block writes storage.
    fn changes(j: *const Join) bool {
        for (j.self.stores, 0..) |store, i| {
            if (store and j.self.order.inside(j.b, @intCast(i))) return true;
        }
        return false;
    }
};

fn before(_: void, a: Region, b: Region) bool {
    return a.at < b.at or (a.at == b.at and a.len < b.len);
}

fn contains(list: []const Region, region: Region) bool {
    for (list) |r| if (r.at == region.at and r.len == region.len) return true;
    return false;
}

/// True when lane memory may differ from the bytes of the region.
fn stale(s: *const State, region: Region) bool {
    for (s.pieces.items) |piece| {
        const apart = piece.end() <= region.at or piece.at >= region.at + region.len;
        if (!apart and (piece.dirty or !s.real)) return true;
    }
    return false;
}

/// The value of a part of the machine at the end of a predecessor, null when it is unknown bytes.
/// Afterwards the value table answers with the facts of this way.
fn incoming(self: *Builder, in: In, place: Place) !?Id {
    // New nodes are visible on all ways out of the block, so they must not rely on the facts of one.
    self.focus(in.from, &in.state.facts);
    defer self.v.facts = in.facts;
    const id = switch (place) {
        .stack => |i| in.state.stack.items[i],
        .words => in.state.words,
        .bytes => |r| try memory.peek(&self.v, in.state, r.at, r.len) orelse return null,
    };
    self.v.facts = in.facts;
    // A value with one possibility on this way is a constant.
    return if (self.v.constant(id)) |value| try self.v.int(value) else id;
}

/// Sets up the machine at the start of a block. False when the block cannot be reached.
pub fn enter(self: *Builder, b: u32) !bool {
    var j: Join = .{ .self = self, .b = b };
    try j.collect();
    if (j.ins.items.len == 0 and (!j.open or j.natural)) return false;
    const block = &self.blocks[b];
    const s = &block.out;
    for (self.graph.blocks[b].entry, 0..) |slot, i| {
        const id = if (slot.kind == .constant)
            try self.v.int(slot.value)
        else
            try j.merge(.{ .stack = @intCast(i) });
        try s.stack.append(self.v.arena, id);
    }
    try j.enterMemory();
    try j.enterFacts();
    block.entry = try s.clone(self.v.arena);
    return true;
}

/// Compares the assumptions at the entry of a block with the predecessors that were visited later.
pub fn verify(self: *Builder, b: u32) !bool {
    var good = true;
    const preds = self.order.preds[b];
    for (preds, 0..) |p, i| {
        if (p == self.order.root or self.position[p] < self.position[b]) continue;
        if (std.mem.indexOfScalar(u32, preds[0..i], p) != null) continue;
        const facts = self.blocks[p].way(b) orelse continue;
        const in: In = .{ .from = p, .state = &self.blocks[p].out, .facts = facts };
        if (!try agrees(self, b, in)) good = false;
    }
    if (!good and self.passes >= patience) {
        self.plans[b].wild = true;
        self.plans[b].real = true;
    }
    return good;
}

/// Passes until nothing is assumed about memory any more.
const patience = 12;

fn agrees(self: *Builder, b: u32, in: In) !bool {
    const plan = &self.plans[b];
    const entry = &self.blocks[b].entry;
    var good = true;
    for (entry.stack.items, 0..) |have, i| {
        if (self.graph.blocks[b].entry[i].kind == .constant) continue;
        if (!try check(self, b, in, .{ .stack = @intCast(i) }, have)) good = false;
    }
    if (!try check(self, b, in, .words, entry.words)) good = false;
    if (in.state.real and !entry.real) {
        plan.real = true;
        good = false;
    }
    for (entry.pieces.items) |piece| {
        const region: Region = .{ .at = piece.at, .len = piece.len };
        if (!try check(self, b, in, .{ .bytes = region }, piece.value)) good = false;
    }
    if (entry.real) return good;
    // Bytes without a piece are taken as zero.
    for (in.state.pieces.items) |piece| {
        if (memory.covered(entry, piece.at, piece.len)) continue;
        try plan.extra.append(self.lasting, .{ .at = piece.at, .len = piece.len });
        good = false;
    }
    return good;
}

fn check(self: *Builder, b: u32, in: In, place: Place, have: Id) !bool {
    const plan = &self.plans[b];
    const id = try incoming(self, in, place) orelse {
        try plan.dropped.append(self.lasting, place.bytes);
        return false;
    };
    if (id == have) return true;
    const r = self.v.range(id);
    const node = self.v.node(have);
    const old = node.range;
    if (node.tag == .param and node.block == b) {
        if (old.min <= r.min and r.max <= old.max) return true;
        const start = self.blocks[b].params.items[node.imm].start;
        if (climbs(self, id, have)) |step| {
            // Every round of a loop costs gas, so there are fewer than 2^31 rounds. The climb starts
            // again wherever another way back sets the parameter.
            const base = try resets(self, b, place, have, start);
            const high = base.max +| (step << 31);
            if (high < ranges.max256) {
                if (high <= old.max and old.min <= base.min) return true;
                const need = old.join(.{ .min = base.min, .max = high });
                const fixed = base.min == start.min and base.max == start.max;
                try plan.params.put(self.lasting, place, if (fixed) need else widen(self, need));
                return false;
            }
        }
    }
    try plan.params.put(self.lasting, place, widen(self, old.join(r)));
    return false;
}

/// The values that a loop parameter climbs from: `start`, and what the ways back give it that do not
/// climb themselves.
fn resets(self: *Builder, b: u32, place: Place, param: Id, start: Range) !Range {
    var base = start;
    for (self.order.preds[b]) |p| {
        if (p == self.order.root or self.position[p] < self.position[b]) continue;
        const facts = self.blocks[p].way(b) orelse continue;
        const in: In = .{ .from = p, .state = &self.blocks[p].out, .facts = facts };
        // Bytes that are unknown on this way are dropped when it is checked.
        const id = try incoming(self, in, place) orelse continue;
        if (id == param or climbs(self, id, param) != null) continue;
        base = base.join(self.v.range(id));
    }
    return base;
}

/// The small amount that a loop adds to its parameter, or null.
fn climbs(self: *Builder, id: Id, param: Id) ?u256 {
    const sum = fold.split(&self.v, id);
    return if (sum.base == param and sum.offset <= 1 << 20) sum.offset else null;
}

/// A slightly larger interval from a short list, so that repeated passes come to an end.
fn widen(self: *const Builder, r: Range) Range {
    if (self.passes >= patience) return .{};
    const max = for ([_]u16{ 1, 8, 32, 64, 128, 160 }) |n| {
        if (r.max <= ranges.mask(n)) break ranges.mask(n);
    } else ranges.max256;
    const min: u256 = if (r.min >= 0x80) 0x80 else if (r.min >= 1) 1 else 0;
    return .{ .min = min, .max = max };
}

/// Records what happens on every way into a block: stores of bytes that the block does not track, and
/// the sources of its parameters.
pub fn ways(self: *Builder, b: u32) !void {
    if (self.graph.blocks[b].resumed) return;
    const block = &self.blocks[b];
    const preds = self.order.preds[b];
    for (preds, 0..) |p, i| {
        if (std.mem.indexOfScalar(u32, preds[0..i], p) != null) continue;
        const root = p == self.order.root;
        const facts = if (root) &self.start.facts else self.blocks[p].way(b) orelse continue;
        const in: In = .{ .from = p, .state = if (root) &self.start else &self.blocks[p].out, .facts = facts };
        var way: program.Way = .{ .from = p };
        way.args = try self.v.arena.alloc(Id, block.params.items.len);
        for (block.params.items, way.args) |param, *arg| arg.* = (try incoming(self, in, param.place)).?;
        try stores(self, in, &block.entry, &way);
        try block.ways.append(self.v.arena, way);
    }
}

fn stores(self: *Builder, in: In, entry: *const State, way: *program.Way) !void {
    if (!entry.real) return;
    var copy = try in.state.clone(self.v.arena);
    self.focus(in.from, &copy.facts);
    self.v.effects = &way.effects;
    var m: machine.Machine = .{ .v = &self.v, .s = &copy };
    try memory.open(&m);
    for (0..copy.pieces.items.len) |i| {
        const piece = copy.pieces.items[i];
        if (!piece.dirty or memory.covered(entry, piece.at, piece.len)) continue;
        try memory.flush(&m, piece.at, piece.end());
    }
}

/// The graph without the ways that turned out to be impossible, or null when there are none.
pub fn prune(self: *Builder) !?flow.Graph {
    var changed = false;
    const out = try self.lasting.dupe(flow.Block, self.graph.blocks);
    for (out, self.blocks) |*new, block| {
        if (!block.reached) {
            changed = true;
            new.exit = .{ .leave = .unsupported };
            continue;
        }
        const old = new.exit;
        switch (block.exit) {
            .goto => |edge| if (old != .goto) {
                changed = true;
                new.exit = .{ .goto = switch (edge) {
                    .block => |id| .{ .block = id },
                    .bad => .bad,
                    .cold => .cold,
                } };
            },
            .branch, .table, .call => {},
            .end => if (old != .leave) {
                changed = true;
                new.exit = .{ .leave = .unsupported };
            },
        }
    }
    if (!changed) return null;
    return .{ .blocks = try flow.compact(self.lasting, out), .cut = self.graph.cut };
}
