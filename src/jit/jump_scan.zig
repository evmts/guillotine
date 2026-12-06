//! Per-site jump-target scan for code that returns from internal calls.
//!
//! Solidity calls an internal function with `PUSH ret; ...; PUSH fn; JUMP`
//! and returns with a `JUMP` whose operand is the pushed `ret`. One return
//! site therefore jumps to several places, and a scan that joins the abstract
//! stacks of all paths into a JUMPDEST loses the return address there.
//!
//! This scan explores `(pc, abstract stack)` states without joining them, and
//! keeps their number near the number of blocks by cutting the stack at every
//! call. At `PUSH fn; JUMP` with a return address on the stack, the items
//! above the topmost return address (the arguments) enter the callee as a
//! fresh stack over a cut, and the rest (the caller's frame, return address
//! on top) is filed as a frame of that cut. Callers that pass the same
//! arguments share one callee state, so a function body is explored once.
//! When the callee needs an item below its stack (its return address, at the
//! latest), the state resumes once per frame of the cut with that frame put
//! back underneath. A recursive call is a frame like any other.
//!
//! A jump site that pops one constant in every state is resolved; a site
//! that pops several is polymorphic, and its destinations form the set a
//! jump-table dispatch can land on. The scan gives up (returns `.unknown`)
//! on the first jump whose operand is not a pushed JUMPDEST pc (moved by
//! DUP, SWAP and POP, or ANDed with an all-ones mask), or when a budget runs
//! out; the caller then treats every JUMPDEST as a dynamic destination.
//!
//! Soundness. A state `(pc, items, cut)` stands for every concrete stack
//! whose top items match `items` (each the exact JUMPDEST pc of its
//! abstract value, a constant with sixteen low one bits for `mask`, or
//! anything for `unknown`) and whose remainder some frame of `cut` stands
//! for in the same way; under `no_cut` the remainder is arbitrary. The
//! entry state has no items and no cut. Every transfer keeps the relation: a
//! cut files exactly the items it removes, an instruction that reaches
//! below the items waits for every frame the cut has or later gets, and
//! forgetting items also forgets the cut. No state is dropped, so each
//! concrete execution follows explored states and every concrete jump
//! operand is among the recorded targets of its site.

const std = @import("std");
const analysis = @import("analysis.zig");
const template = @import("template.zig");
const invariant = @import("invariant.zig");

const Instr = analysis.Instr;

/// One bit per code byte.
pub const Bits = [(analysis.max_code_size + 7) / 8]u8;

pub fn isSet(bits: *const Bits, at: usize) bool {
    return (bits[at >> 3] & (@as(u8, 1) << @intCast(at & 7))) != 0;
}

pub fn set(bits: *Bits, at: usize) void {
    bits[at >> 3] |= @as(u8, 1) << @intCast(at & 7);
}

/// Stack items tracked per state.
const window = 64;
/// Items forgotten at the bottom when the window is full.
const forget = 16;
/// Not a pushed JUMPDEST pc. No pc reaches it: `max_code_size` is smaller.
const unknown: u16 = std.math.maxInt(u16);
/// A pushed constant whose low 16 bits are all ones: ANDed with a JUMPDEST
/// pc it yields that pc. Solidity masks internal function pointers this way.
/// As a jump operand it is as good as `unknown`.
const mask: u16 = unknown - 1;
/// Site marker in `Scanner.sites`: more than one destination.
const polymorphic: u16 = unknown;
/// Nothing is known below the items.
const no_cut: u32 = std.math.maxInt(u32);

comptime {
    if (analysis.max_code_size >= mask) @compileError("pc values collide with scan markers");
    if (forget == 0 or forget > window or window < 17) @compileError("the window must hold a SWAP16");
}

pub const Limits = struct {
    /// States, frames and waiting states recorded before giving up.
    max_states: u32 = 8192,
    /// Instructions walked before giving up.
    max_steps: u32 = 1 << 18,
};

pub const Outcome = enum {
    /// Every reachable jump has one destination.
    static,
    /// Every reachable jump has a known destination set; some have several.
    mixed,
    /// Gave up. The outputs hold partial results the caller must discard.
    unknown,
};

