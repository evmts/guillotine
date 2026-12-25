//! Control flow, stack limits and undefined opcodes.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");

const print = std.fmt.allocPrint;
const huge = "PUSH32 0x8000000000000000000000000000000000000000000000000000000000000004";

test "jumps" {
    const bad = gpu.types.Status.invalid_jump;
    try c.checkAll(&.{}, &.{
        .{ .code = "@end JUMP INVALID :end 5 RET", .word = 5, .gas = 3 + 8 + 1 + 3 + c.ret },
        .{ .code = "1 @end JUMPI INVALID :end 5 RET", .word = 5, .gas = 6 + 10 + 1 + 3 + c.ret },
        .{ .code = "0 @end JUMPI 6 RET :end 5 RET", .word = 6, .gas = 5 + 10 + 3 + c.ret },
        // Any bit of the condition counts.
        .{ .code = huge ++ " @end JUMPI INVALID :end 5 RET", .word = 5 },
        .{ .code = "3 JUMP INVALID :x STOP", .status = bad },
        .{ .code = "1 3 JUMPI", .status = bad },
        // A target that is not taken is not checked.
        .{ .code = "0 " ++ huge ++ " JUMPI 7 RET", .word = 7 },
        .{ .code = huge ++ " JUMP :x STOP", .status = bad },
        .{ .code = "PUSH5 0x100000006 JUMP :x STOP", .status = bad },
        .{ .code = "1 PUSH5 0x100000008 JUMPI :x STOP", .status = bad },
        // The byte 0x5b inside push data is no target.
        .{ .code = "5 JUMP x605b 1 RET", .status = bad },
        .{ .code = "4 JUMP x605b STOP", .status = bad },
        .{ .code = "x600456 x5b 1 RET", .status = bad },
        .{ .code = "x600356 x5b 1 RET", .word = 1 },
        .{ .code = "x600456 x7f5b5b5b", .status = bad },
        // Beyond the end of the code.
        .{ .code = "PUSH2 0x4000 JUMP", .status = bad },
        .{ .code = "10 :loop 1 SWAP1 SUB DUP1 @loop JUMPI 9 RET", .word = 9, .gas = 3 + 10 * (1 + 5 * 3 + 10) + 3 + c.ret },
        .{ .code = "1 2 3 PC RET", .word = 6 },
        .{ .code = ":a :b :c PC RET", .word = 3, .gas = 3 + 2 + c.ret },
    });
}

test "programs that end without a terminating opcode" {
    try c.check(.osaka, &.{}, &.{
        .{ .code = "", .out = "", .gas = 0 },
        .{ .code = "1 2 ADD", .out = "", .gas = 9 },
        .{ .code = "x60", .out = "", .gas = 3 },
        .{ .code = "x7f0102", .out = "", .gas = 3 },
        .{ .code = "x61ff", .out = "", .gas = 3 },
        .{ .code = "STOP INVALID", .out = "", .gas = 0 },
        .{ .code = "1 0 MSTORE8 1 0 REVERT", .status = .revert, .out = &.{1}, .gas = 3 + 2 + 3 + 3 + 3 + 2 },
        .{ .code = "0 0 REVERT", .status = .revert, .out = "", .gas = 4 },
        .{ .code = "INVALID", .status = .invalid_opcode },
        .{ .code = ":l @l JUMP", .status = .out_of_gas, .limit = 5000 },
    });
}

test "PUSH takes its immediate, also behind the end of the code" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bytes: [40]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(0xa1 + i);
    var wants: std.ArrayList(c.Want) = .empty;
    for (0..33) |n| for (0..4) |shift| {
        // `shift` JUMPDESTs move the opcode to every position in a word.
        const word = std.mem.readVarInt(u256, bytes[0..n], .big);
        const dests = "5b5b5b5b"[0 .. 2 * shift];
        const code = try print(arena, "x5b{s} x{x}{x} RET", .{ dests, 0x5f + n, bytes[0..n] });
        const push: u64 = if (n == 0) 2 else 3;
        try wants.append(arena, .{ .code = code, .word = word, .gas = 1 + shift + push + c.ret });
    };
    // Cut immediates read zeros. The value shows in the target of a jump at the start.
    for (1..5) |n| {
        const code = try print(arena, "x34600757 x{x}{s}", .{ 0x5f + n, "00" });
        try wants.append(arena, .{ .code = code, .gas = 2 + 3 + 10 + 3 });
    }
    try c.check(.osaka, &.{}, wants.items);
}

