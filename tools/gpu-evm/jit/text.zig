//! Operands and pure expressions as Metal source.
const std = @import("std");
const ir = @import("ir.zig");
const program = @import("program.zig");
const ranges = @import("range.zig");

const Id = ir.Id;
const Writer = std.Io.Writer;
pub const Error = Writer.Error;

/// Type of a variable: bool, uint, ulong or U256.
pub const Kind = enum(u8) {
    bit,
    word,
    long,
    wide,

    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .bit => "bool",
            .word => "uint",
            .long => "ulong",
            .wide => "U256",
        };
    }

    fn of(range: ranges.Range) Kind {
        const n = range.bits();
        return if (n <= 1) .bit else if (n <= 32) .word else if (n <= 64) .long else .wide;
    }

    fn max(a: Kind, b: Kind) Kind {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }
};

/// Chooses the type of every node.
pub fn kinds(arena: std.mem.Allocator, v: *const ir.Values) ![]Kind {
    const out = try arena.alloc(Kind, v.nodes.items.len);
    for (v.nodes.items, out) |n, *kind| {
        const narrow = Kind.of(n.range);
        kind.* = switch (n.tag) {
            .param => narrow,
            .lt, .slt, .eq, .iszero, .carry, .fits, .back, .called => .bit,
            .reload => out[n.imm],
            .@"and", .@"or", .xor => if (out[n.a] == .bit and out[n.b] == .bit) .bit else Kind.max(narrow, .word),
            else => Kind.max(narrow, .word),
        };
    }
    return out;
}

