//! Statements: values with a name, effects and exits.
const std = @import("std");
const ir = @import("ir.zig");
const text = @import("text.zig");
const calls = @import("calls.zig");

const Id = ir.Id;
const Text = text.Text;
const Error = text.Error;

/// Prints the statement of a live node. `hoisted` means that its variable is already declared.
pub fn statement(t: *const Text, id: Id, hoisted: bool) Error!void {
    const n = t.p.values.node(id);
    switch (n.tag) {
        .charge => return charge(t, n.imm),
        .hash => if (n.count > 2 or n.count == 0 or n.imm % 32 != 0) return longHash(t, id, hoisted),
        .grow => {
            try name(t, id, hoisted);
            try t.print("j_grow(L, f, m, gas, {d}u, ", .{n.imm});
            try list(t, &.{ n.a, n.b, n.c });
            return t.print(";\nif (v{d} == GE_NONE) return j_stop(L, f, gas, n);\n", .{id});
        },
        else => {},
    }
    if (isValue(n.tag)) {
        try name(t, id, hoisted);
        try t.expression(id);
        return t.print(";\n", .{});
    }
    if (n.tag.pure()) return error.WriteFailed;
    try action(t, id, n);
}

fn isValue(tag: ir.Tag) bool {
    return switch (tag) {
        .slot, .balance, .codesize, .codehash => true,
        else => tag.removable(),
    };
}

fn name(t: *const Text, id: Id, hoisted: bool) Error!void {
    if (!hoisted) try t.print("const {s} ", .{t.kinds[id].name()});
    try t.print("v{d} = ", .{id});
}

fn charge(t: *const Text, amount: u32) Error!void {
    if (amount < 1 << 24) return t.print("gas -= {d};\n", .{amount});
    try t.print("j_charge(gas, {d}ul);\n", .{amount});
}

/// Uint operands and a closing parenthesis.
fn list(t: *const Text, ids: []const Id) Error!void {
    for (ids, 0..) |id, i| {
        if (i > 0) try t.print(", ", .{});
        try t.sat(id);
    }
    try t.print(")", .{});
}

/// An array with the listed words.
fn array(t: *const Text, ids: []const Id) Error!void {
    try t.print("U256 w[{d}] = {{", .{@max(ids.len, 1)});
    for (ids, 0..) |id, i| {
        if (i > 0) try t.print(", ", .{});
        try t.use(id, .wide);
    }
    try t.print("}};\n", .{});
}

fn longHash(t: *const Text, id: Id, hoisted: bool) Error!void {
    const n = t.p.values.node(id);
    if (!hoisted) try t.print("U256 v{d};\n", .{id});
    try t.print("{{\n", .{});
    try array(t, t.p.values.list(id));
    try t.print("v{d} = j_hash(w, {d}u);\n}}\n", .{ id, n.imm });
}

fn action(t: *const Text, id: Id, n: ir.Node) Error!void {
    switch (n.tag) {
        .charge_words => {
            try t.print("j_charge_words(gas, {d}u, ", .{n.imm});
            try list(t, &.{n.a});
            try t.print(";\n", .{});
        },
        .charge_bytes => {
            try t.print("j_charge(gas, {d}ul * ", .{n.imm});
            try list(t, &.{n.a});
            try t.print(";\n", .{});
        },
        .charge_exponent => {
            try t.print("gas -= int(50u * ((u256_bits(", .{});
            try t.use(n.a, .wide);
            try t.print(") + 7u) >> 3));\n", .{});
        },
        .sentry => try t.print("gas = gas <= 2300 ? -1 : gas;\n", .{}),
        .writable => try t.print("if (f.fixed != 0u) return j_halt(L, f, gas, n, GE_ST_STATIC_WRITE);\n", .{}),
        .unpaid => {
            try t.print("if (f.fixed != 0u && !u256_is_zero(", .{});
            try t.use(n.a, .wide);
            try t.print(")) return j_halt(L, f, gas, n, GE_ST_STATIC_WRITE);\n", .{});
        },
        .bound => try t.print("if (gas < f.floor || L.fault != 0u) return j_stop(L, f, gas, n);\n", .{}),
        .guard => {
            try t.print("if (", .{});
            try t.sat(n.a);
            try t.print(" < {d}u) return j_cold(L, f, gas, n, 1u);\n", .{n.imm});
        },
        .inside_returndata => {
            try t.print("if (!j_inside(f, ", .{});
            try list(t, &.{ n.a, n.b });
            try t.print(") return j_halt(L, f, gas, n, GE_ST_RETURNDATA_OOB);\n", .{});
        },
        .sstore => {
            try t.print("j_sstore(L, gas, ", .{});
            try t.use(n.a, .word);
            try t.print(", ", .{});
            try t.use(n.b, .wide);
            try t.print(");\n", .{});
        },
        .tstore => {
            try t.print("j_tstore(L, f.self, ", .{});
            try t.use(n.a, .wide);
            try t.print(", ", .{});
            try t.use(n.b, .wide);
            try t.print(");\n", .{});
        },
        .log, .log_memory => try log(t, id, n),
        .finish, .finish_memory, .halt, .cold => try exit(t, id, n),
        .call => try call(t, id, n),
        else => try memory(t, n),
    }
}

