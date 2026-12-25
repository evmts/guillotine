//! Dominators, loops and the lexical placement of blocks in structured code.
//!
//! Metal has no goto. A block with one predecessor is written inside the branch of that
//! predecessor. Every other block becomes `if (pc == block) { .. }` at the end of its immediate
//! dominator, in reverse postorder, so diverged lanes meet again as early as possible. A block
//! that heads a loop is wrapped in `for (;;) { .. if (pc != block) break; }`, and blocks outside
//! of the loop follow the loop. Jumps into the middle of a cycle are handled by a loop around the
//! whole list of blocks at that level.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const none: u32 = 0xffff_ffff;

/// A block that is entered through a comparison with `pc`.
pub const Merge = struct {
    node: u32,
    /// False when no other block can be pending here, so the comparison is not needed.
    guarded: bool = true,
};

pub const Place = struct {
    /// Lexical parent; the root for blocks at the top level.
    parent: u32 = none,
    /// Placed behind the loop of the parent instead of inside its body.
    after: bool = false,
    /// Written inside the branch of its only predecessor.
    nested: bool = false,
    /// Heads a natural loop.
    loop: bool = false,
    /// The loop has an exit through `pc`.
    leaves: bool = false,
    /// Entered by a jump that goes backwards in the emitted order. Such a block bounds the steps.
    back: bool = false,
    /// Control may leave through the end of the code of this block and all that is placed in it.
    falls: bool = false,
    merges: []Merge = &.{},
    behind: []Merge = &.{},
    /// The list has jumps backwards and is wrapped in a loop.
    spin_merges: bool = false,
    spin_behind: bool = false,
};

pub const Order = struct {
    root: u32,
    /// Nodes in reverse postorder, the root first.
    rpo: []u32,
    rank: []u32,
    idom: []u32,
    /// Innermost loop header of every node, none outside of loops.
    loop: []u32,
    /// Enclosing loop of the loop with this header.
    outer: []u32,
    place: []Place,
    /// Interval numbering of the dominator tree and of the lexical scopes.
    dom: []Span,
    scope: []Span,
    preds: []const []const u32,

    /// True when every path to `b` passes through `a`.
    pub fn dominates(self: *const Order, a: u32, b: u32) bool {
        return self.dom[a].holds(self.dom[b]);
    }

    /// True when a declaration in block `a` is visible in block `b`.
    pub fn sees(self: *const Order, a: u32, b: u32) bool {
        return self.scope[a].holds(self.scope[b]);
    }

    /// True when `node` belongs to the loop with this header.
    pub fn inside(self: *const Order, header: u32, node: u32) bool {
        var at = self.loop[node];
        while (at != none) : (at = self.outer[at]) if (at == header) return true;
        return false;
    }
};

pub const Span = struct {
    first: u32 = 0,
    last: u32 = 0,

    fn holds(self: Span, other: Span) bool {
        return self.first <= other.first and other.last <= self.last;
    }
};

/// Analyses a graph. `succs[n]` lists the successors of node n, repeated for parallel edges.
/// All nodes must be reachable from the root. Results live in `arena`.
pub fn analyze(arena: Allocator, succs: []const []const u32, root: u32) !Order {
    var work: Work = .{ .arena = arena, .succs = succs, .root = root, .order = undefined };
    try work.sort();
    try work.predecessors();
    try work.dominators();
    work.order.dom = try work.number(work.order.idom);
    try work.loops();
    try work.placement();
    try work.scopes();
    var seen: std.DynamicBitSetUnmanaged = try .initEmpty(arena, succs.len);
    try work.guards(root, &seen);
    return work.order;
}

