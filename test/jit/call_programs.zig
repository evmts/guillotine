//! Programs built from Solidity-style internal calls, for tests of jump
//! resolution: `PUSH ret; SWAP1; PUSH fn; JUMP` calls a function that takes
//! `[ret, value]` and returns with `SWAP1; JUMP`. A function called from two
//! sites returns through a JUMP with two destinations, next to the static
//! jumps of the calls, branches and loops around it.

const std = @import("std");

pub const Builder = struct {
    allocator: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    /// Label to pc; `unbound` until `mark`.
    labels: std.ArrayList(u16) = .empty,
    /// PUSH2 operands to patch with a label's pc.
    refs: std.ArrayList(Ref) = .empty,

    const Ref = struct { at: usize, label: u16 };
    const unbound: u16 = std.math.maxInt(u16);

    pub fn deinit(self: *Builder) void {
        self.code.deinit(self.allocator);
        self.labels.deinit(self.allocator);
        self.refs.deinit(self.allocator);
    }

    pub fn op(self: *Builder, bytes: []const u8) !void {
        try self.code.appendSlice(self.allocator, bytes);
    }

    pub fn label(self: *Builder) !u16 {
        try self.labels.append(self.allocator, unbound);
        return @intCast(self.labels.items.len - 1);
    }

    /// PUSH2 <label>
    pub fn ref(self: *Builder, to: u16) !void {
        try self.op(&.{0x61});
        try self.refs.append(self.allocator, .{ .at = self.code.items.len, .label = to });
        try self.op(&.{ 0, 0 });
    }

    /// JUMPDEST bound to `at`.
    pub fn mark(self: *Builder, at: u16) !void {
        self.labels.items[at] = @intCast(self.code.items.len);
        try self.op(&.{0x5B});
    }

    /// `[value]` to `[function(value)]`.
    pub fn call(self: *Builder, function: u16) !void {
        const back = try self.label();
        try self.ref(back);
        try self.op(&.{0x90});
        try self.ref(function);
        try self.op(&.{0x56});
        try self.mark(back);
    }

    /// Stores the top item and returns it as 32 bytes.
    pub fn returnTop(self: *Builder) !void {
        try self.op(&.{ 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xF3 });
    }

    pub fn pc(self: *const Builder, at: u16) u16 {
        return self.labels.items[at];
    }

    pub fn finish(self: *Builder) ![]const u8 {
        for (self.refs.items) |r| {
            const target = self.labels.items[r.label];
            if (target == unbound) return error.UnboundLabel;
            std.mem.writeInt(u16, self.code.items[r.at..][0..2], target, .big);
        }
        return self.code.items;
    }
};

pub const Fixed = struct {
    /// Return addresses of the calls of `double`: three destinations of one JUMP.
    returns: [3]u16,
    /// Reached by a static JUMPI only.
    skip: u16,
    double: u16,
    add3: u16,
};

/// result = add3(double(double(x))) when calldata word 1 is not zero, else
/// add3(double(x)), where add3(v) = double(v) + 3 and x is calldata word 0.
/// With `open_entry`, the program first jumps to calldata word 2, which
/// makes every JUMPDEST a dynamic destination.
pub fn fixed(b: *Builder, open_entry: bool) !Fixed {
    const double = try b.label();
    const add3 = try b.label();
    const skip = try b.label();
    const start = try b.label();
    if (open_entry) {
        try b.op(&.{ 0x60, 64, 0x35, 0x56 });
        try b.mark(start);
    }
    try b.op(&.{ 0x60, 0, 0x35 });
    try b.call(double);
    const first = b.labels.items.len - 1;
    try b.op(&.{ 0x60, 32, 0x35, 0x15 });
    try b.ref(skip);
    try b.op(&.{0x57});
    try b.call(double);
    const second = b.labels.items.len - 1;
    try b.mark(skip);
    try b.call(add3);
    try b.returnTop();
    try b.mark(double);
    try b.op(&.{ 0x80, 0x01, 0x90, 0x56 });
    try b.mark(add3);
    try b.call(double);
    const third = b.labels.items.len - 1;
    try b.op(&.{ 0x60, 3, 0x01, 0x90, 0x56 });
    return .{
        .returns = .{ b.pc(@intCast(first)), b.pc(@intCast(second)), b.pc(@intCast(third)) },
        .skip = b.pc(skip),
        .double = b.pc(double),
        .add3 = b.pc(add3),
    };
}

