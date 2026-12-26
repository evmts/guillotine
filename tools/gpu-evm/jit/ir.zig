//! Values of a compiled contract in single-assignment form.
//!
//! Every value and every effect is a node. Pure nodes are shared: asking for the same operation on
//! the same operands returns the existing node when its block dominates the current one. Nodes with
//! effects are executed in the order of the block they were appended to.
const std = @import("std");
const opcode = @import("op.zig");
const Range = @import("range.zig").Range;
const Order = @import("order.zig").Order;

const Allocator = std.mem.Allocator;

pub const Id = u32;
pub const no: Id = 0xffff_ffff;

pub const Tag = enum(u8) {
    /// `imm` indexes `Values.consts`.
    constant,
    /// Parameter of a block: the predecessors assign it.
    param,

    // Pure operations. Operands are in stack order.
    add,
    mul,
    sub,
    div,
    sdiv,
    mod,
    smod,
    addmod,
    mulmod,
    exp,
    signextend,
    lt,
    slt,
    eq,
    iszero,
    @"and",
    @"or",
    xor,
    not,
    shl,
    shr,
    sar,
    byte,
    clz,
    /// 1 when a + b does not fit in 256 bits.
    carry,
    /// 1 when a * b fits in 256 bits.
    fits,
    /// 1 when a * b / a = b in 256-bit arithmetic with x / 0 = 0.
    back,

    // Constant during a frame.
    address,
    origin,
    caller,
    callvalue,
    calldatasize,
    gasprice,
    coinbase,
    timestamp,
    number,
    prevrandao,
    gaslimit,
    chainid,
    basefee,
    blobbasefee,
    /// Hash of block a.
    blockhash,
    /// 32 bytes of calldata from offset a.
    calldata,
    /// Keccak-256 of the first `imm` bytes of the listed words.
    hash,
    /// Size of the return data of the last call. A call ends the function, so it cannot change here.
    returndatasize,
    /// Word `imm` of the return data, with zeros behind the end.
    returned,
    /// Word `imm` of the return data, with the bytes of a behind the end.
    returned_over,
    /// 1 when the last call succeeded.
    called,
    /// The value of node `imm`, saved before the last call.
    reload,

    // Reads. They depend on the effects before them.
    gas,
    /// Value of storage slot a (an overlay index).
    sload,
    tload,
    selfbalance,
    /// 32 bytes of lane memory from offset a.
    mload,
    /// Keccak-256 of b bytes of lane memory from offset a.
    hash_memory,

    // Effects.
    /// Overlay index of the storage slot with key a. Charges the access; a warm one costs `imm`.
    slot,
    balance,
    codesize,
    codehash,
    /// Memory size in words after an access of c bytes at b, when it was a words. `imm` is 1
    /// when lane memory is in use. Charges the growth.
    grow,
    charge,
    /// Charges `imm` gas for every started word of a bytes.
    charge_words,
    /// Charges `imm` gas for every byte of a.
    charge_bytes,
    /// Charges 50 gas for every byte of the exponent a.
    charge_exponent,
    /// Out of gas when at most 2300 gas is left.
    sentry,
    /// Halts in a static frame.
    writable,
    /// Halts in a static frame when a is not zero.
    unpaid,
    /// Bounds loops: halts when gas ran out and stops at the step limit.
    bound,
    /// Leaves the compiled subset when a is below `imm`.
    guard,
    /// Stores b in slot a; c is the current value when it is known.
    sstore,
    tstore,
    /// Starts to use lane memory: room for a words.
    open,
    /// Zeroes the words a .. b of lane memory.
    zero,
    /// Lane memory grows from a to b words.
    extend,
    /// Stores the bytes of a that b selects in memory word `imm`.
    put,
    mstore,
    mstore8,
    /// Copies c bytes from offset b of the source to memory offset a.
    copy_calldata,
    copy_code,
    copy_memory,
    copy_returndata,
    /// Halts when a + b exceeds the size of the return data.
    inside_returndata,
    /// Event with `imm` topics; the list holds the topics, then data words; a is the size.
    log,
    /// Event with the listed topics and b bytes of lane memory from offset a.
    log_memory,

    // Exits.
    /// Ends the frame with status `imm`. The list holds the output words, a their size in bytes.
    finish,
    /// Ends the frame with status `imm` and b bytes of lane memory from offset a.
    finish_memory,
    /// Exceptional halt with status `imm`.
    halt,
    /// Leaves the compiled subset. `imm` tells why.
    cold,
    /// External call, see calls.zig: `imm` holds the opcode, a the words of memory in use, the list the
    /// operands. The function returns and continues at another block.
    call,

    pub fn pure(tag: Tag) bool {
        return @backingInt(tag) <= @backingInt(Tag.reload);
    }

    /// True when the node can go away with its last use.
    pub fn removable(tag: Tag) bool {
        return @backingInt(tag) <= @backingInt(Tag.hash_memory);
    }
};