fn memory(t: *const Text, n: ir.Node) Error!void {
    switch (n.tag) {
        .open => {
            try t.print("if (!j_room(L, f, ", .{});
            try list(t, &.{n.a});
            try t.print(") return j_stop(L, f, gas, n);\n", .{});
        },
        .extend => {
            try t.print("if (!j_extend(L, f, m, ", .{});
            try list(t, &.{ n.a, n.b });
            try t.print(") return j_stop(L, f, gas, n);\n", .{});
        },
        .zero => {
            try t.print("j_zero(m, chunk, ", .{});
            try list(t, &.{ n.a, n.b });
            try t.print(";\n", .{});
        },
        .put => {
            try t.print("{s}(m, chunk + {d}u, ", .{ if (n.b == ir.no) "mem_put" else "j_put", n.imm });
            try t.use(n.a, .wide);
            if (n.b != ir.no) {
                try t.print(", ", .{});
                try t.sat(n.b);
            }
            try t.print(");\n", .{});
        },
        .mstore, .mstore8 => {
            try t.print("{s}(m, base + ", .{if (n.tag == .mstore) "mem_write" else "mem_byte"});
            try t.sat(n.a);
            try t.print(", ", .{});
            try t.use(n.b, if (n.tag == .mstore) .wide else .word);
            try t.print(");\n", .{});
        },
        .copy_calldata, .copy_code, .copy_returndata => {
            try t.print("mem_copy(m, base + ", .{});
            try t.sat(n.a);
            try t.print(", {s}, ", .{switch (n.tag) {
                .copy_calldata => "j_data(L, f, m)",
                .copy_code => "j_code(L, f)",
                else => "j_output(L, f, m)",
            }});
            try list(t, &.{ n.b, n.c });
            try t.print(";\n", .{});
        },
        .copy_memory => {
            try t.print("j_move(m, base, ", .{});
            try list(t, &.{ n.a, n.b, n.c });
            try t.print(";\n", .{});
        },
        else => return error.WriteFailed,
    }
}

fn log(t: *const Text, id: Id, n: ir.Node) Error!void {
    try t.print("{{\n", .{});
    try array(t, t.p.values.list(id));
    if (n.tag == .log) {
        try t.print("j_log(L, f.self, {d}u, w, ", .{n.imm});
        try list(t, &.{n.a});
        return t.print(";\n}}\n", .{});
    }
    try t.print("j_log_memory(L, f.self, {d}u, w, m, base, ", .{n.imm});
    try list(t, &.{ n.a, n.b });
    try t.print(";\n}}\n", .{});
}

/// Describes the call for the runtime. The printer has saved the values that are needed behind it.
fn call(t: *const Text, id: Id, n: ir.Node) Error!void {
    const list_of = t.p.values.list(id);
    const words = list_of[calls.operands..];
    const Field = struct { name: []const u8, at: calls.Operand };
    try t.print("f.call.op = {d}u;\nf.call.to = addr_u256(", .{n.imm & 0xff});
    try t.use(list_of[@backingInt(calls.Operand.to)], .wide);
    try t.print(");\nf.call.value = ", .{});
    try t.use(list_of[@backingInt(calls.Operand.value)], .wide);
    try t.print(";\n", .{});
    for ([_]Field{
        .{ .name = "want", .at = .gas },
        .{ .name = "in_len", .at = .in_len },
        .{ .name = "out_at", .at = .out_at },
        .{ .name = "out_len", .at = .out_len },
    }) |field| {
        try t.print("f.call.{s} = ", .{field.name});
        try t.sat(list_of[@backingInt(field.at)]);
        try t.print(";\n", .{});
    }
    try t.print("f.call.mem = f.mem + 32u * ", .{});
    try t.sat(n.a);
    if (n.imm & calls.by_words == 0) {
        try t.print(";\nf.call.in_at = f.mem + ", .{});
        try t.sat(list_of[@backingInt(calls.Operand.in_at)]);
        try t.print(";\n", .{});
    } else {
        try t.print(";\nif (!j_input(L, f, {d}u)) return j_stop(L, f, gas, n);\n", .{words.len});
        for (words, 0..) |word, i| {
            try t.print("mem_put(m, (f.call.in_at >> 5) + {d}u, ", .{i});
            try t.use(word, .wide);
            try t.print(");\n", .{});
        }
    }
    try t.print("return j_pause(L, f, gas, n);\n", .{});
}

fn exit(t: *const Text, id: Id, n: ir.Node) Error!void {
    switch (n.tag) {
        .finish => {
            for (t.p.values.list(id), 0..) |word, i| {
                try t.print("f.ret[{d}] = ", .{i});
                try t.use(word, .wide);
                try t.print(";\n", .{});
            }
            try t.print("return j_finish(L, f, gas, n, {d}u, ", .{n.imm});
            try list(t, &.{n.a});
            try t.print(";\n", .{});
        },
        .finish_memory => {
            try t.print("return j_finish_memory(L, f, gas, n, {d}u, ", .{n.imm});
            try list(t, &.{ n.a, n.b });
            try t.print(";\n", .{});
        },
        .halt => try t.print("return j_halt(L, f, gas, n, {d}u);\n", .{n.imm}),
        else => try t.print("return j_cold(L, f, gas, n, {d}u);\n", .{n.imm}),
    }
}
