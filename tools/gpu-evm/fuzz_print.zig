//! Writes a plan as Zig source, so that a reproduction can be pasted into a test.
const std = @import("std");
const types = @import("types.zig");
const assembler = @import("fuzz_asm.zig");
const actor = @import("fuzz_actor.zig");
const cases = @import("fuzz_case.zig");

const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

/// Writes `const NAME: gpu.fuzz.case.Plan = ...;`. The text needs `const hex = gpu.fuzz.case.hex;`.
/// Comments show the code as instructions and scripts of the actor contract as commands.
pub fn print(w: *Writer, arena: Allocator, name: []const u8, plan: cases.Plan) !void {
    try w.print("const {s}: gpu.fuzz.case.Plan = .{{\n", .{name});
    if (plan.fork != .osaka) try w.print("    .fork = .{t},\n", .{plan.fork});
    try printBlock(w, plan.block);
    try w.writeAll("    .accounts = &.{\n");
    for (plan.accounts) |*account| try printAccount(w, account);
    try w.writeAll("    },\n    .batches = &.{\n");
    for (plan.batches) |batch| {
        try w.writeAll("        &.{\n");
        for (batch) |*tx| try printTransaction(w, arena, tx);
        try w.writeAll("        },\n");
    }
    try w.writeAll("    },\n};\n");
}

fn number(w: *Writer, value: u256) Writer.Error!void {
    if (value < 1_000_000_000_000) return w.print("{d}", .{value});
    try w.print("0x{x}", .{value});
}

/// Writes `.name = value, ` unless the value is zero.
fn field(w: *Writer, name: []const u8, value: u256) Writer.Error!void {
    if (value == 0) return;
    try w.print(".{s} = ", .{name});
    try number(w, value);
    try w.writeAll(", ");
}

fn printBlock(w: *Writer, block: types.Block) Writer.Error!void {
    const plain: types.Block = .{};
    try w.writeAll("    .block = .{");
    if (!std.mem.eql(u8, &block.coinbase, &plain.coinbase)) {
        try w.print("\n        .coinbase = hex(\"{x}\").*,", .{&block.coinbase});
    }
    inline for (.{ "number", "timestamp", "gas_limit", "base_fee", "blob_base_fee", "prevrandao", "chain_id" }) |name| {
        if (@field(block, name) != @field(plain, name)) {
            try w.print("\n        .{s} = ", .{name});
            try number(w, @field(block, name));
            try w.writeAll(",");
        }
    }
    if (block.hashes.len > 0) {
        try w.writeAll("\n        .hashes = &.{");
        for (block.hashes) |hash| try w.print("\n            hex(\"{x}\").*,", .{&hash});
        try w.writeAll("\n        },");
    }
    try w.writeAll("\n    },\n");
}

fn printAccount(w: *Writer, account: *const types.Account) Writer.Error!void {
    try w.print("        .{{ .address = hex(\"{x}\").*, ", .{&account.address});
    try field(w, "nonce", account.nonce);
    try field(w, "balance", account.balance);
    if (account.code.len > 0) {
        try w.print(".code = hex(\"{x}\"), ", .{account.code});
    }
    if (account.storage.len > 0) {
        try w.writeAll(".storage = &.{\n");
        for (account.storage) |slot| {
            try w.writeAll("            .{ .key = ");
            try number(w, slot.key);
            try w.writeAll(", .value = ");
            try number(w, slot.value);
            try w.writeAll(" },\n");
        }
        try w.writeAll("        } ");
    }
    try w.writeAll("},\n");
    if (account.code.len > 0) try comment(w, account.code);
}

/// The instructions of the code as comment lines.
fn comment(w: *Writer, code: []const u8) Writer.Error!void {
    if (code.len > 1024) return w.writeAll("        // More than 1024 bytes of code.\n");
    var buffer: [256]u8 = undefined;
    var lines: Prefix = .{ .out = w, .interface = .{ .vtable = &.{ .drain = Prefix.drain }, .buffer = &buffer } };
    try assembler.disassemble(&lines.interface, code);
    try lines.interface.flush();
    try w.writeAll("\n");
}