pub const Node = struct {
    tag: Tag,
    block: u32,
    a: Id = no,
    b: Id = no,
    c: Id = no,
    imm: u32 = 0,
    /// Further operands in `Values.extra`.
    first: u32 = 0,
    count: u32 = 0,
    range: Range = .{},
    next: Id = no,
    live: bool = false,
};

/// An interval that holds for a node in part of the program.
pub const Fact = struct { id: Id, range: Range };

pub const Values = struct {
    arena: Allocator,
    order: *const Order,
    nodes: std.ArrayList(Node) = .empty,
    consts: std.ArrayList(u256) = .empty,
    extra: std.ArrayList(Id) = .empty,
    table: std.AutoHashMapUnmanaged(u64, Id) = .empty,
    /// Receives new pure nodes.
    body: *std.ArrayList(Id),
    /// Receives nodes with effects and reads, normally the same list.
    effects: *std.ArrayList(Id),
    block: u32,
    facts: *std.ArrayList(Fact),

    pub fn node(self: *const Values, id: Id) Node {
        return self.nodes.items[id];
    }

    pub fn list(self: *const Values, id: Id) []const Id {
        const n = self.nodes.items[id];
        return self.extra.items[n.first..][0..n.count];
    }

    /// The constant behind a node, or null. A node with one possible value counts as constant.
    pub fn constant(self: *const Values, id: Id) ?u256 {
        const n = self.nodes.items[id];
        if (n.tag == .constant) return self.consts.items[n.imm];
        return self.range(id).single();
    }

    /// The interval of a node at the current place in the program.
    pub fn range(self: *const Values, id: Id) Range {
        var r = self.nodes.items[id].range;
        for (self.facts.items) |fact| {
            if (fact.id == id) r = r.meet(fact.range);
        }
        return r;
    }

    /// Remembers that a node lies in an interval from here on.
    pub fn learn(self: *Values, id: Id, r: Range) !void {
        const old = self.range(id);
        const new = old.meet(r);
        if (new.min == old.min and new.max == old.max) return;
        for (self.facts.items) |*fact| {
            if (fact.id == id) {
                fact.range = new;
                return;
            }
        }
        try self.facts.append(self.arena, .{ .id = id, .range = new });
    }

    /// The node of a constant.
    pub fn int(self: *Values, value: u256) !Id {
        var hash: std.hash.Wyhash = .init(1);
        hash.update(std.mem.asBytes(&value));
        const slot = try self.table.getOrPut(self.arena, hash.final());
        if (!slot.found_existing) slot.value_ptr.* = no;
        var id = slot.value_ptr.*;
        while (id != no) : (id = self.nodes.items[id].next) {
            const n = self.nodes.items[id];
            if (n.tag == .constant and self.consts.items[n.imm] == value) return id;
        }
        const made: Id = @intCast(self.nodes.items.len);
        try self.nodes.append(self.arena, .{
            .tag = .constant,
            .block = self.order.root,
            .imm = @intCast(self.consts.items.len),
            .range = .one(value),
            .next = slot.value_ptr.*,
        });
        try self.consts.append(self.arena, value);
        slot.value_ptr.* = made;
        return made;
    }

    /// Shares or appends a pure node.
    pub fn share(self: *Values, want: Node, more: []const Id) !Id {
        const slot = try self.table.getOrPut(self.arena, key(want, more));
        if (!slot.found_existing) slot.value_ptr.* = no;
        var id = slot.value_ptr.*;
        while (id != no) : (id = self.nodes.items[id].next) {
            const n = self.nodes.items[id];
            if (!same(n, want) or !std.mem.eql(Id, self.list(id), more)) continue;
            if (self.order.dominates(n.block, self.block)) return id;
        }
        const made = try self.append(want, more);
        self.nodes.items[made].next = slot.value_ptr.*;
        slot.value_ptr.* = made;
        return made;
    }

    /// Appends a node to the current block.
    pub fn append(self: *Values, want: Node, more: []const Id) !Id {
        const made: Id = @intCast(self.nodes.items.len);
        var n = want;
        n.block = self.block;
        n.first = @intCast(self.extra.items.len);
        n.count = @intCast(more.len);
        n.next = no;
        try self.extra.appendSlice(self.arena, more);
        try self.nodes.append(self.arena, n);
        const list_of_kind = if (n.tag.pure()) self.body else self.effects;
        try list_of_kind.append(self.arena, made);
        return made;
    }
};

fn same(a: Node, b: Node) bool {
    return a.tag == b.tag and a.a == b.a and a.b == b.b and a.c == b.c and a.imm == b.imm;
}

fn key(n: Node, more: []const Id) u64 {
    const head = [_]u32{ @backingInt(n.tag), n.a, n.b, n.c, n.imm };
    var hash: std.hash.Wyhash = .init(2);
    hash.update(std.mem.asBytes(&head));
    hash.update(std.mem.sliceAsBytes(more));
    return hash.final();
}
