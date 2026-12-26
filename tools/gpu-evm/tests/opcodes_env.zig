//! Environment, block and account opcodes.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");

const empty_hash: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;

test "values of the transaction and the block" {
    const b = &c.block;
    try c.checkAll(&.{}, &.{
        .{ .code = "ADDRESS RET", .word = c.target_base, .gas = 2 + c.ret },
        .{ .code = "ORIGIN RET", .word = c.sender_base + 1, .gas = 2 + c.ret },
        .{ .code = "CALLER RET", .word = c.sender_base + 2, .gas = 2 + c.ret },
        .{ .code = "CALLVALUE RET", .value = 1 << 90, .word = 1 << 90, .gas = 2 + c.ret },
        .{ .code = "CALLDATASIZE RET", .data = &.{ 0, 1, 2, 3, 4 }, .word = 5, .edge = false },
        .{ .code = "CODESIZE RET", .word = 7, .gas = 2 + c.ret },
        .{ .code = "GASPRICE RET", .word = c.price, .gas = 2 + c.ret },
        .{ .code = "RETURNDATASIZE RET", .word = 0, .gas = 2 + c.ret },
        .{ .code = "COINBASE RET", .word = std.mem.readInt(u160, &b.coinbase, .big), .gas = 2 + c.ret },
        .{ .code = "TIMESTAMP RET", .word = b.timestamp, .gas = 2 + c.ret },
        .{ .code = "NUMBER RET", .word = b.number, .gas = 2 + c.ret },
        .{ .code = "PREVRANDAO RET", .word = b.prevrandao, .gas = 2 + c.ret },
        .{ .code = "GASLIMIT RET", .word = b.gas_limit, .gas = 2 + c.ret },
        .{ .code = "CHAINID RET", .word = b.chain_id, .gas = 2 + c.ret },
        .{ .code = "BASEFEE RET", .word = b.base_fee, .gas = 2 + c.ret },
        .{ .code = "BLOBBASEFEE RET", .word = b.blob_base_fee, .gas = 2 + c.ret },
        .{ .code = "0 BLOBHASH RET", .word = 0, .gas = 2 + 3 + c.ret },
        .{ .code = "SELFBALANCE RET", .balance = 77, .value = 5, .word = 82, .gas = 5 + c.ret },
        .{ .code = "PC PC PC RET", .word = 2, .gas = 6 + c.ret },
        .{ .code = "0 0 MSIZE RET", .word = 0, .gas = 6 + c.ret },
        .{ .code = "GAS RET", .word = 1_000_000 - 2, .gas = 2 + c.ret, .edge = false },
        .{ .code = "1 POP GAS GAS SUB RET", .word = 0 -% @as(u256, 2), .gas = 3 + 2 + 4 + 3 + c.ret },
    });
}

test "BLOCKHASH knows the last 256 blocks" {
    try c.checkAll(&.{}, &.{
        .{ .code = "999 BLOCKHASH RET", .word = c.blockHash(999), .gas = 3 + 20 + c.ret },
        .{ .code = "998 BLOCKHASH RET", .word = c.blockHash(998) },
        .{ .code = "744 BLOCKHASH RET", .word = c.blockHash(744) },
        .{ .code = "743 BLOCKHASH RET", .word = 0 },
        .{ .code = "1000 BLOCKHASH RET", .word = 0 },
        .{ .code = "1001 BLOCKHASH RET", .word = 0 },
        .{ .code = "0 BLOCKHASH RET", .word = 0 },
        .{ .code = "PUSH5 0x1000003e7 BLOCKHASH RET", .word = 0 },
        .{ .code = "PUSH32 0x80000000000000000000000000000000000000000000000000000000000003e7 BLOCKHASH RET", .word = 0 },
    });
}

test "CALLDATALOAD" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: [70]u8 = undefined;
    for (&data, 1..) |*b, i| b.* = @intCast(i);
    var wants: std.ArrayList(c.Want) = .empty;
    for (0..75) |at| {
        var word: [32]u8 = @splat(0);
        for (&word, 0..) |*b, i| b.* = if (at + i < data.len) data[at + i] else 0;
        try wants.append(arena, .{
            .code = try std.fmt.allocPrint(arena, "PUSH1 {d} CALLDATALOAD RET", .{at}),
            .data = &data,
            .out = try arena.dupe(u8, &word),
            .gas = 3 + 3 + c.ret,
        });
    }
    for ([_]u256{ 0xffffffff, 1 << 32, 1 << 64, std.math.maxInt(u256) }) |at| try wants.append(arena, .{
        .code = try std.fmt.allocPrint(arena, "PUSH32 {d} CALLDATALOAD RET", .{at}),
        .data = &data,
        .word = 0,
    });
    try c.check(.cancun, &.{}, wants.items);
}

