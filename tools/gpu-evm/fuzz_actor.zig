//! A contract that runs a script from calldata. One contract gives every transaction its own
//! sequence of storage, balance, call and rollback operations, which makes conflicts between
//! transactions easy to write by hand and to generate.
//!
//! A command takes three words: number, a, b. Commands with nested data are followed by b bytes.
//! Values that a command reads go to a log, so a wrong read changes the receipt.
const std = @import("std");
const types = @import("types.zig");
const ops = @import("fuzz_ops.zig");
const assembler = @import("fuzz_asm.zig");

const Allocator = std.mem.Allocator;
const Builder = assembler.Builder;
const Label = assembler.Label;
const Op = ops.Op;

pub const Pair = struct { a: u256, b: u256 };
/// A call that runs a script in another actor.
pub const Nested = struct { to: types.Address, script: []const Command };
/// `word` is the value of CREATE or the salt of CREATE2.
pub const Child = struct { word: u256 = 0, init: []const u8 };
pub const Send = struct { to: types.Address, value: u256 };

pub const Command = union(enum) {
    /// slot[a] = b
    store: Pair,
    /// slot[a] += b
    add: Pair,
    /// Logs slot[a].
    show: u256,
    /// Reverts unless slot[a] == b.
    need: Pair,
    /// Stops unless slot[a] == b.
    gate: Pair,
    /// slot[b] = slot[a]
    copy: Pair,
    /// slot[slot[a]] += b: the written location depends on a stored value.
    chase: Pair,
    /// slot[keccak(a, 0)] += b, a Solidity mapping.
    map: Pair,
    /// Transient slot[a] = b
    tstore: Pair,
    /// Logs the transient slot a.
    tshow: u256,
    /// Sends wei without data and logs the result.
    send: Send,
    /// Logs the balance.
    balance: types.Address,
    /// Logs the own balance with SELFBALANCE.
    self,
    /// Logs EXTCODESIZE.
    size: types.Address,
    /// Logs EXTCODEHASH.
    hash: types.Address,
    /// Logs the first word of the code with EXTCODECOPY.
    peek: types.Address,
    call: Nested,
    delegate: Nested,
    static: Nested,
    create: Child,
    create2: Child,
    /// Reverts with one word.
    fail: u256,
    /// Returns slot[a].
    give: u256,
    stop,
    invalid,
    destroy: types.Address,
    /// Counts down from a.
    burn: u256,
};

const Tag = std.meta.Tag(Command);
const commands = std.enums.values(Tag);

fn number(address: types.Address) u256 {
    return std.mem.readInt(u160, &address, .big);
}

const Encoded = struct { a: u256 = 0, b: u256 = 0, data: []const u8 = &.{} };

fn encodeOne(arena: Allocator, command: Command) Allocator.Error!Encoded {
    return switch (command) {
        .store, .add, .need, .gate, .copy, .chase, .map, .tstore => |pair| .{ .a = pair.a, .b = pair.b },
        .show, .tshow, .fail, .give, .burn => |a| .{ .a = a },
        .balance, .size, .hash, .peek, .destroy => |address| .{ .a = number(address) },
        .send => |send| .{ .a = number(send.to), .b = send.value },
        .self, .stop, .invalid => .{},
        .call, .delegate, .static => |target| blk: {
            const data = try encode(arena, target.script);
            break :blk .{ .a = number(target.to), .b = data.len, .data = data };
        },
        .create, .create2 => |child| .{ .a = child.word, .b = child.init.len, .data = child.init },
    };
}

/// Encodes a script as calldata.
pub fn encode(arena: Allocator, script: []const Command) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (script) |command| {
        const item = try encodeOne(arena, command);
        for ([_]u256{ @backingInt(@as(Tag, command)), item.a, item.b }) |value| {
            var word: [32]u8 = undefined;
            std.mem.writeInt(u256, &word, value, .big);
            try out.appendSlice(arena, &word);
        }
        try out.appendSlice(arena, item.data);
    }
    return out.items;
}

/// Reads calldata back into a script. Null when it is not the encoding of one.
pub fn decode(arena: Allocator, data: []const u8) Allocator.Error!?[]const Command {
    var out: std.ArrayList(Command) = .empty;
    var rest = data;
    while (rest.len > 0) {
        if (rest.len < 96) return null;
        const tag = std.mem.readInt(u256, rest[0..32], .big);
        const a = std.mem.readInt(u256, rest[32..64], .big);
        const b = std.mem.readInt(u256, rest[64..96], .big);
        rest = rest[96..];
        if (tag >= commands.len) return null;
        const nested = switch (commands[@intCast(tag)]) {
            .call, .delegate, .static, .create, .create2 => b,
            else => 0,
        };
        if (nested > rest.len) return null;
        const inner = rest[0..@intCast(nested)];
        rest = rest[inner.len..];
        try out.append(arena, (try decodeOne(arena, commands[@intCast(tag)], a, b, inner)) orelse return null);
    }
    const again = try encode(arena, out.items);
    return if (std.mem.eql(u8, again, data)) out.items else null;
}