/// The destinations of every jump that has more than one.
pub const SiteSets = struct {
    /// Jump pc to its run of `targets`.
    runs: std.AutoHashMapUnmanaged(u16, Run) = .empty,
    /// JUMPDEST pcs, ascending within a run.
    targets: std.ArrayList(u16) = .empty,

    const Run = struct { start: u32, len: u32 };

    pub fn deinit(self: *SiteSets, allocator: std.mem.Allocator) void {
        self.runs.deinit(allocator);
        self.targets.deinit(allocator);
    }

    pub fn clear(self: *SiteSets) void {
        self.runs.clearRetainingCapacity();
        self.targets.clearRetainingCapacity();
    }

    /// Every destination of the polymorphic jump at `pc`; null for any other pc.
    pub fn of(self: *const SiteSets, pc: u16) ?[]const u16 {
        const span = self.runs.get(pc) orelse return null;
        invariant.assert(@as(usize, span.start) + span.len <= self.targets.items.len, "SiteSets of: span OOB");
        return self.targets.items[span.start..][0..span.len];
    }
};

pub const Out = struct {
    /// JUMPDEST pcs some reachable jump can reach.
    targets: *Bits,
    /// JUMPDEST pcs a polymorphic jump can reach.
    dynamic: *Bits,
    /// Jump pc to destination, for every jump with one destination.
    resolved: *std.AutoHashMapUnmanaged(u16, u16),
    /// Jump pc to destinations, for every jump with several.
    sets: *SiteSets,
};

/// A run of stack items, `vals[len - 1]` on top; slots from `len` up hold
/// `unknown`. As a state or a waiting state: the items above `below` at
/// `pc`. As a frame: the items a call left behind, filed under cut `owner`,
/// over `below`.
const Seg = extern struct {
    pc: u16 = 0,
    len: u16 = 0,
    below: u32 = no_cut,
    owner: u32 = no_cut,
    vals: [window]u16 = @splat(unknown),

    fn push(self: *Seg, val: u16) void {
        if (self.len == window) self.forgetBottom(forget);
        self.vals[self.len] = val;
        self.len += 1;
    }

    /// With no items left the result is `unknown`: callers reach here only
    /// under `no_cut`.
    fn pop(self: *Seg) u16 {
        if (self.len == 0) return unknown;
        self.len -= 1;
        const top = self.vals[self.len];
        self.vals[self.len] = unknown;
        return top;
    }

    /// The item `depth` items under the top (0 is the top).
    fn peek(self: *const Seg, depth: usize) u16 {
        return if (depth < self.len) self.vals[self.len - 1 - depth] else unknown;
    }

    /// SWAP with the item `depth` items under the top (at most 16). Under
    /// `no_cut` an untracked item is tracked as `unknown` first, so the top
    /// lands in a tracked slot.
    fn swap(self: *Seg, depth: usize) void {
        if (self.len == 0) return;
        if (depth >= self.len) self.growBottom(depth + 1 - self.len);
        std.mem.swap(u16, &self.vals[self.len - 1], &self.vals[self.len - 1 - depth]);
    }

    fn growBottom(self: *Seg, count: usize) void {
        invariant.assert(@as(usize, self.len) + count <= window, "jump_scan growBottom: exceeds window");
        std.mem.copyBackwards(u16, self.vals[count..][0..self.len], self.vals[0..self.len]);
        @memset(self.vals[0..count], unknown);
        self.len += @intCast(count);
    }

    /// Drops the `count` bottom items and, with them, all knowledge of what
    /// lies below.
    fn forgetBottom(self: *Seg, count: usize) void {
        invariant.assert(count <= self.len, "jump_scan forgetBottom: count exceeds len");
        const kept = self.len - count;
        std.mem.copyForwards(u16, self.vals[0..kept], self.vals[count..self.len]);
        @memset(self.vals[kept..self.len], unknown);
        self.len = @intCast(kept);
        self.below = no_cut;
    }

    /// Under `no_cut`, drops `unknown` items at the bottom, which say
    /// nothing: two states that differ only there are one state.
    fn trim(self: *Seg) void {
        if (self.below != no_cut) return;
        const first = std.mem.indexOfNone(u16, self.vals[0..self.len], &.{unknown}) orelse self.len;
        if (first > 0) self.forgetBottom(first);
    }

    /// Index of the topmost item that is a JUMPDEST pc.
    fn topDest(self: *const Seg) ?usize {
        var index: usize = self.len;
        while (index > 0) {
            index -= 1;
            if (self.vals[index] < mask) return index;
        }
        return null;
    }

    /// This waiting state with `frame` put back under its items. Items that
    /// do not fit the window are forgotten from the bottom.
    fn over(self: *const Seg, frame: *const Seg) Seg {
        const fits = @min(frame.len, window - self.len);
        var out = Seg{ .pc = self.pc, .len = @intCast(self.len + fits) };
        out.below = if (fits == frame.len) frame.below else no_cut;
        @memcpy(out.vals[0..fits], frame.vals[frame.len - fits .. frame.len]);
        @memcpy(out.vals[fits..][0..self.len], self.vals[0..self.len]);
        return out;
    }

    fn bytes(self: *const Seg) []const u8 {
        return std.mem.asBytes(self)[0 .. @offsetOf(Seg, "vals") + 2 * @as(usize, self.len)];
    }
};

