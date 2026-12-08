//! Storage-address plans: optional, bounded advice about which storage slots a
//! call into a contract is likely to read or write. Each predicted slot keeps
//! whether SLOAD, SSTORE or both reach it (`Access`).
//!
//! `storage_plan_extract.extract` builds a `Plan` from runtime bytecode. An
//! embedder caches the plan by code hash and, for each upcoming call, resolves
//! the plan's reads against that call's calldata, caller and storage address to
//! get concrete slot numbers it can prefetch. Guillotine does no I/O here and
//! the interpreter never consults a plan: a wrong, stale or missing plan changes
//! no execution result, gas charge or warm/cold state.
//!
//! A read's slot is an expression over call inputs and, for dependent reads,
//! over the runtime value of an earlier read (`Tag.read_value`). The embedder
//! supplies those values, either speculatively from its own database or from the
//! value an executing SLOAD returned. One resolved index can unlock several
//! independent reads, for example `a[i]` and `b[i]` after `i = cursor`.
//!
//! The plan is a plain value with no pointers, so it can be copied, stored in a
//! fixed-size cache and shared read-only between threads.

const std = @import("std");

pub const max_nodes: usize = 384;
pub const max_consts: usize = 96;
pub const max_reads: usize = 192;
pub const max_selectors: usize = 96;

/// Scope of a read reached before the selector dispatch: it applies to every call.
pub const any_scope: u16 = 0xffff;

pub const Tag = enum(u8) {
    /// `a` indexes `Plan.consts`.
    constant,
    /// `CALLDATALOAD(a)`, with `a` a byte offset.
    calldata_word,
    calldata_size,
    caller,
    address,
    origin,
    call_value,
    /// Runtime value of `Plan.reads[a]`.
    read_value,
    /// `keccak256` of the 32-byte word `a`.
    keccak1,
    /// `keccak256` of the words `a ++ b` (a Solidity mapping slot is `keccak2(key, base)`).
    keccak2,
    add,
    /// `a - b`.
    sub,
    mul,
    /// `a / b`, zero when `b` is zero.
    div,
    bit_and,
    bit_or,
    bit_xor,
    bit_not,
    /// `b << a`.
    shl,
    /// `b >> a`.
    shr,
    is_zero,
    eq,
    /// `a < b`.
    lt,
    /// `a > b`.
    gt,
};

pub const Node = struct {
    tag: Tag = .constant,
    a: u16 = 0,
    b: u16 = 0,
};

pub const ReadKind = enum(u8) {
    /// The expression is a storage slot of the executing storage context.
    slot,
    /// The expression is a DELEGATECALL target address, not a slot. When
    /// `forwards_calldata` is set the callee runs with this call's calldata,
    /// caller and storage address, so the callee's plan applies to the same inputs.
    delegate,
};

/// How the bytecode may touch a predicted slot. A predicted write is advice
/// that an SSTORE targets the slot on some path: SSTORE metering needs the
/// slot's current value, so the slot is worth prefetching, but the prediction
/// says nothing about whether a write happens, succeeds or commits.
pub const Access = enum(u8) {
    /// Only SLOAD reaches the slot.
    read,
    /// Only SSTORE reaches the slot.
    write,
    /// Both SLOAD and SSTORE reach the slot.
    read_write,

    pub fn mayRead(self: Access) bool {
        return self != .write;
    }

    pub fn mayWrite(self: Access) bool {
        return self != .read;
    }

    pub fn merge(self: Access, other: Access) Access {
        return if (self == other) self else .read_write;
    }
};

/// What a read's slot expression depends on, coarsest dependency last.
pub const ReadClass = enum(u8) {
    /// Constants only.
    fixed,
    /// Calldata, caller, address, origin or value, without hashing.
    input,
    /// A keccak over call inputs, such as a mapping or dynamic-array element.
    hashed,
    /// The runtime value of an earlier read.
    dependent,
};

pub const Read = struct {
    expr: u16 = 0,
    scope: u16 = any_scope,
    kind: ReadKind = .slot,
    access: Access = .read,
    class: ReadClass = .fixed,
    forwards_calldata: bool = false,
    /// Another read's expression uses this read's runtime value.
    has_dependents: bool = false,
};

pub const Status = enum(u8) {
    /// The plan holds at least one read.
    ok,
    /// Analysis finished and found no predictable read.
    empty,
    /// The bytecode is outside what the extractor models (empty, oversized, EOF or delegation designator).
    unsupported,
};