const world = [_]c.Contract{
    .{ .at = 0xaa, .code = "1 2 ADD STOP", .balance = 1234 },
    .{ .at = 0xbb, .nonce = 0, .balance = 55 },
    .{ .at = 0xcc, .nonce = 3 },
    .{ .at = 0xdd, .nonce = 0, .storage = &.{.{ .key = 1, .value = 1 }} },
};

test "accounts: cold, warm, missing and without code" {
    const code_hash = comptime hash: {
        @setEvalBranchQuota(100_000);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&.{ 0x60, 1, 0x60, 2, 0x01, 0x00 }, &digest, .{});
        break :hash std.mem.readInt(u256, &digest, .big);
    };
    const cold = 3 + 2600 + c.ret;
    try c.checkAll(&world, &.{
        .{ .code = "0xaa BALANCE RET", .word = 1234, .gas = cold },
        .{ .code = "0xee BALANCE RET", .word = 0, .gas = cold },
        .{ .code = "0xaa EXTCODESIZE RET", .word = 6, .gas = cold },
        .{ .code = "0xbb EXTCODESIZE RET", .word = 0, .gas = cold },
        .{ .code = "0xaa EXTCODEHASH RET", .word = code_hash, .gas = cold },
        .{ .code = "0xbb EXTCODEHASH RET", .word = empty_hash, .gas = cold },
        .{ .code = "0xcc EXTCODEHASH RET", .word = empty_hash, .gas = cold },
        .{ .code = "0xee EXTCODEHASH RET", .word = 0, .gas = cold },
        // Precompiles, the coinbase, the sender and the recipient are warm.
        .{ .code = "1 BALANCE RET", .word = 0, .gas = 3 + 100 + c.ret },
        .{ .code = "1 EXTCODEHASH RET", .word = 0, .gas = 3 + 100 + c.ret },
        .{ .code = "COINBASE BALANCE RET", .word = 0, .gas = 2 + 100 + c.ret },
        .{ .code = "ADDRESS BALANCE RET", .balance = 9, .word = 9, .gas = 2 + 100 + c.ret },
        .{ .code = "ORIGIN EXTCODEHASH RET", .word = empty_hash, .gas = 2 + 100 + c.ret },
        .{ .code = "0xaa BALANCE 0xaa EXTCODESIZE RET", .word = 6, .gas = 3 + 2600 + 3 + 100 + c.ret },
        // The upper 96 bits of an address operand do not count.
        .{ .code = "PUSH32 0xffffffffffffffffffffffff00000000000000000000000000000000000000aa BALANCE RET", .word = 1234, .gas = cold },
        .{
            .code = "0xaa BALANCE RET",
            .access = &.{.{ .address = c.address(0xaa) }},
            .word = 1234,
            .gas = 3 + 100 + c.ret,
        },
    });
}

test "a delegated account shows its designator" {
    const designator = "xef0100000000000000000000000000000000000000000a";
    const delegated = [_]c.Contract{.{ .at = 0xaa, .code = designator }};
    try c.checkWith(.prague, &delegated, &.{
        .{ .code = "0xaa EXTCODESIZE RET", .word = 23 },
        .{ .code = "32 0 0 0xaa EXTCODECOPY 0 MLOAD RET", .word = 0xef0100 << 232 | 0x0a << 72 },
        .{ .code = "0 0 0 0 0 0xaa GAS CALL RET", .status = .unsupported_delegation },
        .{ .code = "0 0 0 0 0xaa GAS STATICCALL RET", .status = .unsupported_delegation },
        .{ .code = "0 0 0 0 0xaa GAS DELEGATECALL RET", .status = .unsupported_delegation },
        .{ .code = "0 0 0 0 0 0xaa GAS CALLCODE RET", .status = .unsupported_delegation },
        .{ .to = 0xaa, .status = .unsupported_delegation },
    }, .{ .reference = false });
}
