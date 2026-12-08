//! Scratch state of the storage-plan extractor (`storage_plan_extract.zig`):
//! the symbolic machine state of one path, and the workspace that interns
//! expression nodes and queues pending paths. Nothing here allocates.

const std = @import("std");
const storage_plan = @import("storage_plan.zig");

/// Largest code the extractor accepts (the EIP-170 limit).
pub const max_code_size: usize = 24576;

pub const ws_nodes: usize = 8192;
pub const ws_consts: usize = 2048;
pub const ws_table: usize = 16384;
pub const ws_reads: usize = 512;
pub const max_pending: usize = 96;
pub const stack_window: usize = 48;
pub const mem_words: usize = 12;
pub const max_probes: usize = 64;
pub const max_offset: u256 = 0xffff_ffff;

/// Workspace node 0 stands for a value the walk cannot express.
pub const unknown: u16 = 0;
pub const dropped_read: u16 = 0xffff;
pub const any_index: usize = storage_plan.max_selectors;

pub const MemWord = struct { offset: u32, node: u16 };

pub const State = struct {
    pc: u32 = 0,
    scope: u16 = storage_plan.any_scope,
    depth: u8 = 0,
    mem_count: u8 = 0,
    /// The window lost its deepest entries; deeper reads yield `unknown`.
    dropped: bool = false,
    /// A call or create has run, so RETURNDATASIZE is no longer zero.
    called: bool = false,
    /// Memory offset holding an unmodified copy of the whole calldata.
    forward_dest: ?u32 = null,
    stack: [stack_window]u16 = undefined,
    mem: [mem_words]MemWord = undefined,

    pub fn push(self: *State, node: u16) void {
        if (self.depth == stack_window) {
            std.mem.copyForwards(u16, self.stack[0 .. stack_window - 1], self.stack[1..stack_window]);
            self.depth -= 1;
            self.dropped = true;
        }
        self.stack[self.depth] = node;
        self.depth += 1;
    }

    pub fn pop(self: *State) ?u16 {
        if (self.depth == 0) return if (self.dropped) unknown else null;
        self.depth -= 1;
        return self.stack[self.depth];
    }

    pub fn popN(self: *State, comptime count: usize) ?[count]u16 {
        var out: [count]u16 = undefined;
        for (&out) |*item| item.* = self.pop() orelse return null;
        return out;
    }

    /// `position` 1 is the top of the stack.
    pub fn peek(self: *const State, position: usize) ?u16 {
        if (position > self.depth) return if (self.dropped) unknown else null;
        return self.stack[self.depth - position];
    }

    pub fn swap(self: *State, position: usize) bool {
        if (self.depth == 0) return self.dropped;
        if (position + 1 > self.depth) {
            if (!self.dropped) return false;
            self.stack[self.depth - 1] = unknown;
            return true;
        }
        std.mem.swap(u16, &self.stack[self.depth - 1], &self.stack[self.depth - 1 - position]);
        return true;
    }

    pub fn memLoad(self: *const State, offset: u256) u16 {
        for (self.mem[0..self.mem_count]) |word| {
            if (word.offset == offset) return word.node;
        }
        return unknown;
    }

    /// Forgets tracked words overlapping `[start, start + len)`.
    pub fn memForget(self: *State, start: u256, len: u256) void {
        var kept: u8 = 0;
        for (self.mem[0..self.mem_count]) |word| {
            const overlaps = @as(u256, word.offset) + 32 > start and word.offset < start +| len;
            if (overlaps) continue;
            self.mem[kept] = word;
            kept += 1;
        }
        self.mem_count = kept;
    }

    pub fn memStore(self: *State, offset: u32, node: u16) void {
        self.memForget(offset, 32);
        if (node == unknown) return;
        if (self.mem_count == mem_words) {
            std.mem.copyForwards(MemWord, self.mem[0 .. mem_words - 1], self.mem[1..mem_words]);
            self.mem_count -= 1;
        }
        self.mem[self.mem_count] = .{ .offset = offset, .node = node };
        self.mem_count += 1;
    }
};

pub const WsRead = struct {
    expr: u16,
    scope: u16,
    kind: storage_plan.ReadKind,
    access: storage_plan.Access,
    forwards_calldata: bool,
};