fn decodeOne(arena: Allocator, tag: Tag, a: u256, b: u256, inner: []const u8) Allocator.Error!?Command {
    var address: types.Address = undefined;
    std.mem.writeInt(u160, &address, @truncate(a), .big);
    switch (tag) {
        inline .store, .add, .need, .gate, .copy, .chase, .map, .tstore => |t| {
            return @unionInit(Command, @tagName(t), .{ .a = a, .b = b });
        },
        inline .show, .tshow, .fail, .give, .burn => |t| return @unionInit(Command, @tagName(t), a),
        inline .balance, .size, .hash, .peek, .destroy => |t| return @unionInit(Command, @tagName(t), address),
        inline .self, .stop, .invalid => |t| return @unionInit(Command, @tagName(t), {}),
        .send => return .{ .send = .{ .to = address, .value = b } },
        inline .call, .delegate, .static => |t| {
            const script = (try decode(arena, inner)) orelse return null;
            return @unionInit(Command, @tagName(t), .{ .to = address, .script = script });
        },
        inline .create, .create2 => |t| return @unionInit(Command, @tagName(t), .{ .word = a, .init = inner }),
    }
}

/// Pushes calldata word `index` of the current command. `depth` is the DUP index of the cursor.
fn argument(b: *Builder, depth: usize, index: u8) !void {
    try b.op(.dup(depth));
    try b.push(@as(u256, index) * 32);
    try b.seq(&.{ .add, .calldataload });
}

/// LOG, RETURN or REVERT of memory [0, words * 32).
fn logWords(b: *Builder, words: u8, op: Op) !void {
    try b.push(@as(u256, words) * 32);
    try b.seq(&.{ .push0, op });
}

/// Stores the top item at memory 0 and logs it. LOG1 takes the next item as the topic.
fn logTop(b: *Builder, op: Op) !void {
    try b.seq(&.{ .push0, .mstore });
    try logWords(b, 1, op);
}

/// Copies the nested data to memory 0 and leaves its length on the stack above the cursor.
fn copyNested(b: *Builder) !void {
    try argument(b, 1, 2);
    try b.op(.dup1);
    try b.op(.dup3);
    try b.push(96);
    try b.seq(&.{ .add, .push0, .calldatacopy });
}

fn callNested(b: *Builder, op: Op) !void {
    try copyNested(b);
    try b.push(32);
    try b.push(64);
    try b.seq(&.{ .dup3, .push0 });
    if (op == .call) try b.op(.push0);
    try argument(b, if (op == .call) 7 else 6, 1);
    try b.seq(&.{ .gas, op, .push0, .mstore, .returndatasize });
    try b.push(32);
    try b.op(.mstore);
    try logWords(b, 3, .log0);
    try b.op(.add);
}

fn createNested(b: *Builder, op: Op) !void {
    try copyNested(b);
    if (op == .create2) try argument(b, 2, 1);
    try b.op(if (op == .create) .dup1 else .dup2);
    try b.op(.push0);
    if (op == .create) try argument(b, 4, 1) else try b.op(.push0);
    try b.op(op);
    try logTop(b, .log0);
    try b.op(.add);
}

fn burn(b: *Builder) !void {
    const loop = b.label();
    const done = b.label();
    try argument(b, 1, 1);
    try b.place(loop);
    try b.seq(&.{ .dup1, .iszero });
    try b.jumpi(done);
    try b.push(1);
    try b.seq(&.{ .swap1, .sub });
    try b.jump(loop);
    try b.place(done);
    try b.op(.pop);
}

/// Storage commands. The stack holds the cursor before and after.
fn storage(b: *Builder, tag: Tag, next: Label) !void {
    switch (tag) {
        .store, .tstore => {
            try argument(b, 1, 2);
            try argument(b, 2, 1);
            try b.op(if (tag == .store) .sstore else .tstore);
        },
        .add, .chase => {
            try argument(b, 1, 2);
            try argument(b, 2, 1);
            if (tag == .chase) try b.op(.sload);
            try b.seq(&.{ .dup1, .sload, .dup3, .add, .swap1, .sstore, .pop });
        },
        .need, .gate => {
            try argument(b, 1, 2);
            try argument(b, 2, 1);
            try b.seq(&.{ .sload, .eq });
            try b.jumpi(next);
            if (tag == .gate) return b.op(.stop);
            try b.seq(&.{ .push0, .mstore });
            try logWords(b, 1, .revert);
        },
        .copy => {
            try argument(b, 1, 1);
            try b.op(.sload);
            try argument(b, 2, 2);
            try b.op(.sstore);
        },
        else => {
            try argument(b, 1, 2);
            try argument(b, 2, 1);
            try b.seq(&.{ .push0, .mstore, .push0 });
            try b.push(32);
            try b.op(.mstore);
            try b.push(64);
            try b.seq(&.{ .push0, .keccak256, .dup1, .sload, .dup3, .add, .swap1, .sstore, .pop });
        },
    }
}

