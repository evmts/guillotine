//! Programs as instruction lists with labels. Removing an instruction and assembling again keeps
//! all jump targets correct, which is what the shrinker needs.
const std = @import("std");
const ops = @import("fuzz_ops.zig");

const Op = ops.Op;
const Allocator = std.mem.Allocator;

/// A number of a label inside one program.
pub const Label = u16;

/// One instruction, or bytes that are not meant to be instructions.
pub const Inst = union(enum) {
    op: Op,
    push: Push,
    /// JUMPDEST at which a label is placed.
    label: Label,
    /// PUSH2 of the offset of a label.
    target: Label,
    raw: []const u8,

    /// Bytes of code.
    pub fn size(self: Inst) usize {
        return switch (self) {
            .op, .label => 1,
            .push => |push| 1 + @as(usize, push.width),
            .target => 3,
            .raw => |bytes| bytes.len,
        };
    }

    /// Stack effect; null when it is not known.
    pub fn effect(self: Inst) ?ops.Effect {
        return switch (self) {
            .op => |op| op.effect(),
            .push, .target => .{ .pops = 0, .pushes = 1 },
            .label => .{ .pops = 0, .pushes = 0 },
            .raw => null,
        };
    }
};

/// PUSH0..PUSH32. The value must fit in `width` bytes.
pub const Push = struct { width: u8, value: u256 };

pub const Error = error{ UnknownLabel, CodeTooLarge, OutOfMemory };

/// Largest program whose labels fit in PUSH2.
pub const max_code = 0xffff;

/// Bytes needed for a value, 0 for zero.
pub fn widthOf(value: u256) u8 {
    return @intCast((256 - @as(u16, @clz(value)) + 7) / 8);
}

/// Translates a program to code.
pub fn assemble(arena: Allocator, insts: []const Inst) Error![]u8 {
    var offsets: std.AutoHashMapUnmanaged(Label, u16) = .empty;
    var size: usize = 0;
    for (insts) |inst| {
        if (size > max_code) return error.CodeTooLarge;
        if (inst == .label) try offsets.put(arena, inst.label, @intCast(size));
        size += inst.size();
    }
    const out = try arena.alloc(u8, size);
    var at: usize = 0;
    for (insts) |inst| {
        const place = out[at..][0..inst.size()];
        at += place.len;
        switch (inst) {
            .op => |op| place[0] = op.code(),
            .label => place[0] = Op.jumpdest.code(),
            .push => |push| {
                var word: [32]u8 = undefined;
                std.mem.writeInt(u256, &word, push.value, .big);
                place[0] = Op.push0.code() + push.width;
                @memcpy(place[1..], word[32 - @as(usize, push.width) ..]);
            },
            .target => |label| {
                const offset = offsets.get(label) orelse return error.UnknownLabel;
                place[0] = Op.push2.code();
                std.mem.writeInt(u16, place[1..3], offset, .big);
            },
            .raw => |bytes| @memcpy(place, bytes),
        }
    }
    return out;
}

/// Writes the program one basic block per line.
pub fn disassemble(w: *std.Io.Writer, code: []const u8) std.Io.Writer.Error!void {
    var pc: usize = 0;
    var fresh = true;
    while (pc < code.len) {
        const op = Op.from(code[pc]);
        if (op == .jumpdest and !fresh) try w.writeAll("\n");
        if (fresh or op == .jumpdest) try w.print("{x:0>4}:", .{pc});
        fresh = false;
        try w.print(" {f}", .{op});
        const immediate = op.immediate();
        const end = @min(pc + 1 + immediate, code.len);
        if (immediate > 0) try w.print(" 0x{x}", .{code[pc + 1 .. end]});
        if (end < pc + 1 + immediate) try w.writeAll(" (cut)");
        pc = end;
        if ((op.ends() or op == .jumpi) and pc < code.len) {
            try w.writeAll("\n");
            fresh = true;
        }
    }
}

/// Appends instructions to a program.
pub const Builder = struct {
    arena: Allocator,
    insts: std.ArrayList(Inst) = .empty,
    labels: Label = 0,

    pub fn inst(self: *Builder, item: Inst) !void {
        try self.insts.append(self.arena, item);
    }

    pub fn op(self: *Builder, item: Op) !void {
        try self.inst(.{ .op = item });
    }

    /// Several plain opcodes.
    pub fn seq(self: *Builder, items: []const Op) !void {
        for (items) |item| try self.op(item);
    }

    /// PUSH with the smallest width that holds the value.
    pub fn push(self: *Builder, value: u256) !void {
        try self.pushWide(value, widthOf(value));
    }

    /// PUSH with a given width, which grows when the value does not fit.
    pub fn pushWide(self: *Builder, value: u256, width: u8) !void {
        try self.inst(.{ .push = .{ .width = @max(width, widthOf(value)), .value = value } });
    }

    /// A label that is not placed yet.
    pub fn label(self: *Builder) Label {
        self.labels += 1;
        return self.labels - 1;
    }

    /// Places a label here with a JUMPDEST.
    pub fn place(self: *Builder, at: Label) !void {
        try self.inst(.{ .label = at });
    }

    /// Pushes the offset of a label.
    pub fn target(self: *Builder, at: Label) !void {
        try self.inst(.{ .target = at });
    }

    pub fn jump(self: *Builder, at: Label) !void {
        try self.target(at);
        try self.op(.jump);
    }

    pub fn jumpi(self: *Builder, at: Label) !void {
        try self.target(at);
        try self.op(.jumpi);
    }

    pub fn raw(self: *Builder, bytes: []const u8) !void {
        try self.inst(.{ .raw = try self.arena.dupe(u8, bytes) });
    }

    /// The code of the program.
    pub fn code(self: *Builder) ![]u8 {
        return assemble(self.arena, self.insts.items);
    }
};

const testing = std.testing;

test "labels, widths and raw bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .{ .arena = arena_state.allocator() };
    const loop = b.label();
    const end = b.label();
    try b.push(0);
    try b.place(loop);
    try b.pushWide(1, 2);
    try b.op(.add);
    try b.jumpi(end);
    try b.jump(loop);
    try b.place(end);
    try b.push(0x1ff);
    try b.raw(&.{ 0x7f, 1 });
    const want = [_]u8{ 0x5f, 0x5b, 0x61, 0, 1, 1, 0x61, 0, 14, 0x57, 0x61, 0, 1, 0x56, 0x5b, 0x61, 1, 0xff, 0x7f, 1 };
    try testing.expectEqualSlices(u8, &want, try b.code());
    try testing.expectEqual(@as(u8, 32), widthOf(std.math.maxInt(u256)));
    try b.target(77);
    try testing.expectError(error.UnknownLabel, b.code());
}

test "disassembly starts a line at every block and marks cut data" {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try disassemble(&w, &.{ 0x60, 5, 0x57, 0x5f, 0x50, 0x5b, 0x00, 0x61, 9 });
    const want = "0000: PUSH1 0x05 JUMPI\n0003: PUSH0 POP\n0005: JUMPDEST STOP\n0007: PUSH2 0x09 (cut)";
    try testing.expectEqualStrings(want, w.buffered());
}