pub const Random = struct {
    builder: *Builder,
    random: std.Random,
    functions: [5]u16 = undefined,

    /// A program of five functions and a main body. Function `i` calls only
    /// functions after it, so every program terminates.
    pub fn build(self: *Random) !void {
        const b = self.builder;
        for (&self.functions) |*function| function.* = try b.label();
        for (0..self.random.uintLessThan(u8, 4)) |_| try b.op(&.{ 0x60, self.random.int(u8) });
        try b.op(&.{ 0x60, 0, 0x35 });
        try self.body(0);
        try b.returnTop();
        for (self.functions, 0..) |function, index| {
            try b.mark(function);
            try self.body(index + 1);
            try b.op(&.{ 0x90, 0x56 });
        }
    }

    /// Statements that keep `[..., value]` on top. Calls go to `functions[first..]`.
    fn body(self: *Random, first: usize) !void {
        for (0..2 + self.random.uintLessThan(u8, 5)) |_| try self.statement(first);
    }

    fn callSome(self: *Random, first: usize) !void {
        if (first >= self.functions.len) return self.builder.op(&.{ 0x60, 7, 0x18 });
        const pick = first + self.random.uintLessThan(usize, self.functions.len - first);
        try self.builder.call(self.functions[pick]);
    }

    fn statement(self: *Random, first: usize) !void {
        const b = self.builder;
        const constant = self.random.int(u8);
        const roll = self.random.uintLessThan(u8, 64);
        if (roll == 63) return self.buried(first);
        switch (roll % 15) {
            0, 1 => try b.op(&.{ 0x60, constant, 0x01 }),
            2 => try b.op(&.{ 0x60, constant | 1, 0x02 }),
            3, 4, 5, 6 => try self.callSome(first),
            7, 8 => {
                // if (value & mask == 0) value ^= constant
                const after = try b.label();
                try b.op(&.{ 0x80, 0x60, @as(u8, 1) << self.random.int(u3), 0x16 });
                try b.ref(after);
                try b.op(&.{ 0x57, 0x60, constant, 0x18 });
                try b.mark(after);
            },
            9 => try b.op(&.{0x5B}),
            10, 11 => {
                // A caller frame of another height around the call.
                try b.op(&.{ 0x60, constant, 0x90 });
                try self.callSome(first);
                try b.op(&.{ 0x90, 0x50 });
            },
            12, 13 => try self.loop(first, constant),
            else => try self.branchCall(first),
        }
    }

    /// `[value]` to `[value, n]`, then n rounds of a call or an add.
    fn loop(self: *Random, first: usize, constant: u8) !void {
        const b = self.builder;
        const top = try b.label();
        try b.op(&.{ 0x60, 1 + self.random.uintLessThan(u8, 3) });
        try b.mark(top);
        try b.op(&.{0x90});
        if (self.random.boolean()) try self.callSome(first) else try b.op(&.{ 0x60, constant, 0x01 });
        try b.op(&.{ 0x90, 0x60, 1, 0x90, 0x03, 0x80 });
        try b.ref(top);
        try b.op(&.{ 0x57, 0x50 });
    }

    /// Calls in both arms of a branch on calldata word 1, merged by a static jump.
    fn branchCall(self: *Random, first: usize) !void {
        const b = self.builder;
        const other = try b.label();
        const join = try b.label();
        try b.op(&.{ 0x60, 32, 0x35 });
        try b.ref(other);
        try b.op(&.{0x57});
        try self.callSome(first);
        try b.ref(join);
        try b.op(&.{0x56});
        try b.mark(other);
        try self.callSome(first);
        try b.mark(join);
    }

    /// More items between the value and everything below it, across a call,
    /// than any scan tracks: the caller's own return address becomes unknown.
    fn buried(self: *Random, first: usize) !void {
        const b = self.builder;
        for (0..buried_items) |_| try b.op(&.{ 0x60, 1, 0x90 });
        try self.callSome(first);
        for (0..buried_items) |_| try b.op(&.{ 0x90, 0x50 });
    }

    const buried_items = 200;
};

pub const Mode = enum { static, mixed, any };

/// How `analysis` (the JIT's `analysis.zig`) resolves the jumps of `code` with `call_scan`.
pub fn modeOf(
    comptime analysis: type,
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const analysis.KindTable,
) !Mode {
    var an: analysis.Analysis = .{ .call_scan = true };
    defer an.deinit(allocator);
    if (!try analysis.analyze(allocator, code, kinds, &an)) return error.NotAnalyzed;
    if (!an.has_dynamic_jump) return .static;
    return if (an.resolved_jumps.count() > 0) .mixed else .any;
}