const Work = struct {
    arena: Allocator,
    succs: []const []const u32,
    root: u32,
    order: Order,

    fn fill(self: *Work, value: u32) ![]u32 {
        const out = try self.arena.alloc(u32, self.succs.len);
        @memset(out, value);
        return out;
    }

    fn sort(self: *Work) !void {
        const n = self.succs.len;
        const post = try self.arena.alloc(u32, n);
        const rank = try self.fill(none);
        const at = try self.fill(0);
        var stack: std.ArrayList(u32) = .empty;
        try stack.append(self.arena, self.root);
        rank[self.root] = 0;
        var done: usize = 0;
        while (stack.items.len > 0) {
            const node = stack.items[stack.items.len - 1];
            if (at[node] == self.succs[node].len) {
                stack.items.len -= 1;
                done += 1;
                post[n - done] = node;
                continue;
            }
            const next = self.succs[node][at[node]];
            at[node] += 1;
            if (rank[next] != none) continue;
            rank[next] = 0;
            try stack.append(self.arena, next);
        }
        if (done != n) return error.UnreachableBlock;
        for (post, 0..) |node, i| rank[node] = @intCast(i);
        self.order.rpo = post;
        self.order.rank = rank;
        self.order.root = self.root;
    }

    fn predecessors(self: *Work) !void {
        const n = self.succs.len;
        const count = try self.fill(0);
        for (self.succs) |list| for (list) |to| {
            count[to] += 1;
        };
        const lists = try self.arena.alloc([]u32, n);
        for (lists, count) |*list, c| list.* = try self.arena.alloc(u32, c);
        @memset(count, 0);
        for (self.order.rpo) |from| for (self.succs[from]) |to| {
            lists[to][count[to]] = from;
            count[to] += 1;
        };
        const preds = try self.arena.alloc([]const u32, n);
        for (preds, lists) |*out, list| out.* = list;
        self.order.preds = preds;
    }

    /// Cooper, Harvey and Kennedy: a simple, fast dominance algorithm.
    fn dominators(self: *Work) !void {
        const idom = try self.fill(none);
        self.order.idom = idom;
        idom[self.root] = self.root;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.order.rpo[1..]) |node| {
                var best = none;
                for (self.order.preds[node]) |pred| {
                    if (idom[pred] == none) continue;
                    best = if (best == none) pred else self.common(pred, best);
                }
                if (idom[node] == best) continue;
                idom[node] = best;
                changed = true;
            }
        }
    }

    fn common(self: *const Work, a0: u32, b0: u32) u32 {
        const rank = self.order.rank;
        var a = a0;
        var b = b0;
        while (a != b) {
            while (rank[a] > rank[b]) a = self.order.idom[a];
            while (rank[b] > rank[a]) b = self.order.idom[b];
        }
        return a;
    }

    /// Interval numbers of a tree in which every parent comes before its children in `rpo`.
    fn number(self: *Work, parent: []const u32) ![]Span {
        const rpo = self.order.rpo;
        const size = try self.fill(1);
        var i = rpo.len;
        while (i > 1) {
            i -= 1;
            size[parent[rpo[i]]] += size[rpo[i]];
        }
        const span = try self.arena.alloc(Span, self.succs.len);
        const next = try self.fill(0);
        span[self.root] = .{ .first = 0, .last = @intCast(rpo.len - 1) };
        next[self.root] = 1;
        for (rpo[1..]) |node| {
            const up = parent[node];
            const first = next[up];
            next[up] += size[node];
            next[node] = first + 1;
            span[node] = .{ .first = first, .last = first + size[node] - 1 };
        }
        return span;
    }

    /// Natural loops, inner loops first.
    fn loops(self: *Work) !void {
        const order = &self.order;
        order.loop = try self.fill(none);
        order.outer = try self.fill(none);
        var list: std.ArrayList(u32) = .empty;
        var i = order.rpo.len;
        while (i > 0) {
            i -= 1;
            const header = order.rpo[i];
            list.clearRetainingCapacity();
            for (order.preds[header]) |pred| {
                if (order.dominates(header, pred)) try list.append(self.arena, pred);
            }
            if (list.items.len == 0) continue;
            while (list.pop()) |found| try self.absorb(header, found, &list);
            order.loop[header] = header;
        }
    }

    /// Adds `found`, or the outermost loop around it, to the loop of `header`.
    fn absorb(self: *Work, header: u32, found: u32, list: *std.ArrayList(u32)) !void {
        const order = &self.order;
        var node = found;
        if (node == header) return;
        if (order.loop[node] != none) {
            node = order.loop[node];
            while (order.outer[node] != none and order.outer[node] != header) node = order.outer[node];
            if (node == header or order.outer[node] == header) return;
            order.outer[node] = header;
        } else {
            order.loop[node] = header;
        }
        for (order.preds[node]) |pred| {
            if (order.dominates(header, pred)) try list.append(self.arena, pred);
        }
    }

    fn placement(self: *Work) !void {
        const order = &self.order;
        const n = self.succs.len;
        order.place = try self.arena.alloc(Place, n);
        @memset(order.place, .{});
        const inner = try self.arena.alloc(std.ArrayList(Merge), n);
        const behind = try self.arena.alloc(std.ArrayList(Merge), n);
        @memset(inner, .empty);
        @memset(behind, .empty);
        for (order.rpo[1..]) |node| {
            const place = &order.place[node];
            place.loop = order.loop[node] == node;
            place.parent = order.idom[node];
            var loop = order.loop[place.parent];
            while (loop != none and !order.inside(loop, node)) : (loop = order.outer[loop]) {
                place.parent = loop;
                place.after = true;
            }
            const preds = order.preds[node];
            const only = self.succs[self.root].len == 1;
            place.nested = preds.len == 1 and !place.after and (preds[0] != self.root or only);
            if (!place.nested) {
                const list = if (place.after) &behind[place.parent] else &inner[place.parent];
                try list.append(self.arena, .{ .node = node });
            }
        }
        for (order.place, inner, behind) |*place, a, b| {
            place.merges = a.items;
            place.behind = b.items;
        }
        for (order.rpo) |from| for (self.succs[from]) |to| {
            if (order.rank[from] < order.rank[to]) continue;
            const place = &order.place[to];
            place.back = true;
            if (order.dominates(to, from)) continue;
            const parent = &order.place[place.parent];
            if (place.after) parent.spin_behind = true else parent.spin_merges = true;
        };
    }

    fn scopes(self: *Work) !void {
        const order = &self.order;
        const up = try self.fill(none);
        for (order.rpo[1..]) |node| {
            const place = order.place[node];
            up[node] = if (place.after) up[place.parent] else place.parent;
        }
        order.scope = try self.number(up);
    }

    /// Finds the comparisons that are needed. Adds to `pending` the targets that are still open behind
    /// the code of `node`.
    fn guards(self: *Work, node: u32, pending: *std.DynamicBitSetUnmanaged) error{OutOfMemory}!void {
        const place = &self.order.place[node];
        var out: std.DynamicBitSetUnmanaged = try .initEmpty(self.arena, self.succs.len);
        for (self.succs[node]) |to| {
            const child = self.order.place[to];
            if (child.nested and child.parent == node) {
                try self.guards(to, &out);
            } else {
                out.set(to);
            }
        }
        try self.chain(place.merges, place.spin_merges, &out);
        if (place.loop) {
            out.unset(node);
            place.leaves = out.count() > 0;
        }
        try self.chain(place.behind, place.spin_behind, &out);
        place.falls = out.count() > 0;
        pending.setUnion(out);
    }

    fn chain(self: *Work, list: []Merge, spin: bool, out: *std.DynamicBitSetUnmanaged) !void {
        for (list) |*merge| {
            merge.guarded = spin or !(out.count() == 1 and out.isSet(merge.node));
            if (!spin) out.unset(merge.node);
            try self.guards(merge.node, out);
        }
        if (spin) for (list) |merge| out.unset(merge.node);
    }
};