/// A writer that puts a comment mark before every line.
const Prefix = struct {
    out: *Writer,
    fresh: bool = true,
    interface: Writer,

    fn drain(io_w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Prefix = @fieldParentPtr("interface", io_w);
        try self.put(io_w.buffered());
        io_w.end = 0;
        var n: usize = 0;
        for (data, 0..) |part, i| {
            const times = if (i + 1 == data.len) splat else 1;
            for (0..times) |_| try self.put(part);
            n += part.len * times;
        }
        return n;
    }

    fn put(self: *Prefix, text: []const u8) Writer.Error!void {
        for (text) |c| {
            if (self.fresh) try self.out.writeAll("        // ");
            self.fresh = c == '\n';
            try self.out.writeByte(c);
        }
    }
};

fn printTransaction(w: *Writer, arena: Allocator, tx: *const types.Transaction) !void {
    try w.writeAll("            .{ ");
    if (tx.kind != .legacy) try w.print(".kind = .{t}, ", .{tx.kind});
    try w.print(".from = hex(\"{x}\").*, ", .{&tx.from});
    if (tx.to) |to| try w.print(".to = hex(\"{x}\").*, ", .{&to}) else try w.writeAll(".to = null, ");
    try w.print(".gas_limit = {d}, ", .{tx.gas_limit});
    try field(w, "nonce", tx.nonce);
    try field(w, "value", tx.value);
    try field(w, "max_fee", tx.max_fee);
    try field(w, "priority_fee", tx.priority_fee);
    if (tx.access_list.len > 0) {
        try w.writeAll(".access_list = &.{\n");
        for (tx.access_list) |entry| {
            try w.print("                .{{ .address = hex(\"{x}\").*, .keys = &.{{", .{&entry.address});
            for (entry.keys) |key| {
                try w.writeAll(" ");
                try number(w, key);
                try w.writeAll(",");
            }
            try w.writeAll(" } },\n");
        }
        try w.writeAll("            }, ");
    }
    if (tx.data.len > 0) try w.print(".data = hex(\"{x}\"), ", .{tx.data});
    try w.writeAll("},\n");
    const script = (try actor.decode(arena, tx.data)) orelse return;
    try printScript(w, script, 12);
}

fn printScript(w: *Writer, script: []const actor.Command, indent: usize) Writer.Error!void {
    for (script) |command| {
        try w.splatByteAll(' ', indent);
        try w.print("// {t}", .{command});
        switch (command) {
            .store, .add, .need, .gate, .copy, .chase, .map, .tstore => |pair| {
                try w.print(" 0x{x} 0x{x}\n", .{ pair.a, pair.b });
            },
            .show, .tshow, .fail, .give, .burn => |a| try w.print(" 0x{x}\n", .{a}),
            .balance, .size, .hash, .peek, .destroy => |address| try w.print(" 0x{x}\n", .{&address}),
            .send => |send| try w.print(" 0x{x} {d}\n", .{ &send.to, send.value }),
            .self, .stop, .invalid => try w.writeAll("\n"),
            .call, .delegate, .static => |target| {
                try w.print(" 0x{x}\n", .{&target.to});
                try printScript(w, target.script, indent + 2);
            },
            .create, .create2 => |child| try w.print(" 0x{x} init {d} bytes\n", .{ child.word, child.init.len }),
        }
    }
}

test "a plan prints as test data" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plan: cases.Plan = .{
        .block = .{ .base_fee = 7 },
        .accounts = &.{.{ .address = @splat(1), .balance = 9, .code = &.{ 0x60, 1, 0x57, 0x5b, 0 }, .storage = &.{
            .{ .key = 1, .value = 2 },
        } }},
        .batches = &.{&.{.{
            .from = @splat(2),
            .to = @splat(1),
            .gas_limit = 50_000,
            .data = try actor.encode(arena, &.{.{ .show = 3 }}),
        }}},
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    try print(&out.writer, arena, "sample", plan);
    const text = out.written();
    const one = "01" ++ "01" ++ "01" ++ "01" ++ "01";
    for ([_][]const u8{
        "const sample: gpu.fuzz.case.Plan = .{\n    .block = .{\n        .base_fee = 7,\n    },\n",
        "        .{ .address = hex(\"" ++ one ++ one ++ one ++ one ++ "\").*, .balance = 9, ",
        ".code = hex(\"6001575b00\"), ",
        "            .{ .key = 1, .value = 2 },\n        } },\n",
        "        // 0000: PUSH1 0x01 JUMPI\n        // 0003: JUMPDEST STOP\n",
        ".gas_limit = 50000, .data = hex(\"",
        "\"), },\n            // show 0x3\n        },\n    },\n};\n",
    }) |part| {
        if (std.mem.indexOf(u8, text, part) == null) return std.testing.expectEqualStrings(part, text);
    }
}