comptime {
    if (@sizeOf(Seg) != 12 + 2 * window) @compileError("Seg must have no padding: it is hashed as bytes");
}

/// A set of segments. Each is stored once; the hash table holds indices.
const Pool = struct {
    items: std.ArrayList(Seg) = .empty,
    index: std.HashMapUnmanaged(u32, void, ByIndex, std.hash_map.default_max_load_percentage) = .empty,

    const ByIndex = struct {
        items: *const std.ArrayList(Seg),

        pub fn hash(self: ByIndex, at: u32) u64 {
            return std.hash.Wyhash.hash(0, self.items.items[at].bytes());
        }
        pub fn eql(_: ByIndex, a: u32, b: u32) bool {
            return a == b;
        }
    };

    const BySeg = struct {
        items: *const std.ArrayList(Seg),

        pub fn hash(_: BySeg, seg: *const Seg) u64 {
            return std.hash.Wyhash.hash(0, seg.bytes());
        }
        pub fn eql(self: BySeg, seg: *const Seg, at: u32) bool {
            return std.mem.eql(u8, seg.bytes(), self.items.items[at].bytes());
        }
    };

    fn deinit(self: *Pool, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
        self.index.deinit(allocator);
    }

    fn contains(self: *const Pool, seg: *const Seg) bool {
        return self.index.containsAdapted(seg, BySeg{ .items = &self.items });
    }

    /// Adds `seg` and returns its index, or null when the pool holds it.
    fn add(self: *Pool, allocator: std.mem.Allocator, seg: *const Seg) error{OutOfMemory}!?u32 {
        try self.items.ensureUnusedCapacity(allocator, 1);
        const by_seg = BySeg{ .items = &self.items };
        const slot = try self.index.getOrPutContextAdapted(allocator, seg, by_seg, ByIndex{ .items = &self.items });
        if (slot.found_existing) return null;
        slot.key_ptr.* = @intCast(self.items.items.len);
        self.items.appendAssumeCapacity(seg.*);
        return slot.key_ptr.*;
    }
};

/// One callee entry: the frames its callers left behind, and the states
/// that wait for a frame because they need an item below their own.
const Cut = struct {
    frames: std.ArrayList(u32) = .empty,
    waiting: std.ArrayList(u32) = .empty,
};