const testing = std.testing;

/// Runs the structured form of a graph the way the emitted code does and checks every step
/// against the graph.
const Walker = struct {
    order: *const Order,
    succs: []const []const u32,
    random: std.Random,
    pc: u32 = none,
    steps: u32 = 0,
    expected: u32,

    const Error = error{ TestUnexpectedResult, TestExpectedEqual, Done };

    fn run(self: *Walker, node: u32) Error!void {
        const place = self.order.place[node];
        while (true) {
            try self.body(node);
            try self.chain(place.merges, place.spin_merges);
            if (!place.loop) break;
            if (!place.leaves) try testing.expectEqual(node, self.pc);
            if (self.pc != node) break;
        }
        try self.chain(place.behind, place.spin_behind);
    }

    fn body(self: *Walker, node: u32) Error!void {
        try testing.expectEqual(self.expected, node);
        self.steps += 1;
        const succs = self.succs[node];
        if (succs.len == 0 or self.steps > 400) return error.Done;
        const to = succs[self.random.uintLessThan(usize, succs.len)];
        self.expected = to;
        const child = self.order.place[to];
        if (child.nested) {
            try testing.expectEqual(node, child.parent);
            return self.run(to);
        }
        self.pc = to;
    }

    fn chain(self: *Walker, list: []const Merge, spin: bool) Error!void {
        while (true) {
            for (list) |merge| {
                if (!merge.guarded) try testing.expectEqual(merge.node, self.pc);
                if (self.pc == merge.node) try self.run(merge.node);
            }
            if (!spin) return;
            for (list) |merge| {
                if (merge.node == self.pc) break;
            } else return;
        }
    }
};