/// Call inputs a plan is resolved against.
pub const Inputs = struct {
    /// A prefix of the calldata. Words that need bytes past this prefix do not resolve.
    calldata: []const u8 = &.{},
    /// Full calldata length; bytes at or past it read as zero.
    calldata_len: usize = 0,
    caller: [20]u8 = @splat(0),
    /// Storage context: the account whose storage the code reads.
    address: [20]u8 = @splat(0),
    origin: [20]u8 = @splat(0),
    value: u256 = 0,
};

pub const Plan = struct {
    status: Status = .empty,
    /// A budget or capacity limit cut the analysis short; the plan is a subset.
    truncated: bool = false,
    node_count: u16 = 0,
    const_count: u16 = 0,
    read_count: u16 = 0,
    selector_count: u16 = 0,
    nodes: [max_nodes]Node = undefined,
    consts: [max_consts]u256 = undefined,
    reads: [max_reads]Read = undefined,
    selectors: [max_selectors]u32 = undefined,

    pub fn reset(self: *Plan, status: Status) void {
        self.status = status;
        self.truncated = false;
        self.node_count = 0;
        self.const_count = 0;
        self.read_count = 0;
        self.selector_count = 0;
    }

    /// Scope of a call: the index of its selector, or `any_scope` when the
    /// calldata is shorter than four bytes or names a selector the plan lacks.
    pub fn scopeOf(self: *const Plan, inputs: Inputs) u16 {
        if (inputs.calldata_len < 4 or inputs.calldata.len < 4) return any_scope;
        const selector = std.mem.readInt(u32, inputs.calldata[0..4], .big);
        for (self.selectors[0..self.selector_count], 0..) |known, index| {
            if (known == selector) return @intCast(index);
        }
        return any_scope;
    }

    /// True when read `index` belongs to a call with scope `scope`.
    pub fn applies(self: *const Plan, index: usize, scope: u16) bool {
        if (index >= self.read_count) return false;
        const read_scope = self.reads[index].scope;
        return read_scope == any_scope or read_scope == scope;
    }

    /// True when read `index` needs the runtime value of read `dependency`.
    pub fn dependsOn(self: *const Plan, index: usize, dependency: usize) bool {
        if (index >= self.read_count or dependency >= self.read_count) return false;
        var marks: [max_nodes]bool = undefined;
        const root = self.markReachable(self.reads[index].expr, &marks) orelse return false;
        for (self.nodes[0 .. root + 1], 0..) |node, position| {
            if (marks[position] and node.tag == .read_value and node.a == dependency) return true;
        }
        return false;
    }

    /// Computes the value of read `index`: a storage slot, or for a `delegate`
    /// read the target address in the low 160 bits. `values[i]` is the runtime
    /// value of read `i` when the caller knows it. Returns null while a needed
    /// value or calldata byte is unavailable.
    pub fn resolve(self: *const Plan, index: usize, inputs: Inputs, values: []const ?u256) ?u256 {
        if (index >= self.read_count) return null;
        var marks: [max_nodes]bool = undefined;
        const root = self.markReachable(self.reads[index].expr, &marks) orelse return null;
        var results: [max_nodes]u256 = undefined;
        for (self.nodes[0 .. root + 1], 0..) |node, position| {
            if (!marks[position]) continue;
            results[position] = self.evalNode(node, inputs, values, &results) orelse return null;
        }
        return results[root];
    }

    /// Marks the nodes `root` depends on. Operands always sit below their user,
    /// so one descending sweep reaches them all. Returns null for a malformed plan.
    fn markReachable(self: *const Plan, root: u16, marks: *[max_nodes]bool) ?usize {
        if (root >= self.node_count or self.node_count > max_nodes) return null;
        @memset(marks[0 .. @as(usize, root) + 1], false);
        marks[root] = true;
        var position: usize = @as(usize, root) + 1;
        while (position > 0) {
            position -= 1;
            if (!marks[position]) continue;
            const node = self.nodes[position];
            const arity = operandCount(node.tag);
            if (arity >= 1) {
                if (node.a >= position) return null;
                marks[node.a] = true;
            }
            if (arity == 2) {
                if (node.b >= position) return null;
                marks[node.b] = true;
            }
        }
        return root;
    }

    fn evalNode(
        self: *const Plan,
        node: Node,
        inputs: Inputs,
        values: []const ?u256,
        results: *const [max_nodes]u256,
    ) ?u256 {
        return switch (node.tag) {
            .constant => if (node.a < self.const_count) self.consts[node.a] else null,
            .calldata_word => calldataWord(inputs, node.a),
            .calldata_size => inputs.calldata_len,
            .caller => addressWord(inputs.caller),
            .address => addressWord(inputs.address),
            .origin => addressWord(inputs.origin),
            .call_value => inputs.value,
            .read_value => if (node.a < values.len) values[node.a] else null,
            .keccak1 => keccakWords(&.{results[node.a]}),
            .keccak2 => keccakWords(&.{ results[node.a], results[node.b] }),
            .bit_not, .is_zero => foldBinary(node.tag, results[node.a], 0),
            else => foldBinary(node.tag, results[node.a], results[node.b]),
        };
    }
};