/// Scratch state for one `extract` call. About 220 kB; allocate one per worker
/// and reuse it. `extract` resets it, so it needs no initialization.
pub const Workspace = struct {
    node_count: usize = 0,
    const_count: usize = 0,
    read_count: usize = 0,
    selector_count: usize = 0,
    pending_count: usize = 0,
    nodes: [ws_nodes]storage_plan.Node = undefined,
    consts: [ws_consts]u256 = undefined,
    table: [ws_table]u16 = undefined,
    reads: [ws_reads]WsRead = undefined,
    read_remap: [ws_reads]u16 = undefined,
    selectors: [storage_plan.max_selectors]u32 = undefined,
    scope_steps: [storage_plan.max_selectors + 1]u32 = undefined,
    scope_forks: [storage_plan.max_selectors + 1]u16 = undefined,
    scope_reads: [storage_plan.max_selectors + 1]u16 = undefined,
    pending: [max_pending]State = undefined,
    marks: [ws_nodes]u8 = undefined,
    reach: [ws_nodes]bool = undefined,
    remap: [ws_nodes]u16 = undefined,
    jumpdests: [max_code_size / 8]u8 = undefined,

    pub fn reset(self: *Workspace, code: []const u8) void {
        self.node_count = 1;
        self.nodes[0] = .{};
        self.const_count = 0;
        self.read_count = 0;
        self.selector_count = 0;
        self.pending_count = 0;
        @memset(&self.table, 0);
        @memset(&self.scope_steps, 0);
        @memset(&self.scope_forks, 0);
        @memset(&self.scope_reads, 0);
        @memset(&self.jumpdests, 0);
        var pc: usize = 0;
        while (pc < code.len) {
            const op = code[pc];
            if (op == 0x5b) self.jumpdests[pc / 8] |= @as(u8, 1) << @as(u3, @intCast(pc % 8));
            pc += if (op >= 0x60 and op <= 0x7f) @as(usize, op - 0x5f) + 1 else 1;
        }
    }

    pub fn isJumpdest(self: *const Workspace, pc: u256, code_len: usize) bool {
        if (pc >= code_len) return false;
        const index: usize = @intCast(pc);
        return self.jumpdests[index / 8] & (@as(u8, 1) << @as(u3, @intCast(index % 8))) != 0;
    }

    pub fn constOf(self: *const Workspace, node: u16) ?u256 {
        if (node == unknown or self.nodes[node].tag != .constant) return null;
        return self.consts[self.nodes[node].a];
    }

    pub fn tagOf(self: *const Workspace, node: u16) ?storage_plan.Tag {
        return if (node == unknown) null else self.nodes[node].tag;
    }

    /// Returns the node for `value`, or `unknown` when the pools are full.
    pub fn constant(self: *Workspace, value: u256) u16 {
        const low: u64 = @truncate(value ^ (value >> 64) ^ (value >> 128) ^ (value >> 192));
        var slot: usize = @intCast((low *% 0x9e3779b97f4a7c15) >> 50);
        var probes: usize = 0;
        while (probes < max_probes) : (probes += 1) {
            const entry = self.table[slot];
            if (entry == 0) break;
            const node = self.nodes[entry];
            if (node.tag == .constant and self.consts[node.a] == value) return entry;
            slot = (slot + 1) % ws_table;
        }
        if (probes == max_probes or self.node_count >= ws_nodes or self.const_count >= ws_consts) return unknown;
        self.consts[self.const_count] = value;
        self.nodes[self.node_count] = .{ .tag = .constant, .a = @intCast(self.const_count) };
        self.table[slot] = @intCast(self.node_count);
        self.const_count += 1;
        self.node_count += 1;
        return self.table[slot];
    }

    /// Returns the unique node for `(tag, a, b)`, or `unknown` when the pool is full.
    pub fn intern(self: *Workspace, tag: storage_plan.Tag, a: u16, b: u16) u16 {
        const key = (@as(u64, @backingInt(tag)) << 32) | (@as(u64, a) << 16) | b;
        var slot: usize = @intCast((key *% 0x9e3779b97f4a7c15) >> 50);
        var probes: usize = 0;
        while (probes < max_probes) : (probes += 1) {
            const entry = self.table[slot];
            if (entry == 0) break;
            const node = self.nodes[entry];
            if (node.tag == tag and node.a == a and node.b == b) return entry;
            slot = (slot + 1) % ws_table;
        }
        if (probes == max_probes or self.node_count >= ws_nodes) return unknown;
        self.nodes[self.node_count] = .{ .tag = tag, .a = a, .b = b };
        self.table[slot] = @intCast(self.node_count);
        self.node_count += 1;
        return self.table[slot];
    }

    pub fn unary(self: *Workspace, tag: storage_plan.Tag, a: u16) u16 {
        if (a == unknown) return unknown;
        if (self.constOf(a)) |value| {
            if (storage_plan.foldBinary(tag, value, 0)) |folded| return self.constant(folded);
        }
        return self.intern(tag, a, 0);
    }

    pub fn binary(self: *Workspace, tag: storage_plan.Tag, a: u16, b: u16) u16 {
        if (a == unknown or b == unknown) return unknown;
        if (self.constOf(a)) |left| {
            if (self.constOf(b)) |right| {
                if (storage_plan.foldBinary(tag, left, right)) |folded| return self.constant(folded);
            }
        }
        const commutative = switch (tag) {
            .add, .mul, .bit_and, .bit_or, .bit_xor, .eq => true,
            else => false,
        };
        if (commutative and a > b) return self.intern(tag, b, a);
        return self.intern(tag, a, b);
    }

    pub fn keccak(self: *Workspace, first: u16, second: ?u16) u16 {
        if (first == unknown) return unknown;
        const other = second orelse {
            if (self.constOf(first)) |value| return self.constant(storage_plan.keccakWords(&.{value}));
            return self.intern(.keccak1, first, 0);
        };
        if (other == unknown) return unknown;
        if (self.constOf(first)) |left| {
            if (self.constOf(other)) |right| return self.constant(storage_plan.keccakWords(&.{ left, right }));
        }
        return self.intern(.keccak2, first, other);
    }

    /// True for the expressions compilers use to load the four selector bytes.
    pub fn isSelector(self: *const Workspace, node: u16) bool {
        if (node == unknown) return false;
        const item = self.nodes[node];
        const word_zero = struct {
            pub fn check(ws: *const Workspace, index: u16) bool {
                return index != unknown and ws.nodes[index].tag == .calldata_word and ws.nodes[index].a == 0;
            }
        }.check;
        return switch (item.tag) {
            .shr => word_zero(self, item.b) and self.constOf(item.a) == @as(u256, 224),
            .div => word_zero(self, item.a) and self.constOf(item.b) == @as(u256, 1) << 224,
            .bit_and => blk: {
                const mask: u256 = 0xffffffff;
                if (self.constOf(item.a) == mask) break :blk self.isSelectorLoad(item.b);
                if (self.constOf(item.b) == mask) break :blk self.isSelectorLoad(item.a);
                break :blk false;
            },
            else => false,
        };
    }

    pub fn isSelectorLoad(self: *const Workspace, node: u16) bool {
        if (node == unknown or self.nodes[node].tag == .bit_and) return false;
        return self.isSelector(node);
    }

    /// Reads `cond` as a selector comparison. `on_taken` tells which JUMPI side matched.
    pub fn selectorBranch(self: *const Workspace, cond: u16) ?SelectorBranch {
        if (cond == unknown) return null;
        const item = self.nodes[cond];
        return switch (item.tag) {
            .eq => self.selectorPair(item, true),
            .sub, .bit_xor => self.selectorPair(item, false),
            .is_zero => blk: {
                const inner = self.selectorBranch(item.a) orelse break :blk null;
                break :blk .{ .selector = inner.selector, .on_taken = !inner.on_taken };
            },
            else => null,
        };
    }

    pub fn selectorPair(self: *const Workspace, item: storage_plan.Node, on_taken: bool) ?SelectorBranch {
        const value = if (self.isSelector(item.a))
            self.constOf(item.b)
        else if (self.isSelector(item.b))
            self.constOf(item.a)
        else
            null;
        const selector = value orelse return null;
        if (selector > 0xffffffff) return null;
        return .{ .selector = @intCast(selector), .on_taken = on_taken };
    }
};