fn walk(arena: Allocator, succs: []const []const u32, random: std.Random) !void {
    const order = try analyze(arena, succs, 0);
    for (0..40) |_| {
        var walker: Walker = .{ .order = &order, .succs = succs, .random = random, .expected = 0 };
        walker.run(0) catch |err| {
            if (err != error.Done) return err;
            continue;
        };
        return error.TestUnexpectedResult;
    }
}

test "a diamond needs no comparison and a loop leaves through its end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 0 -> 1; 1 -> 2 | 3; 2 -> 4; 3 -> 4
    const diamond = try analyze(arena, &.{ &.{1}, &.{ 2, 3 }, &.{4}, &.{4}, &.{} }, 0);
    try testing.expect(diamond.place[2].nested and diamond.place[3].nested);
    try testing.expectEqual(@as(usize, 1), diamond.place[1].merges.len);
    try testing.expect(!diamond.place[1].merges[0].guarded);
    try testing.expect(diamond.dominates(1, 4) and !diamond.dominates(2, 4));
    // 0 -> 1; 1 -> 2 | 3; 2 -> 1; 3 ends
    const loop = try analyze(arena, &.{ &.{1}, &.{ 2, 3 }, &.{1}, &.{} }, 0);
    try testing.expect(loop.place[1].loop and loop.place[1].leaves and loop.place[1].back);
    try testing.expect(loop.place[3].after and !loop.sees(1, 3) and loop.sees(1, 2));
    try testing.expectEqual(@as(u32, 1), loop.loop[2]);
    try testing.expectEqual(none, loop.loop[3]);
}

test "structured code visits the same blocks as the graph" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (0..3000) |seed| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const n = random.intRangeAtMost(u32, 2, 14);
        const lists = try arena.alloc(std.ArrayList(u32), n);
        @memset(lists, .empty);
        // A random spanning tree keeps every node reachable, then random edges are added.
        for (1..n) |i| try lists[random.uintLessThan(usize, i)].append(arena, @intCast(i));
        for (0..random.uintLessThan(usize, n + 4)) |_| {
            const to = random.intRangeLessThan(u32, 1, n);
            const from = random.uintLessThan(usize, n);
            const wild = random.uintLessThan(u8, 3) == 0;
            if (wild or to > from) try lists[from].append(arena, to);
        }
        const succs = try arena.alloc([]const u32, n);
        for (succs, lists) |*out, list| out.* = list.items;
        walk(arena, succs, random) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
    }
}
