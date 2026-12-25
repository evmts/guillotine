//! Storage, transient storage and logs.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");

const print = std.fmt.allocPrint;

test "SLOAD cold and warm" {
    const slots = [_]gpu.types.Slot{ .{ .key = 1, .value = 77 }, .{ .key = 1 << 255, .value = 1 << 200 } };
    const top = "PUSH32 0x8000000000000000000000000000000000000000000000000000000000000000";
    try c.checkAll(&.{}, &.{
        .{ .code = "1 SLOAD RET", .storage = &slots, .word = 77, .gas = 3 + 2100 + c.ret },
        .{ .code = top ++ " SLOAD RET", .storage = &slots, .word = 1 << 200, .gas = 3 + 2100 + c.ret },
        .{ .code = "2 SLOAD RET", .storage = &slots, .word = 0, .gas = 3 + 2100 + c.ret },
        .{ .code = "1 SLOAD 1 SLOAD ADD RET", .storage = &slots, .word = 154, .gas = 6 + 2200 + 3 + c.ret },
        .{
            .code = "1 SLOAD RET",
            .storage = &slots,
            .access = &.{.{ .address = c.address(c.target_base + 4), .keys = &.{1} }},
            .word = 77,
            .gas = 3 + 100 + c.ret,
        },
        .{ .code = "1 SLOAD RET", .storage = &slots, .limit = 2102, .status = .out_of_gas },
    });
}