pub const SelectorBranch = struct { selector: u32, on_taken: bool };

test "Workspace interns equal expressions once and folds constants" {
    const ws = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(ws);
    ws.reset(&.{ 0x5b, 0x60, 0x5b, 0x5b });
    try std.testing.expect(ws.isJumpdest(0, 4));
    try std.testing.expect(!ws.isJumpdest(2, 4));
    try std.testing.expect(ws.isJumpdest(3, 4));
    try std.testing.expect(!ws.isJumpdest(4, 4));

    const seven = ws.constant(7);
    try std.testing.expectEqual(seven, ws.constant(7));
    try std.testing.expectEqual(@as(u256, 7), ws.constOf(seven).?);
    try std.testing.expectEqual(@as(u256, 14), ws.constOf(ws.binary(.add, seven, seven)).?);
    const caller = ws.intern(.caller, 0, 0);
    // Commutative operators share one node whatever the operand order.
    try std.testing.expectEqual(ws.binary(.add, caller, seven), ws.binary(.add, seven, caller));
    try std.testing.expect(ws.binary(.sub, caller, seven) != ws.binary(.sub, seven, caller));
    try std.testing.expectEqual(unknown, ws.binary(.add, unknown, seven));
    try std.testing.expectEqual(storage_plan.keccakWords(&.{7}), ws.constOf(ws.keccak(seven, null)).?);
}

test "State keeps a bounded stack window and forgets overlapping memory words" {
    var state = State{};
    try std.testing.expect(state.pop() == null);
    var index: u16 = 1;
    while (index <= stack_window + 1) : (index += 1) state.push(index);
    try std.testing.expect(state.dropped);
    try std.testing.expectEqual(@as(u16, stack_window + 1), state.peek(1).?);
    // The deepest entry fell out of the window: reading it yields `unknown`, not underflow.
    try std.testing.expectEqual(unknown, state.peek(stack_window + 1).?);

    state.memStore(0, 5);
    state.memStore(32, 6);
    try std.testing.expectEqual(@as(u16, 5), state.memLoad(0));
    state.memForget(16, 1);
    try std.testing.expectEqual(unknown, state.memLoad(0));
    try std.testing.expectEqual(@as(u16, 6), state.memLoad(32));
}