const Scanner = struct {
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const analysis.KindTable,
    valid: *const Bits,
    params: ?*const template.ParamMask,
    limits: Limits,
    out: Out,
    /// Every explored state, in discovery order. Those from `next` on are still to walk.
    states: Pool = .{},
    next: usize = 0,
    frames: Pool = .{},
    waits: Pool = .{},
    cuts: std.ArrayList(Cut) = .empty,
    /// `callee pc << 16 | argument count` to index into `cuts`.
    cut_ids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Jump pc to its one destination so far, or `polymorphic`.
    sites: std.AutoHashMapUnmanaged(u16, u16) = .empty,
    /// `jump pc << 16 | destination` for every polymorphic jump.
    edges: std.AutoHashMapUnmanaged(u32, void) = .empty,
    steps: u32 = 0,
    gave_up: bool = false,

    fn deinit(self: *Scanner) void {
        self.states.deinit(self.allocator);
        self.frames.deinit(self.allocator);
        self.waits.deinit(self.allocator);
        for (self.cuts.items) |*cut| {
            cut.frames.deinit(self.allocator);
            cut.waiting.deinit(self.allocator);
        }
        self.cuts.deinit(self.allocator);
        self.cut_ids.deinit(self.allocator);
        self.sites.deinit(self.allocator);
        self.edges.deinit(self.allocator);
    }

    /// Inserts `seg` into `pool` in a single hash lookup when state budget
    /// remains; only falls back to a containment check when full so duplicates
    /// never trigger `gave_up`.
    fn addToPool(self: *Scanner, pool: *Pool, seg: *const Seg) error{OutOfMemory}!?u32 {
        const used = self.states.items.items.len + self.frames.items.items.len + self.waits.items.items.len;
        if (used < self.limits.max_states) return pool.add(self.allocator, seg);
        if (!pool.contains(seg)) self.gave_up = true;
        return null;
    }

    /// Queues the state `from` at `pc` unless it was explored before.
    fn enqueue(self: *Scanner, from: *const Seg, pc: u16) error{OutOfMemory}!void {
        var state = from.*;
        state.pc = pc;
        state.trim();
        _ = try self.addToPool(&self.states, &state);
    }

    /// Records that the jump at `site` reaches the JUMPDEST at `target`.
    fn record(self: *Scanner, site: u16, target: u16) error{OutOfMemory}!void {
        set(self.out.targets, target);
        const slot = try self.sites.getOrPut(self.allocator, site);
        if (!slot.found_existing) {
            slot.value_ptr.* = target;
            return;
        }
        const first = slot.value_ptr.*;
        if (first == target) return;
        slot.value_ptr.* = polymorphic;
        if (first != polymorphic) {
            set(self.out.dynamic, first);
            try self.edges.put(self.allocator, @as(u32, site) << 16 | first, {});
        }
        set(self.out.dynamic, target);
        try self.edges.put(self.allocator, @as(u32, site) << 16 | target, {});
    }

    /// Writes the per-site results. Returns true when some jump is polymorphic.
    fn publish(self: *Scanner) error{OutOfMemory}!bool {
        var sites = self.sites.iterator();
        while (sites.next()) |site| {
            if (site.value_ptr.* == polymorphic) continue;
            try self.out.resolved.put(self.allocator, site.key_ptr.*, site.value_ptr.*);
        }
        // Sorted, the packed edges group by site with ascending destinations.
        const packed_edges = try self.allocator.alloc(u32, self.edges.count());
        defer self.allocator.free(packed_edges);
        var edges = self.edges.keyIterator();
        for (packed_edges) |*slot| slot.* = edges.next().?.*;
        std.mem.sort(u32, packed_edges, {}, std.sort.asc(u32));
        const sets = self.out.sets;
        try sets.targets.ensureTotalCapacity(self.allocator, packed_edges.len);
        var start: u32 = 0;
        for (packed_edges, 0..) |edge, index| {
            sets.targets.appendAssumeCapacity(@truncate(edge));
            const last = index + 1 == packed_edges.len or packed_edges[index + 1] >> 16 != edge >> 16;
            if (!last) continue;
            const span = SiteSets.Run{ .start = start, .len = @intCast(index + 1 - start) };
            try sets.runs.put(self.allocator, @intCast(edge >> 16), span);
            start = @intCast(index + 1);
        }
        return packed_edges.len > 0;
    }

    /// Stack items `instr` reads or moves.
    fn needs(instr: Instr) usize {
        if (instr.kind == .push or instr.kind == .jumpdest) return 0;
        if (instr.kind == .jump) return 1;
        if (instr.kind == .jumpi) return 2;
        if (instr.op >= 0x80 and instr.op <= 0x8F) return instr.op - 0x7F;
        if (instr.op >= 0x90 and instr.op <= 0x9F) return instr.op - 0x8E;
        return instr.shape().pops;
    }

    /// The abstract effect of every instruction except JUMP and JUMPI.
    fn step(self: *const Scanner, state: *Seg, instr: Instr) void {
        if (instr.kind == .push) {
            const is_param = if (self.params) |params| params.contains(instr.pc) else false;
            if (is_param) return state.push(unknown);
            const value = instr.immediate(self.code);
            if (value < self.code.len and isSet(self.valid, @intCast(value))) return state.push(@intCast(value));
            return state.push(if (value & 0xFFFF == 0xFFFF) mask else unknown);
        }
        if (instr.kind == .jumpdest) return;
        if (instr.op == 0x16) {
            const top = state.pop();
            const second = state.pop();
            return state.push(if (top == mask) second else if (second == mask) top else unknown);
        }
        if (instr.op >= 0x80 and instr.op <= 0x8F) return state.push(state.peek(instr.op - 0x80));
        if (instr.op >= 0x90 and instr.op <= 0x9F) return state.swap(instr.op - 0x8F);
        const shape = instr.shape();
        for (0..shape.pops) |_| _ = state.pop();
        for (0..shape.pushes) |_| state.push(unknown);
    }

    /// Parks `state`, which needs an item below its own at `pc`, and resumes
    /// it over every frame its cut has. `call` resumes it over later frames.
    fn wait(self: *Scanner, state: *const Seg, pc: u16) error{OutOfMemory}!void {
        var waiter = state.*;
        waiter.pc = pc;
        const at = (try self.addToPool(&self.waits, &waiter)) orelse return;
        try self.cuts.items[waiter.below].waiting.append(self.allocator, at);
        for (self.cuts.items[waiter.below].frames.items) |frame| {
            try self.enqueue(&waiter.over(&self.frames.items.items[frame]), pc);
        }
    }

    fn cutFor(self: *Scanner, callee: u16, arguments: usize) error{OutOfMemory}!u32 {
        const slot = try self.cut_ids.getOrPut(self.allocator, @as(u32, callee) << 16 | @as(u32, @intCast(arguments)));
        if (slot.found_existing) return slot.value_ptr.*;
        slot.value_ptr.* = @intCast(self.cuts.items.len);
        errdefer _ = self.cut_ids.remove(slot.key_ptr.*);
        try self.cuts.append(self.allocator, .{});
        return slot.value_ptr.*;
    }

    /// `PUSH callee; JUMP` with a JUMPDEST pc at `state.vals[ret]`: the items
    /// above it enter `callee` over a cut, and the rest becomes a frame of
    /// that cut, under every state that waits or will wait on it.
    fn call(self: *Scanner, state: *const Seg, callee: u16, ret: usize) error{OutOfMemory}!void {
        const arguments = state.len - 1 - ret;
        const cut = try self.cutFor(callee, arguments);
        var frame = Seg{ .len = @intCast(ret + 1), .below = state.below, .owner = cut };
        @memcpy(frame.vals[0 .. ret + 1], state.vals[0 .. ret + 1]);
        if (try self.addToPool(&self.frames, &frame)) |at| {
            try self.cuts.items[cut].frames.append(self.allocator, at);
            for (self.cuts.items[cut].waiting.items) |waiter| {
                const parked = &self.waits.items.items[waiter];
                try self.enqueue(&parked.over(&frame), parked.pc);
            }
        }
        var entry = Seg{ .len = @intCast(arguments), .below = cut };
        @memcpy(entry.vals[0..arguments], state.vals[ret + 1 .. state.len]);
        try self.enqueue(&entry, callee);
    }

    /// Explores from `start` to the next JUMPDEST or terminator. Returns
    /// false when a jump operand is unknown or the step budget ran out.
    fn walk(self: *Scanner, start: Seg) error{OutOfMemory}!bool {
        var state = start;
        var pc: usize = start.pc;
        var pushed = false;
        while (pc < self.code.len) {
            const instr = Instr.decode(self.code, self.kinds, @intCast(pc));
            if (instr.kind == .jumpdest and pc != start.pc) {
                try self.enqueue(&state, @intCast(pc));
                return true;
            }
            self.steps += 1;
            if (self.steps > self.limits.max_steps) return false;
            if (state.below != no_cut and needs(instr) > state.len) {
                try self.wait(&state, @intCast(pc));
                return true;
            }
            pc = instr.next();
            if (instr.kind != .jump and instr.kind != .jumpi) {
                self.step(&state, instr);
                pushed = instr.kind == .push;
                if (instr.kind.terminates()) return true;
                continue;
            }
            const target = state.pop();
            if (instr.kind == .jumpi) _ = state.pop();
            if (target >= mask) return false;
            try self.record(instr.pc, target);
            const ret = if (instr.kind == .jump and pushed) state.topDest() else null;
            if (ret) |index| try self.call(&state, target, index) else try self.enqueue(&state, target);
            if (instr.kind == .jump) return true;
            pushed = false;
        }
        return true;
    }

    fn run(self: *Scanner) error{OutOfMemory}!Outcome {
        try self.enqueue(&.{}, 0);
        while (self.next < self.states.items.items.len) : (self.next += 1) {
            if (self.gave_up or !try self.walk(self.states.items.items[self.next])) return .unknown;
        }
        if (self.gave_up) return .unknown;
        return if (try self.publish()) .mixed else .static;
    }
};