/// EIP-3529 test cases: original value, the values written, gas and refund for a warm slot.
const Writes = struct { original: u256, values: []const u256, gas: u64, refund: u64 };
const transitions = [_]Writes{
    .{ .original = 0, .values = &.{ 0, 0 }, .gas = 212, .refund = 0 },
    .{ .original = 0, .values = &.{ 0, 1 }, .gas = 20112, .refund = 0 },
    .{ .original = 0, .values = &.{ 1, 0 }, .gas = 20112, .refund = 19900 },
    .{ .original = 0, .values = &.{ 1, 2 }, .gas = 20112, .refund = 0 },
    .{ .original = 0, .values = &.{ 1, 1 }, .gas = 20112, .refund = 0 },
    .{ .original = 1, .values = &.{ 0, 0 }, .gas = 3012, .refund = 4800 },
    .{ .original = 1, .values = &.{ 0, 1 }, .gas = 3012, .refund = 2800 },
    .{ .original = 1, .values = &.{ 0, 2 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .values = &.{ 2, 0 }, .gas = 3012, .refund = 4800 },
    .{ .original = 1, .values = &.{ 2, 3 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .values = &.{ 2, 1 }, .gas = 3012, .refund = 2800 },
    .{ .original = 1, .values = &.{ 2, 2 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .values = &.{ 1, 0 }, .gas = 3012, .refund = 4800 },
    .{ .original = 1, .values = &.{ 1, 2 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .values = &.{ 1, 1 }, .gas = 212, .refund = 0 },
    .{ .original = 0, .values = &.{ 1, 0, 1 }, .gas = 40118, .refund = 19900 },
    .{ .original = 1, .values = &.{ 0, 1, 0 }, .gas = 5918, .refund = 7600 },
};

test "SSTORE prices and refunds of EIP-3529" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var wants: std.ArrayList(c.Want) = .empty;
    for (transitions) |row| {
        const storage = try arena.dupe(gpu.types.Slot, &.{.{ .key = 0, .value = row.original }});
        var code: std.ArrayList(u8) = .empty;
        // Enough gas is burned first that the refund stays below its cap.
        try code.appendSlice(arena, "PUSH1 0 SLOAD POP 30000 PUSH2 0x4000 MSTORE8 ");
        const before = 3 + 2100 + 2 + 3 + 3 + 3 + 3 * 513 + 513 * 513 / 512;
        for (row.values) |value| try code.appendSlice(arena, try print(arena, "PUSH1 {d} PUSH1 0 SSTORE ", .{value}));
        try wants.append(arena, .{
            .code = code.items,
            .storage = storage,
            .gas = before + row.gas,
            .refund = row.refund,
            .edge = false,
        });
    }
    try c.checkAll(&.{}, wants.items);
}

test "SSTORE needs more than 2300 gas" {
    const slot = [_]gpu.types.Slot{.{ .key = 0, .value = 1 }};
    const warm = [_]gpu.types.Access{.{ .address = c.address(c.target_base), .keys = &.{0} }};
    try c.checkAll(&.{}, &.{
        // A write that changes nothing costs 100.
        .{ .code = "1 0 SSTORE", .storage = &slot, .access = &warm, .limit = 5 + 2301, .gas = 5 + 100, .edge = false },
        .{ .code = "1 0 SSTORE", .storage = &slot, .limit = 5 + 2300, .status = .out_of_gas },
        .{ .code = "1 0 SSTORE", .storage = &slot, .limit = 5 + 2301, .gas = 5 + 2200, .edge = false },
        .{ .code = "2 0 SSTORE", .storage = &slot, .limit = 5 + 4999, .status = .out_of_gas },
        .{ .code = "2 0 SSTORE", .storage = &slot, .limit = 5 + 5000, .gas = 5 + 5000 },
        .{ .code = "2 1 SSTORE", .limit = 6 + 22099, .status = .out_of_gas },
        .{ .code = "2 1 SSTORE", .limit = 6 + 22100, .gas = 6 + 22100 },
    });
}

test "refunds stop at a fifth of the gas" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var code: std.ArrayList(u8) = .empty;
    var storage: [12]gpu.types.Slot = undefined;
    for (&storage, 1..) |*slot, i| {
        slot.* = .{ .key = i, .value = i };
        try code.appendSlice(arena, try print(arena, "0 {d} SSTORE ", .{i}));
    }
    try c.checkAll(&.{}, &.{
        .{ .code = code.items, .storage = &storage, .gas = 12 * 5005, .refund = 12 * 4800, .edge = false },
        // A refund never rescues a transaction that has run out of gas.
        .{ .code = code.items, .storage = &storage, .limit = 12 * 5005 - 1, .status = .out_of_gas },
        .{ .code = "0 1 SSTORE 0 0 REVERT", .storage = &storage, .status = .revert, .gas = 5005 + 4 },
        .{ .code = "0 1 SSTORE INVALID", .storage = &storage, .status = .invalid_opcode },
    });
}

test "transient storage" {
    const world = [_]c.Contract{
        .{ .at = 0xaa, .code = "5 TLOAD RET" },
        .{ .at = 0xbb, .code = "9 5 TSTORE 0 0 REVERT" },
        .{ .at = 0xcc, .code = "9 5 TSTORE" },
    };
    try c.checkAll(&world, &.{
        .{ .code = "7 5 TSTORE 5 TLOAD RET", .word = 7, .gas = 6 + 100 + 3 + 100 + c.ret },
        .{ .code = "5 TLOAD RET", .word = 0, .gas = 3 + 100 + c.ret },
        .{ .code = "7 5 TSTORE 0 5 TSTORE 5 TLOAD RET", .word = 0 },
        .{ .code = "7 5 TSTORE 5 SLOAD RET", .word = 0 },
        .{ .code = "7 5 SSTORE 5 TLOAD RET", .word = 0 },
        // Every account has its own.
        .{ .code = "7 5 TSTORE 32 0 0 0 0 0xaa GAS CALL POP 0 MLOAD RET", .word = 0 },
        .{ .code = "7 5 TSTORE 32 0 0 0 0xaa GAS DELEGATECALL POP 0 MLOAD RET", .word = 7 },
        .{ .code = "7 5 TSTORE 0 0 0 0 0xbb GAS DELEGATECALL POP 5 TLOAD RET", .word = 7 },
        .{ .code = "7 5 TSTORE 0 0 0 0 0xcc GAS DELEGATECALL POP 5 TLOAD RET", .word = 9 },
        // No stipend rule, but no writes in static mode.
        .{ .code = "7 5 TSTORE", .limit = 106, .gas = 106 },
        .{ .code = "0 0 0 0 0xcc GAS STATICCALL RET", .word = 0, .edge = false },
    });
}

test "logs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store = "PUSH32 0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20 1 MSTORE ";
    var wants: std.ArrayList(c.Want) = .empty;
    for (0..5) |topics| for ([_]u64{ 0, 1, 3, 4, 31, 32, 33, 64 }) |len| for ([_]u64{ 0, 1, 2 }) |at| {
        var code: std.ArrayList(u8) = .empty;
        try code.appendSlice(arena, store);
        for (0..topics) |i| try code.appendSlice(arena, try print(arena, "PUSH32 {d} ", .{(@as(u256, 1) << 200) + i}));
        try code.appendSlice(arena, try print(arena, "PUSH1 {d} PUSH1 {d} LOG{d}", .{ len, at, topics }));
        const words = @max(2, if (len == 0) 0 else (at + len + 31) / 32);
        const gas = 9 + 3 * topics + 6 + 375 * (topics + 1) + 8 * len + 3 * words;
        try wants.append(arena, .{ .code = code.items, .logs = 1, .gas = gas });
    };
    try wants.append(arena, .{ .code = "1 0 LOG0 1 1 LOG0 2 0 0 LOG1 INVALID", .status = .invalid_opcode, .logs = 0 });
    try wants.append(arena, .{ .code = "1 0 LOG0 0 0 REVERT", .status = .revert, .logs = 0 });
    try wants.append(arena, .{ .code = "1 0 LOG0 1 1 LOG0 5 6 7 8 9 10 LOG4 1 1 LOG0", .logs = 4 });
    try c.check(.osaka, &.{}, wants.items);
}