pub const Text = struct {
    out: *Writer,
    p: *const program.Program,
    kinds: []const Kind,
    /// Word offset of every reloaded value among the saved ones.
    saved: []const u32 = &.{},

    pub fn print(self: *const Text, comptime format: []const u8, args: anytype) Error!void {
        return self.out.print(format, args);
    }

    pub fn literal(self: *const Text, value: u256, want: Kind) Error!void {
        switch (want) {
            .bit => try self.print("{}", .{value != 0}),
            .word => try self.print("{d}u", .{@as(u32, @truncate(value))}),
            .long => try self.print("{d}ul", .{@as(u64, @truncate(value))}),
            .wide => {
                try self.print("U256{{{{", .{});
                for (0..8) |i| {
                    const limb: u32 = @truncate(value >> @intCast(32 * i));
                    try self.print("{s}0x{x}u", .{ if (i == 0) "" else ",", limb });
                }
                try self.print("}}}}", .{});
            },
        }
    }

    const Cast = struct { before: []const u8 = "", after: []const u8 = "" };

    /// Text around a value of type `have` that makes it a value of type `want`. Narrowing keeps the
    /// low bits.
    fn cast(have: Kind, want: Kind) Cast {
        if (have == want) return .{};
        return switch (want) {
            .bit => switch (have) {
                .word => .{ .before = "(", .after = " != 0u)" },
                .long => .{ .before = "(", .after = " != 0ul)" },
                else => .{ .before = "!u256_is_zero(", .after = ")" },
            },
            .word => if (have == .wide) .{ .after = ".l[0]" } else .{ .before = "uint(", .after = ")" },
            .long => if (have == .wide) .{ .before = "j_long(", .after = ")" } else .{ .before = "ulong(", .after = ")" },
            .wide => switch (have) {
                .bit => .{ .before = "u256_u32(uint(", .after = "))" },
                .word => .{ .before = "u256_u32(", .after = ")" },
                else => .{ .before = "u256_u64(", .after = ")" },
            },
        };
    }

    pub fn use(self: *const Text, id: Id, want: Kind) Error!void {
        const n = self.p.values.node(id);
        if (n.tag == .constant) return self.literal(self.p.values.consts.items[n.imm], want);
        const c = cast(self.kinds[id], want);
        try self.print("{s}v{d}{s}", .{ c.before, id, c.after });
    }

    /// A uint, 0xffffffff for every value that does not fit.
    pub fn sat(self: *const Text, id: Id) Error!void {
        const n = self.p.values.node(id);
        if (n.tag == .constant) {
            const value = self.p.values.consts.items[n.imm];
            return self.print("{d}u", .{@as(u32, @intCast(@min(value, 0xffff_ffff)))});
        }
        switch (self.kinds[id]) {
            .bit, .word => try self.use(id, .word),
            .long => try self.print("uint(min(v{d}, 0xfffffffful))", .{id}),
            .wide => try self.print("u256_sat32(v{d})", .{id}),
        }
    }

    fn known(self: *const Text, id: Id) ?u256 {
        const n = self.p.values.node(id);
        return if (n.tag == .constant) self.p.values.consts.items[n.imm] else null;
    }

    fn call2(self: *const Text, name: []const u8, a: Id, b: Id, kind: Kind) Error!void {
        try self.print("{s}(", .{name});
        try self.use(a, kind);
        try self.print(", ", .{});
        try self.use(b, kind);
        try self.print(")", .{});
    }

    fn infix(self: *const Text, sign: []const u8, a: Id, b: Id, kind: Kind) Error!void {
        try self.print("(", .{});
        try self.use(a, kind);
        try self.print(" {s} ", .{sign});
        try self.use(b, kind);
        try self.print(")", .{});
    }

    /// The type in which the expression of a node is computed.
    fn natural(self: *const Text, id: Id) Kind {
        const n = self.p.values.node(id);
        const want = self.kinds[id];
        return switch (n.tag) {
            .add, .sub, .mul, .@"and", .@"or", .xor => want,
            .div, .mod => Kind.max(.word, Kind.max(self.kindOf(n.a), self.kindOf(n.b))),
            .lt, .slt, .eq, .iszero, .carry, .fits, .back => .bit,
            .shl => if (self.known(n.a) != null) want else .wide,
            .shr => blk: {
                if (self.known(n.a) == null) break :blk .wide;
                const b = Kind.max(.word, self.kindOf(n.b));
                break :blk if (b == .wide) want else b;
            },
            .byte, .clz, .calldatasize, .returndatasize, .gas, .slot, .codesize => .word,
            .called => .bit,
            .reload => want,
            .timestamp, .number, .gaslimit, .chainid => .long,
            .grow => .word,
            else => .wide,
        };
    }

    fn kindOf(self: *const Text, id: Id) Kind {
        return if (self.known(id)) |value| Kind.of(.one(value)) else self.kinds[id];
    }

    /// Prints the expression of a node that yields a value, in the type of the node.
    pub fn expression(self: *const Text, id: Id) Error!void {
        const kind = self.natural(id);
        const c = cast(kind, self.kinds[id]);
        try self.print("{s}", .{c.before});
        const n = self.p.values.node(id);
        switch (n.tag) {
            .add => if (kind == .wide) try self.call2("u256_add", n.a, n.b, .wide) else try self.infix("+", n.a, n.b, kind),
            .sub => if (kind == .wide) try self.call2("u256_sub", n.a, n.b, .wide) else try self.infix("-", n.a, n.b, kind),
            .mul => try self.product(n, kind),
            .@"and" => try self.logic(n, kind, "u256_and", "&"),
            .@"or" => try self.logic(n, kind, "u256_or", "|"),
            .xor => try self.logic(n, kind, "u256_xor", if (kind == .bit) "!=" else "^"),
            .div => try self.quotient(n, kind, "j_div", "/"),
            .mod => try self.quotient(n, kind, "j_mod", "%"),
            .lt, .eq, .iszero => try self.comparison(n),
            .shl, .shr => try self.shift(n, kind),
            else => try self.other(id, n),
        }
        try self.print("{s}", .{c.after});
    }

    fn logic(self: *const Text, n: ir.Node, kind: Kind, wide: []const u8, sign: []const u8) Error!void {
        if (kind == .wide) return self.call2(wide, n.a, n.b, .wide);
        try self.infix(sign, n.a, n.b, kind);
    }

    fn limbs(self: *const Text, id: Id) u16 {
        const v = self.p.values;
        const r = if (self.known(id)) |value| ranges.Range.one(value) else v.node(id).range;
        return @max((r.bits() + 31) / 32, 1);
    }

    fn product(self: *const Text, n: ir.Node, kind: Kind) Error!void {
        if (kind != .wide) return self.infix("*", n.a, n.b, kind);
        try self.print("j_mul<{d}, {d}>(", .{ self.limbs(n.a), self.limbs(n.b) });
        try self.use(n.a, .wide);
        try self.print(", ", .{});
        try self.use(n.b, .wide);
        try self.print(")", .{});
    }

    fn quotient(self: *const Text, n: ir.Node, kind: Kind, name: []const u8, sign: []const u8) Error!void {
        const divisor = self.p.values.node(n.b);
        if (kind == .wide) return self.call2(name, n.a, n.b, .wide);
        if (divisor.range.min > 0) return self.infix(sign, n.a, n.b, kind);
        try self.print("{s}_{s}(", .{ name, kind.name() });
        try self.use(n.a, kind);
        try self.print(", ", .{});
        try self.use(n.b, kind);
        try self.print(")", .{});
    }

    fn comparison(self: *const Text, n: ir.Node) Error!void {
        if (n.tag == .iszero) {
            const kind = self.kinds[n.a];
            if (kind == .wide) {
                try self.print("u256_is_zero(", .{});
                try self.use(n.a, kind);
                return self.print(")", .{});
            }
            try self.print("!", .{});
            return self.use(n.a, .bit);
        }
        const kind = Kind.max(.word, Kind.max(self.kindOf(n.a), self.kindOf(n.b)));
        const equal = n.tag == .eq;
        if (kind == .wide) return self.call2(if (equal) "u256_eq" else "u256_lt", n.a, n.b, .wide);
        try self.infix(if (equal) "==" else "<", n.a, n.b, kind);
    }

    fn shift(self: *const Text, n: ir.Node, kind: Kind) Error!void {
        const left = n.tag == .shl;
        const s = self.known(n.a) orelse {
            try self.print("{s}(", .{if (left) "j_shl_by" else "j_shr_by"});
            try self.sat(n.a);
            try self.print(", ", .{});
            try self.use(n.b, .wide);
            return self.print(")", .{});
        };
        const wide = if (left) kind == .wide else self.kindOf(n.b) == .wide;
        if (wide) {
            const name = if (left) "j_shl" else switch (kind) {
                .bit, .word => "j_bits32",
                .long => "j_bits64",
                .wide => "j_shr",
            };
            try self.print("{s}<{d}>(", .{ name, s });
            try self.use(n.b, .wide);
            return self.print(")", .{});
        }
        const width: u256 = if (kind == .long) 64 else 32;
        if (s >= width) return self.literal(0, kind);
        try self.print("(", .{});
        try self.use(n.b, kind);
        try self.print(" {s} {d}u)", .{ if (left) "<<" else ">>", s });
    }

    fn call(self: *const Text, name: []const u8, ids: []const Id) Error!void {
        try self.print("{s}(", .{name});
        for (ids, 0..) |id, i| {
            if (i > 0) try self.print(", ", .{});
            try self.use(id, .wide);
        }
        try self.print(")", .{});
    }

    fn other(self: *const Text, id: Id, n: ir.Node) Error!void {
        switch (n.tag) {
            .sdiv => try self.call("j_sdiv", &.{ n.a, n.b }),
            .smod => try self.call("j_smod", &.{ n.a, n.b }),
            .addmod => try self.call("j_addmod", &.{ n.a, n.b, n.c }),
            .mulmod => try self.call("j_mulmod", &.{ n.a, n.b, n.c }),
            .exp => try self.call("j_exp", &.{ n.a, n.b }),
            .signextend => try self.call("u256_signextend", &.{ n.a, n.b }),
            .slt => try self.call("u256_slt", &.{ n.a, n.b }),
            .not => try self.call("u256_not", &.{n.a}),
            .sar => try self.call("u256_sar", &.{ n.a, n.b }),
            .clz => try self.call("u256_lead", &.{n.a}),
            .carry => try self.call("j_carry", &.{ n.a, n.b }),
            .fits => try self.call("j_fits", &.{ n.a, n.b }),
            .back => try self.call("j_back", &.{ n.a, n.b }),
            .byte => {
                try self.print("j_byte(", .{});
                try self.sat(n.a);
                try self.print(", ", .{});
                try self.use(n.b, .wide);
                try self.print(")", .{});
            },
            .hash => try self.call(if (n.count == 1) "j_hash1" else "j_hash2", self.p.values.list(id)),
            else => try self.machine(id, n),
        }
    }

    fn reload(self: *const Text, id: Id) Error!void {
        const at = self.saved[id];
        std.debug.assert(at != std.math.maxInt(u32));
        switch (self.kinds[id]) {
            .bit => try self.print("(j_saved_word(st, sp + {d}u) != 0u)", .{at}),
            .word => try self.print("j_saved_word(st, sp + {d}u)", .{at}),
            .long => try self.print("j_saved_long(st, sp + {d}u)", .{at}),
            .wide => try self.print("space_load(st, sp + {d}u)", .{at}),
        }
    }

    /// Saves a value for the block behind a call.
    pub fn save(self: *const Text, id: Id, source: Id) Error!void {
        const at = self.saved[id];
        std.debug.assert(at != std.math.maxInt(u32));
        const kind = self.kinds[id];
        const want: Kind = if (kind == .bit) .word else kind;
        const name = switch (want) {
            .word, .bit => "j_save_word",
            .long => "j_save_long",
            .wide => "space_store",
        };
        try self.print("{s}(st, sp + {d}u, ", .{ name, at });
        try self.use(source, want);
        try self.print(");\n", .{});
    }

    /// Values that come from the frame, the block or the state.
    fn machine(self: *const Text, id: Id, n: ir.Node) Error!void {
        const plain: ?[]const u8 = switch (n.tag) {
            .address => "u256_addr(f.address)",
            .origin => "u256_addr(L.g->txs[L.tx].from)",
            .caller => "u256_addr(f.caller)",
            .callvalue => "f.value",
            .calldatasize => "f.data_len",
            .gasprice => "tx_price(L)",
            .coinbase => "u256_addr(L.p->coinbase)",
            .timestamp => "j_pair(L.p->timestamp)",
            .number => "j_pair(L.p->number)",
            .prevrandao => "L.p->prevrandao",
            .gaslimit => "j_pair(L.p->block_gas)",
            .chainid => "j_pair(L.p->chain_id)",
            .basefee => "j_quad(L.p->base_fee)",
            .blobbasefee => "j_quad(L.p->blob_fee)",
            .returndatasize => "f.ret_len",
            .called => "(f.ok != 0u)",
            .gas => "uint(gas)",
            .selfbalance => "acct_balance(L, f.self)",
            else => null,
        };
        if (plain) |text| return self.out.writeAll(text);
        switch (n.tag) {
            .blockhash => try self.wrapped("j_blockhash(L, ", n.a, ")"),
            .calldata => {
                try self.print("j_calldata(L, f, ", .{});
                try self.sat(n.a);
                try self.print(")", .{});
            },
            .returned => try self.print("j_returned(L, f, {d}u)", .{n.imm}),
            .returned_over => {
                try self.print("j_returned_over(L, f, {d}u, ", .{n.imm});
                try self.use(n.a, .wide);
                try self.print(")", .{});
            },
            .reload => try self.reload(id),
            .sload => {
                try self.print("slot_value(L, ", .{});
                try self.use(n.a, .word);
                try self.print(")", .{});
            },
            .tload => try self.wrapped("j_tload(L, f.self, ", n.a, ")"),
            .balance => try self.wrapped("j_balance(L, gas, ", n.a, ")"),
            .codesize => try self.wrapped("j_codesize(L, gas, ", n.a, ")"),
            .codehash => try self.wrapped("j_codehash(L, gas, ", n.a, ")"),
            .slot => {
                try self.print("j_slot(L, gas, {d}, ", .{n.imm});
                try self.use(n.a, .wide);
                try self.print(", f.self)", .{});
            },
            .mload => {
                try self.print("mem_read(m, base + ", .{});
                try self.sat(n.a);
                try self.print(")", .{});
            },
            .hash_memory => {
                try self.print("mem_keccak(m, base + ", .{});
                try self.sat(n.a);
                try self.print(", ", .{});
                try self.sat(n.b);
                try self.print(")", .{});
            },
            else => return error.WriteFailed,
        }
    }

    fn wrapped(self: *const Text, before: []const u8, id: Id, after: []const u8) Error!void {
        try self.out.writeAll(before);
        try self.use(id, .wide);
        try self.out.writeAll(after);
    }
};