/// Scans `code` (at most `max_code_size` bytes) from pc 0. `valid` marks its
/// JUMPDESTs. A PUSH in `params` is a runtime value, never a destination.
pub fn scan(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const analysis.KindTable,
    valid: *const Bits,
    params: ?*const template.ParamMask,
    limits: Limits,
    out: Out,
) error{OutOfMemory}!Outcome {
    if (code.len == 0) return .static;
    var scanner = Scanner{
        .allocator = allocator,
        .code = code,
        .kinds = kinds,
        .valid = valid,
        .params = params,
        .limits = limits,
        .out = out,
    };
    defer scanner.deinit();
    return scanner.run();
}

const Fixture = struct {
    targets: Bits = @splat(0),
    dynamic: Bits = @splat(0),
    resolved: std.AutoHashMapUnmanaged(u16, u16) = .empty,
    sets: SiteSets = .{},

    fn deinit(self: *Fixture) void {
        self.resolved.deinit(std.testing.allocator);
        self.sets.deinit(std.testing.allocator);
    }

    fn run(self: *Fixture, code: []const u8, limits: Limits) error{OutOfMemory}!Outcome {
        self.sets.clear();
        const kinds = analysis.kindTable(.{});
        var valid: Bits = @splat(0);
        var pc: usize = 0;
        while (pc < code.len) : (pc += 1 + analysis.pushLen(code[pc])) {
            if (code[pc] == 0x5B) set(&valid, pc);
        }
        const out = Out{
            .targets = &self.targets,
            .dynamic = &self.dynamic,
            .resolved = &self.resolved,
            .sets = &self.sets,
        };
        return scan(std.testing.allocator, code, &kinds, &valid, null, limits, out);
    }
};