/// Commands that log one word about a slot or an account, with the operand as the topic.
fn look(b: *Builder, tag: Tag) !void {
    try argument(b, 1, 1);
    if (tag == .peek) {
        try b.push(32);
        try b.seq(&.{ .push0, .push0, .dup4, .extcodecopy });
        return logWords(b, 1, .log1);
    }
    try b.op(.dup1);
    try b.op(switch (tag) {
        .show => .sload,
        .tshow => .tload,
        .balance => .balance,
        .size => .extcodesize,
        else => .extcodehash,
    });
    try logTop(b, .log1);
}

/// Emits the body of a command. The stack holds the cursor before and after.
fn body(b: *Builder, tag: Tag, next: Label) !void {
    switch (tag) {
        .store, .add, .need, .gate, .copy, .chase, .map, .tstore => try storage(b, tag, next),
        .show, .tshow, .balance, .size, .hash, .peek => try look(b, tag),
        .self => {
            try b.op(.selfbalance);
            try logTop(b, .log0);
        },
        .send => {
            try b.seq(&.{ .push0, .push0, .push0, .push0 });
            try argument(b, 5, 2);
            try argument(b, 6, 1);
            try b.seq(&.{ .gas, .call });
            try logTop(b, .log0);
        },
        .call => try callNested(b, .call),
        .delegate => try callNested(b, .delegatecall),
        .static => try callNested(b, .staticcall),
        .create => try createNested(b, .create),
        .create2 => try createNested(b, .create2),
        .fail, .give => {
            try argument(b, 1, 1);
            if (tag == .give) try b.op(.sload);
            try b.seq(&.{ .push0, .mstore });
            try logWords(b, 1, if (tag == .fail) .revert else .@"return");
        },
        .stop => try b.op(.stop),
        .invalid => try b.op(.invalid),
        .destroy => {
            try argument(b, 1, 1);
            try b.op(.selfdestruct);
        },
        .burn => try burn(b),
    }
}

/// The program of the actor.
pub fn program(arena: Allocator) ![]const assembler.Inst {
    var b: Builder = .{ .arena = arena };
    const loop = b.label();
    const next = b.label();
    const end = b.label();
    try b.op(.push0);
    try b.place(loop);
    try b.seq(&.{ .dup1, .calldatasize, .gt, .iszero });
    try b.jumpi(end);
    try b.seq(&.{ .dup1, .calldataload });
    var handlers: [commands.len]Label = undefined;
    for (commands, &handlers) |tag, *handler| {
        handler.* = b.label();
        try b.op(.dup1);
        try b.push(@backingInt(tag));
        try b.op(.eq);
        try b.jumpi(handler.*);
    }
    try b.op(.invalid);
    try b.place(next);
    try b.push(96);
    try b.op(.add);
    try b.jump(loop);
    for (commands, handlers) |tag, handler| {
        try b.place(handler);
        try b.op(.pop);
        try body(&b, tag, next);
        try b.jump(next);
    }
    try b.place(end);
    try b.op(.stop);
    return b.insts.items;
}

/// The code of the actor.
pub fn code(arena: Allocator) ![]const u8 {
    return assembler.assemble(arena, try program(arena));
}

/// Init code that deploys `runtime`.
pub fn deployer(arena: Allocator, runtime: []const u8) ![]u8 {
    var b: Builder = .{ .arena = arena };
    try b.pushWide(runtime.len, 2);
    try b.op(.dup1);
    try b.pushWide(9 + 2, 2);
    try b.seq(&.{ .push0, .codecopy, .push0, .@"return" });
    try b.raw(runtime);
    return b.code();
}

const testing = std.testing;

test "a script encodes three words per command and nested data" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner = [_]Command{ .{ .store = .{ .a = 1, .b = 2 } }, .stop };
    const data = try encode(arena, &.{.{ .call = .{ .to = @splat(7), .script = &inner } }});
    try testing.expectEqual(@as(usize, 3 * 96), data.len);
    try testing.expectEqual(@as(u8, @backingInt(Tag.call)), data[31]);
    try testing.expectEqualSlices(u8, &@as([20]u8, @splat(7)), data[44..64]);
    try testing.expectEqual(@as(u8, 192), data[95]);
    try testing.expectEqual(@as(u8, 2), data[96 + 95]);
    try testing.expectEqualDeep(&inner, (try decode(arena, data)).?[0].call.script);
    try testing.expectEqual(null, try decode(arena, data[0 .. data.len - 1]));
    try testing.expectEqual(null, try decode(arena, &@as([96]u8, @splat(0xff))));
}

test "the actor program assembles below the code size limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runtime = try code(arena);
    try testing.expect(runtime.len > 500 and runtime.len < 2000);
    const init = try deployer(arena, "abc");
    try testing.expectEqualStrings("abc", init[11..]);
}