test "DUP and SWAP reach every depth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fill = "101 102 103 104 105 106 107 108 109 110 111 112 113 114 115 116 117 ";
    var wants: std.ArrayList(c.Want) = .empty;
    for (1..17) |n| {
        const gas = 17 * 3 + 3 + c.ret;
        try wants.append(arena, .{ .code = try print(arena, fill ++ "DUP{d} RET", .{n}), .word = 118 - n, .gas = gas });
        try wants.append(arena, .{ .code = try print(arena, fill ++ "SWAP{d} RET", .{n}), .word = 117 - n, .gas = gas });
        // The old top is where the other value was.
        const code = try print(arena, fill ++ "SWAP{d} DUP{d} RET", .{ n, n + 1 });
        if (n < 16) try wants.append(arena, .{ .code = code, .word = 117, .gas = gas + 3 });
    }
    try c.check(.osaka, &.{}, wants.items);
}

/// Operands of every defined opcode. Null: undefined.
fn operands(op: u8) ?usize {
    const known = gpu.fuzz.ops.Op.from(op);
    return if (known.effect()) |effect| effect.pops else null;
}
fn grows(op: u8) bool {
    const effect = gpu.fuzz.ops.Op.from(op).effect() orelse return false;
    return effect.pushes > effect.pops;
}

test "every opcode checks the stack" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (c.all_forks) |fork| {
        var wants: std.ArrayList(c.Want) = .empty;
        for (0..256) |i| {
            const op: u8 = @intCast(i);
            const defined = operands(op) != null and (op != 0x1e or fork == .osaka) and op != 0xfe;
            var code: std.ArrayList(u8) = .empty;
            const need = if (defined) operands(op).? else 0;
            if (defined and need == 0) continue;
            // DUPn and SWAPn need n and n + 1 entries, whatever the effect says.
            const deep: usize = if (op & 0xf0 == 0x80) op - 0x7f else if (op & 0xf0 == 0x90) op - 0x8e else need;
            for (1..@max(deep, 1)) |_| try code.appendSlice(arena, "0 ");
            try code.appendSlice(arena, try print(arena, "x{x:0>2}", .{op}));
            try wants.append(arena, .{
                .code = code.items,
                .status = if (defined) .stack_underflow else .invalid_opcode,
            });
        }
        try c.check(fork, &.{}, wants.items);
    }
}

/// Fills the stack with 1024 - `room` ones.
fn filled(arena: std.mem.Allocator, room: usize) ![]const u8 {
    // 4 entries, doubled 7 times to 512, then single pushes.
    var out: std.ArrayList(u8) = .empty;
    for (0..1024 - room) |_| try out.appendSlice(arena, "PUSH1 1 ");
    return out.items;
}

test "the stack holds 1024 entries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try filled(arena, 0);
    const almost = try filled(arena, 1);
    var wants: std.ArrayList(c.Want) = .empty;
    for (0..256) |i| {
        const op: u8 = @intCast(i);
        if (!grows(op)) continue;
        const code = try print(arena, "x{x:0>2}", .{op});
        const fits = try std.mem.concat(arena, u8, &.{ almost, code });
        const over = try std.mem.concat(arena, u8, &.{ full, code });
        // The reference compares a few of them, the tables of the device all.
        try wants.append(arena, .{ .code = fits, .edge = false });
        try wants.append(arena, .{ .code = over, .status = .stack_overflow });
    }
    // Opcodes that pop first work on a full stack.
    for ([_][]const u8{ "ADD", "SWAP16", "POP", "MLOAD", "ISZERO", "0x33 POP" }) |text| {
        const code = try std.mem.concat(arena, u8, &.{ full, if (text[0] == '0') "POP " else "", text });
        try wants.append(arena, .{ .code = code });
    }
    try c.check(.osaka, &.{}, wants.items);
}