/// Two call sites of one internal function, a JUMPDEST nothing reaches, and
/// a static jump.
///   0: PUSH1 8  PUSH1 21 JUMP             call f, return to 8
///   5: JUMPDEST INVALID INVALID           dead
///   8: JUMPDEST PUSH1 15 PUSH1 21 JUMP    call f, return to 15
///  14: INVALID
///  15: JUMPDEST PUSH1 19 JUMP             static jump
///  19: JUMPDEST STOP
///  21: JUMPDEST JUMP                      f: return
const two_calls = [_]u8{
    0x60, 0x08, 0x60, 0x15, 0x56, // 0
    0x5B, 0xFE, 0xFE, // 5
    0x5B, 0x60, 0x0F, 0x60, 0x15, 0x56, // 8
    0xFE, // 14
    0x5B, 0x60, 0x13, 0x56, // 15
    0x5B, 0x00, // 19
    0x5B, 0x56, // 21
};

test "scan keeps static sites resolved beside a polymorphic return" {
    var fixture = Fixture{};
    defer fixture.deinit();
    try std.testing.expectEqual(Outcome.mixed, try fixture.run(&two_calls, .{}));
    try std.testing.expectEqual(@as(?u16, 21), fixture.resolved.get(4));
    try std.testing.expectEqual(@as(?u16, 21), fixture.resolved.get(13));
    try std.testing.expectEqual(@as(?u16, 19), fixture.resolved.get(18));
    try std.testing.expectEqual(@as(?u16, null), fixture.resolved.get(22));
    for ([_]u16{ 8, 15, 19, 21 }) |pc| try std.testing.expect(isSet(&fixture.targets, pc));
    try std.testing.expect(!isSet(&fixture.targets, 5));
    for ([_]u16{ 8, 15 }) |pc| try std.testing.expect(isSet(&fixture.dynamic, pc));
    for ([_]u16{ 5, 19, 21 }) |pc| try std.testing.expect(!isSet(&fixture.dynamic, pc));
    try std.testing.expectEqualSlices(u16, &.{ 8, 15 }, fixture.sets.of(22).?);
    try std.testing.expectEqual(@as(?[]const u16, null), fixture.sets.of(4));
    try std.testing.expectEqual(@as(usize, 1), fixture.sets.runs.count());
}

test "scan reports one call site as static" {
    // PUSH1 5 PUSH1 7 JUMP | 5: JUMPDEST STOP | 7: JUMPDEST JUMP
    const code = [_]u8{ 0x60, 0x05, 0x60, 0x07, 0x56, 0x5B, 0x00, 0x5B, 0x56 };
    var fixture = Fixture{};
    defer fixture.deinit();
    try std.testing.expectEqual(Outcome.static, try fixture.run(&code, .{}));
    try std.testing.expectEqual(@as(?u16, 5), fixture.resolved.get(8));
    try std.testing.expect(std.mem.allEqual(u8, &fixture.dynamic, 0));
}