/// Number of node operands that are node indexes.
pub fn operandCount(tag: Tag) u2 {
    return switch (tag) {
        .constant, .calldata_word, .calldata_size, .caller, .address, .origin, .call_value, .read_value => 0,
        .keccak1, .bit_not, .is_zero => 1,
        else => 2,
    };
}

/// Folds a pure operator. Unary operators ignore `b`.
pub fn foldBinary(tag: Tag, a: u256, b: u256) ?u256 {
    return switch (tag) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .div => if (b == 0) 0 else a / b,
        .bit_and => a & b,
        .bit_or => a | b,
        .bit_xor => a ^ b,
        .bit_not => ~a,
        .shl => if (a >= 256) 0 else b << @as(u8, @intCast(a)),
        .shr => if (a >= 256) 0 else b >> @as(u8, @intCast(a)),
        .is_zero => @intFromBool(a == 0),
        .eq => @intFromBool(a == b),
        .lt => @intFromBool(a < b),
        .gt => @intFromBool(a > b),
        else => null,
    };
}

pub fn keccakWords(words: []const u256) u256 {
    var bytes: [64]u8 = undefined;
    const count: usize = @min(words.len, 2);
    for (words[0..count], 0..) |word, index| {
        std.mem.writeInt(u256, bytes[index * 32 ..][0..32], word, .big);
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes[0 .. count * 32], &digest, .{});
    return std.mem.readInt(u256, &digest, .big);
}

fn addressWord(address: [20]u8) u256 {
    return std.mem.readInt(u160, &address, .big);
}

fn calldataWord(inputs: Inputs, offset: usize) ?u256 {
    if (offset >= inputs.calldata_len) return 0;
    const end = @min(offset + 32, inputs.calldata_len);
    if (end > inputs.calldata.len) return null;
    var word: [32]u8 = @splat(0);
    @memcpy(word[0 .. end - offset], inputs.calldata[offset..end]);
    return std.mem.readInt(u256, &word, .big);
}

test "resolve evaluates a mapping slot from calldata and caller" {
    var plan = Plan{};
    plan.reset(.ok);
    plan.consts[0] = 3;
    plan.nodes[0] = .{ .tag = .caller };
    plan.nodes[1] = .{ .tag = .constant, .a = 0 };
    plan.nodes[2] = .{ .tag = .keccak2, .a = 0, .b = 1 };
    plan.nodes[3] = .{ .tag = .calldata_word, .a = 4 };
    plan.nodes[4] = .{ .tag = .keccak2, .a = 3, .b = 1 };
    plan.node_count = 5;
    plan.const_count = 1;
    plan.selectors[0] = 0xa9059cbb;
    plan.selector_count = 1;
    plan.reads[0] = .{ .expr = 2, .scope = 0, .class = .hashed };
    plan.reads[1] = .{ .expr = 4, .scope = 0, .class = .hashed };
    plan.read_count = 2;

    var calldata: [68]u8 = @splat(0);
    std.mem.writeInt(u32, calldata[0..4], 0xa9059cbb, .big);
    calldata[35] = 0x77;
    const caller: [20]u8 = @splat(0x11);
    const inputs = Inputs{ .calldata = &calldata, .calldata_len = calldata.len, .caller = caller };

    try std.testing.expectEqual(@as(u16, 0), plan.scopeOf(inputs));
    try std.testing.expect(plan.applies(0, 0));
    try std.testing.expect(!plan.applies(0, 5));

    const caller_word: u256 = std.mem.readInt(u160, &caller, .big);
    try std.testing.expectEqual(keccakWords(&.{ caller_word, 3 }), plan.resolve(0, inputs, &.{}).?);
    try std.testing.expectEqual(keccakWords(&.{ 0x77, 3 }), plan.resolve(1, inputs, &.{}).?);
}