test "scan gives up on computed, non-JUMPDEST and out-of-budget destinations" {
    var fixture = Fixture{};
    defer fixture.deinit();
    // PUSH0 CALLDATALOAD JUMP JUMPDEST STOP
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&.{ 0x5F, 0x35, 0x56, 0x5B, 0x00 }, .{}));
    // PUSH1 3 PUSH1 1 ADD JUMP JUMPDEST: a sum of constants is not tracked.
    const sum = [_]u8{ 0x60, 0x03, 0x60, 0x01, 0x01, 0x56, 0x5B };
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&sum, .{}));
    // PUSH1 1 JUMP: pc 1 is PUSH data.
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&.{ 0x60, 0x01, 0x56 }, .{}));
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&two_calls, .{ .max_states = 3 }));
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&two_calls, .{ .max_steps = 5 }));
    // Seven states, two frames and one waiting state; sixteen instructions.
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&two_calls, .{ .max_states = 9 }));
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&two_calls, .{ .max_steps = 15 }));
    try std.testing.expectEqual(Outcome.mixed, try fixture.run(&two_calls, .{ .max_states = 10, .max_steps = 16 }));
}

test "scan tracks a return address through DUP, SWAP and POP and loses it below the window" {
    // PUSH1 9 PUSH0 SWAP1 DUP1 SWAP2 POP POP JUMP | 9: JUMPDEST STOP
    const moved = [_]u8{ 0x60, 0x09, 0x5F, 0x90, 0x80, 0x91, 0x50, 0x50, 0x56, 0x5B, 0x00 };
    var fixture = Fixture{};
    defer fixture.deinit();
    try std.testing.expectEqual(Outcome.static, try fixture.run(&moved, .{}));
    try std.testing.expectEqual(@as(?u16, 9), fixture.resolved.get(8));

    // CALLVALUE PUSH1 7 JUMPDEST SWAP1 POP JUMP | 7: JUMPDEST STOP. The state
    // at pc 3 tracks the address alone; SWAP1 moves it under an untracked item.
    const under = [_]u8{ 0x34, 0x60, 0x07, 0x5B, 0x90, 0x50, 0x56, 0x5B, 0x00 };
    try std.testing.expectEqual(Outcome.static, try fixture.run(&under, .{}));
    try std.testing.expectEqual(@as(?u16, 7), fixture.resolved.get(6));

    // PUSH1 15 PUSH4 0xFFFFFFFF AND PUSH2 0xFFFF DUP1 AND AND JUMP | 15: JUMPDEST STOP
    const masked = [_]u8{
        0x60, 0x0F, 0x63, 0xFF, 0xFF, 0xFF, 0xFF, 0x16, 0x61,
        0xFF, 0xFF, 0x80, 0x16, 0x16, 0x56, 0x5B, 0x00,
    };
    try std.testing.expectEqual(Outcome.static, try fixture.run(&masked, .{}));
    try std.testing.expectEqual(@as(?u16, 15), fixture.resolved.get(14));
    // A mask that clears low bits, and a jump to a mask, are unknown.
    const cleared = [_]u8{ 0x60, 0x07, 0x61, 0xFF, 0xF0, 0x16, 0x56, 0x5B, 0x00 };
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&cleared, .{}));
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&.{ 0x61, 0xFF, 0xFF, 0x56 }, .{}));

    // PUSH1 <dest>, then `window` x CALLVALUE and as many POPs: the address
    // left the window. With one item fewer it stays and the jump is static.
    var deep: [2 + 2 * window + 3]u8 = undefined;
    deep[0] = 0x60;
    deep[1] = 2 + 2 * window + 1;
    @memset(deep[2..][0..window], 0x34);
    @memset(deep[2 + window ..][0..window], 0x50);
    deep[2 + 2 * window ..][0..3].* = .{ 0x56, 0x5B, 0x00 };
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&deep, .{}));
    deep[2] = 0x5B;
    deep[2 + window] = 0x5B;
    try std.testing.expectEqual(Outcome.static, try fixture.run(&deep, .{}));
    try std.testing.expectEqual(@as(?u16, 2 + 2 * window + 1), fixture.resolved.get(2 + 2 * window));
}

test "scan terminates on a loop that grows the stack" {
    // JUMPDEST PUSH1 0 DUP1 JUMP: pushes pc 0 forever; the window bounds the states.
    const code = [_]u8{ 0x5B, 0x60, 0x00, 0x80, 0x56 };
    var fixture = Fixture{};
    defer fixture.deinit();
    try std.testing.expectEqual(Outcome.static, try fixture.run(&code, .{}));
    try std.testing.expectEqual(@as(?u16, 0), fixture.resolved.get(4));
}

test "scan resolves a recursive function's return to its two return addresses" {
    //  0: PUSH1 5 PUSH1 7 JUMP             call f, return to 5
    //  5: JUMPDEST STOP
    //  7: JUMPDEST CALLVALUE PUSH1 18 JUMPI   f: skip the recursion when value is set
    // 12: PUSH1 17 PUSH1 7 JUMP            call f, return to 17
    // 17: JUMPDEST
    // 18: JUMPDEST JUMP                    return
    const code = [_]u8{
        0x60, 0x05, 0x60, 0x07, 0x56, 0x5B, 0x00, 0x5B, 0x34, 0x60, 0x12, 0x57,
        0x60, 0x11, 0x60, 0x07, 0x56, 0x5B, 0x5B, 0x56,
    };
    var fixture = Fixture{};
    defer fixture.deinit();
    try std.testing.expectEqual(Outcome.mixed, try fixture.run(&code, .{ .max_states = 24 }));
    try std.testing.expectEqual(@as(?u16, 7), fixture.resolved.get(4));
    try std.testing.expectEqual(@as(?u16, 18), fixture.resolved.get(11));
    try std.testing.expectEqual(@as(?u16, 7), fixture.resolved.get(16));
    try std.testing.expectEqual(@as(?u16, null), fixture.resolved.get(19));
    for ([_]u16{ 5, 17 }) |pc| try std.testing.expect(isSet(&fixture.dynamic, pc));
    for ([_]u16{ 7, 18 }) |pc| try std.testing.expect(!isSet(&fixture.dynamic, pc));
    try std.testing.expectEqualSlices(u16, &.{ 5, 17 }, fixture.sets.of(19).?);
}

test "scan explores a function body once for all of its callers" {
    // 40 x (PUSH2 ret; PUSH2 f; JUMP; ret: JUMPDEST), STOP, then
    // f: JUMPDEST CALLVALUE POP (x 8 blocks) JUMP.
    const calls = 40;
    const body = 8;
    var code: [calls * 8 + 1 + body * 3 + 1]u8 = undefined;
    const function: u16 = calls * 8 + 1;
    for (0..calls) |index| {
        const at = index * 8;
        const ret: u16 = @intCast(at + 7);
        code[at..][0..3].* = .{ 0x61, @intCast(ret >> 8), @truncate(ret) };
        code[at + 3 ..][0..3].* = .{ 0x61, @intCast(function >> 8), @truncate(function) };
        code[at + 6 ..][0..2].* = .{ 0x56, 0x5B };
    }
    code[calls * 8] = 0x00;
    for (0..body) |index| code[function + index * 3 ..][0..3].* = .{ 0x5B, 0x34, 0x50 };
    code[code.len - 1] = 0x56;
    var fixture = Fixture{};
    defer fixture.deinit();
    // Per caller: its block, its frame and its return state. Once: the body's
    // blocks, the entry block and the waiting return jump.
    const budget = calls * 3 + body + 2;
    try std.testing.expectEqual(Outcome.unknown, try fixture.run(&code, .{ .max_states = budget - 1 }));
    try std.testing.expectEqual(Outcome.mixed, try fixture.run(&code, .{ .max_states = budget }));
    try std.testing.expectEqual(@as(usize, calls), fixture.resolved.count());
    try std.testing.expectEqual(@as(usize, calls), fixture.sets.of(@intCast(code.len - 1)).?.len);
    for (0..calls) |index| try std.testing.expect(isSet(&fixture.dynamic, index * 8 + 7));
    try std.testing.expect(!isSet(&fixture.dynamic, function));
}

test "scan puts a caller's frame back under the callee's result" {
    // The caller keeps a JUMPDEST pc (its own later target, 14) under the call:
    //  0: PUSH1 14 PUSH1 9 CALLVALUE PUSH1 16 JUMP   frame [14, 9], argument [value]
    //  9: JUMPDEST POP JUMP                          back in the caller: drop the result, jump to 14
    // 12: INVALID INVALID
    // 14: JUMPDEST STOP
    // 16: JUMPDEST DUP1 ADD SWAP1 JUMP               f(v) = v + v
    const code = [_]u8{
        0x60, 0x0E, 0x60, 0x09, 0x34, 0x60, 0x10, 0x56, 0xFE, 0x5B, 0x50, 0x56,
        0xFE, 0xFE, 0x5B, 0x00, 0x5B, 0x80, 0x01, 0x90, 0x56,
    };
    var fixture = Fixture{};
    defer fixture.deinit();
    try std.testing.expectEqual(Outcome.static, try fixture.run(&code, .{}));
    try std.testing.expectEqual(@as(?u16, 16), fixture.resolved.get(7));
    try std.testing.expectEqual(@as(?u16, 9), fixture.resolved.get(20));
    try std.testing.expectEqual(@as(?u16, 14), fixture.resolved.get(11));
}