test "resolve waits for a dependency and for calldata outside the supplied prefix" {
    var plan = Plan{};
    plan.reset(.ok);
    plan.consts[0] = 7;
    plan.nodes[0] = .{ .tag = .constant, .a = 0 };
    plan.nodes[1] = .{ .tag = .read_value, .a = 0 };
    plan.nodes[2] = .{ .tag = .keccak1, .a = 0 };
    plan.nodes[3] = .{ .tag = .add, .a = 1, .b = 2 };
    plan.nodes[4] = .{ .tag = .calldata_word, .a = 36 };
    plan.node_count = 5;
    plan.const_count = 1;
    plan.reads[0] = .{ .expr = 0 };
    plan.reads[1] = .{ .expr = 3, .class = .dependent };
    plan.reads[2] = .{ .expr = 4, .class = .input };
    plan.read_count = 3;

    const calldata: [40]u8 = @splat(0xff);
    const inputs = Inputs{ .calldata = &calldata, .calldata_len = 100 };
    try std.testing.expectEqual(@as(u256, 7), plan.resolve(0, inputs, &.{}).?);
    try std.testing.expect(plan.resolve(1, inputs, &.{}) == null);
    try std.testing.expect(plan.resolve(1, inputs, &.{null}) == null);
    try std.testing.expectEqual(keccakWords(&.{7}) +% 5, plan.resolve(1, inputs, &.{5}).?);
    try std.testing.expect(plan.dependsOn(1, 0));
    try std.testing.expect(!plan.dependsOn(0, 1));
    try std.testing.expect(!plan.dependsOn(2, 0));
    // Bytes 36..68 extend past the 40-byte prefix of a 100-byte calldata.
    try std.testing.expect(plan.resolve(2, inputs, &.{}) == null);
    const short = Inputs{ .calldata = &calldata, .calldata_len = 40 };
    try std.testing.expectEqual(@as(u256, 0xffffffff) << 224, plan.resolve(2, short, &.{}).?);
}

test "resolve rejects a malformed plan instead of reading out of bounds" {
    var plan = Plan{};
    plan.reset(.ok);
    plan.nodes[0] = .{ .tag = .add, .a = 0, .b = 1 };
    plan.nodes[1] = .{ .tag = .constant, .a = 9 };
    plan.node_count = 2;
    plan.reads[0] = .{ .expr = 0 };
    plan.reads[1] = .{ .expr = 1 };
    plan.reads[2] = .{ .expr = 40 };
    plan.read_count = 3;
    try std.testing.expect(plan.resolve(0, .{}, &.{}) == null);
    try std.testing.expect(plan.resolve(1, .{}, &.{}) == null);
    try std.testing.expect(plan.resolve(2, .{}, &.{}) == null);
    try std.testing.expect(plan.resolve(3, .{}, &.{}) == null);
}

test "foldBinary follows EVM operand order and edge cases" {
    try std.testing.expectEqual(@as(u256, 1), foldBinary(.sub, 3, 2).?);
    try std.testing.expectEqual(@as(u256, 0), foldBinary(.div, 3, 0).?);
    try std.testing.expectEqual(@as(u256, 8), foldBinary(.shl, 3, 1).?);
    try std.testing.expectEqual(@as(u256, 0), foldBinary(.shr, 256, 1).?);
    try std.testing.expectEqual(@as(u256, 1), foldBinary(.lt, 1, 2).?);
    try std.testing.expectEqual(@as(u256, 0), foldBinary(.gt, 1, 2).?);
    try std.testing.expect(foldBinary(.keccak1, 1, 2) == null);
}

test "Access merges to read_write and reports each direction" {
    try std.testing.expectEqual(Access.read, Access.read.merge(.read));
    try std.testing.expectEqual(Access.read_write, Access.read.merge(.write));
    try std.testing.expectEqual(Access.read_write, Access.write.merge(.read_write));
    try std.testing.expect(Access.read.mayRead() and !Access.read.mayWrite());
    try std.testing.expect(!Access.write.mayRead() and Access.write.mayWrite());
    try std.testing.expect(Access.read_write.mayRead() and Access.read_write.mayWrite());
}
