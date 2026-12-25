//! CREATE, CREATE2, creation transactions and SELFDESTRUCT.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");
const assemble = @import("opcodes_asm.zig").assemble;

const print = std.fmt.allocPrint;
const Keccak = std.crypto.hash.sha3.Keccak256;

/// Creates with the calldata as init code.
const make = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 0 CREATE ";
const make2 = "CALLDATASIZE 0 0 CALLDATACOPY 5 CALLDATASIZE 0 0 CREATE2 ";

fn low160(digest: [32]u8) u160 {
    return std.mem.readInt(u160, digest[12..], .big);
}
/// keccak256(rlp([creator, nonce]))[12..]
fn createAddress(creator: u160, nonce: u64) u160 {
    var buffer: [40]u8 = undefined;
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, nonce, .big);
    const digits = bytes[@min(@clz(nonce) / 8, 8)..];
    buffer[1] = 0x94;
    std.mem.writeInt(u160, buffer[2..22], creator, .big);
    var end: usize = 22;
    if (nonce == 0 or nonce > 0x7f) {
        buffer[end] = 0x80 + @as(u8, @intCast(digits.len));
        end += 1;
    }
    @memcpy(buffer[end..][0..digits.len], digits);
    end += digits.len;
    buffer[0] = 0xc0 + @as(u8, @intCast(end - 1));
    var digest: [32]u8 = undefined;
    Keccak.hash(buffer[0..end], &digest, .{});
    return low160(digest);
}
/// keccak256(0xff ++ creator ++ salt ++ keccak256(init))[12..]
fn create2Address(creator: u160, salt: u256, init: []const u8) u160 {
    var buffer: [85]u8 = undefined;
    buffer[0] = 0xff;
    std.mem.writeInt(u160, buffer[1..21], creator, .big);
    std.mem.writeInt(u256, buffer[21..53], salt, .big);
    Keccak.hash(init, buffer[53..85], .{});
    var digest: [32]u8 = undefined;
    Keccak.hash(&buffer, &digest, .{});
    return low160(digest);
}

test "addresses of CREATE for every length of the nonce" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nonces = [_]u64{
        1,       2,             127,     128,     255,           256,     65535,         65536,
        1 << 24, (1 << 32) - 1, 1 << 32, 1 << 40, (1 << 56) - 1, 1 << 56, (1 << 63) + 1, std.math.maxInt(u64) - 1,
    };
    var wants: std.ArrayList(c.Want) = .empty;
    for (nonces, 0..) |nonce, i| try wants.append(arena, .{
        .code = "0 0 0 CREATE RET",
        .nonce = nonce,
        .word = createAddress(@intCast(c.target_base + i), nonce),
        .gas = 6 + 32000 + c.ret,
        .edge = false,
    });
    // The nonce is exhausted: nothing happens and only the price of CREATE is lost.
    try wants.append(arena, .{
        .code = "0 0 0 CREATE RET",
        .nonce = std.math.maxInt(u64),
        .word = 0,
        .gas = 6 + 32000 + c.ret,
        .edge = false,
    });
    try c.checkAll(&.{}, wants.items);
}

test "deployed code" {
    // The runtime code adds 1 to slot 0.
    const deploy = "PUSH9 0x600160005401600055 0 MSTORE 9 23 RETURN";
    try c.checkAll(&.{}, &.{
        .{ .code = make ++ "EXTCODESIZE RET", .payload = deploy, .word = 9, .edge = false },
        .{ .code = make2 ++ "EXTCODESIZE RET", .payload = deploy, .word = 9, .edge = false },
        .{ .code = make ++ "DUP1 EXTCODEHASH SWAP1 9 0 128 DUP4 EXTCODECOPY POP 9 128 KECCAK256 EQ RET", .payload = deploy, .word = 1, .edge = false },
        // The new contract runs in the same transaction, twice.
        .{ .code = make ++ "0 0 0 0 0 DUP6 GAS CALL 0 0 0 0 0 DUP7 GAS CALL ADD RET", .payload = deploy, .word = 2, .edge = false },
        // A created contract exists with nonce 1 also without code.
        .{ .code = make ++ "EXTCODEHASH RET", .payload = "STOP", .word = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470, .edge = false },
        .{ .code = make ++ "POP RETURNDATASIZE RET", .payload = deploy, .word = 0, .edge = false },
        .{ .code = make ++ "POP RETURNDATASIZE RET", .payload = "7 0 REVERT", .word = 7, .edge = false },
        .{ .code = make ++ "RET", .payload = "7 0 REVERT", .word = 0, .edge = false },
        .{ .code = make ++ "RET", .payload = "INVALID", .word = 0, .edge = false },
        .{ .code = make ++ "POP RETURNDATASIZE RET", .payload = "INVALID", .word = 0, .edge = false },
        // EIP-3541: no code may start with 0xef.
        .{ .code = make ++ "RET", .payload = "0xef 0 MSTORE8 1 0 RETURN", .word = 0, .edge = false },
        .{ .code = make ++ "EXTCODESIZE RET", .payload = "0xef 1 MSTORE8 2 0 RETURN", .word = 2, .edge = false },
        // Context of the init code: no calldata, own address, the value.
        .{ .code = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 6 CREATE BALANCE RET", .payload = "CALLVALUE SELFBALANCE SUB @bad JUMPI CALLDATASIZE @bad JUMPI STOP :bad INVALID", .value = 9, .word = 6, .edge = false },
        .{ .code = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 10 CREATE RET", .payload = "STOP", .value = 9, .word = 0, .edge = false },
    });
}

test "CREATE2 addresses and collisions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "PUSH3 0x600035 0 MSTORE 3 29 RETURN";
    const init = try assemble(arena, text);
    var wants: std.ArrayList(c.Want) = .empty;
    var taken: std.ArrayList(c.Contract) = .empty;
    try wants.append(arena, .{ .code = make2 ++ "RET", .payload = text, .word = create2Address(c.target_base, 5, init), .edge = false });
    // The second creation at the same address fails and burns 63/64 of the gas.
    try wants.append(arena, .{ .code = make2 ++ "POP 5 CALLDATASIZE 0 0 CREATE2 RET", .payload = text, .word = 0, .edge = false });
    const states = [_]c.Contract{
        .{ .at = 0, .nonce = 1 },
        .{ .at = 0, .nonce = 0, .code = "STOP" },
        .{ .at = 0, .nonce = 0, .storage = &.{.{ .key = 3, .value = 4 }} },
        .{ .at = 0, .nonce = 0, .balance = 8 },
    };
    for (states, 0..) |state, i| for ([_]bool{ false, true }) |salted| {
        const self: u160 = @intCast(c.target_base + wants.items.len);
        var other = state;
        other.at = if (salted) create2Address(self, 5, init) else createAddress(self, 1);
        try taken.append(arena, other);
        // An account that only holds a balance is free and keeps the balance.
        const ok = if (salted) make2 ++ "BALANCE RET" else make ++ "BALANCE RET";
        const failed = if (salted) make2 ++ "RET" else make ++ "RET";
        try wants.append(arena, .{ .code = if (i == 3) ok else failed, .payload = text, .word = if (i == 3) 8 else 0, .edge = false });
    };
    // The nonce of the creator grows also when the creation fails, but not when it cannot start.
    try wants.append(arena, .{ .code = make ++ "POP 0 0 0 CREATE RET", .payload = "INVALID", .limit = 5_000_000, .edge = false, .word = createAddress(@intCast(c.target_base + wants.items.len), 2) });
    try wants.append(arena, .{ .code = "0 0 1 CREATE POP 0 0 0 CREATE RET", .edge = false, .word = createAddress(@intCast(c.target_base + wants.items.len), 1) });
    try c.checkAll(taken.items, wants.items);
}

test "size limits" {
    const oversize = gpu.types.Status.initcode_too_large;
    // Zero bytes are STOP: the init code succeeds and deploys nothing.
    try c.checkAll(&.{}, &.{
        .{ .code = "PUSH2 49152 0 0 CREATE EXTCODESIZE RET", .word = 0, .gas = 7 + 32000 + 2 * 1536 + 3 * 1536 + 1536 * 1536 / 512 + 100 + c.ret - 3, .edge = false },
        .{ .code = "PUSH2 49153 0 0 CREATE RET", .status = oversize },
        .{ .code = "0 PUSH2 49153 0 0 CREATE2 RET", .status = oversize },
        // Runtime code of 24576 bytes fits, one more byte does not.
        .{ .code = make ++ "EXTCODESIZE RET", .payload = "PUSH2 24576 0 RETURN", .limit = 8_000_000, .word = 24576, .edge = false },
        .{ .code = make ++ "RET", .payload = "PUSH2 24577 0 RETURN", .limit = 8_000_000, .word = 0, .edge = false },
        // The deposit costs 200 gas per byte. Without it the creation fails.
        .{ .code = make ++ "RET", .payload = "PUSH2 24576 0 RETURN", .limit = 4_000_000, .word = 0, .edge = false },
    });
}

test "a failed creation leaves the memory of the caller alone" {
    const fill = "PUSH32 0x1111111111111111111111111111111111111111111111111111111111111111 0 MSTORE ";
    const again = "PUSH32 0x2222222222222222222222222222222222222222222222222222222222222222 0 MSTORE ";
    const twos: u256 = 0x2222222222222222222222222222222222222222222222222222222222222222;
    const call = "32 0 32 0 0 4 GAS CALL POP ";
    // The init code reverts with 32 bytes of 0x33.
    const failing = "PUSH32 0x3333333333333333333333333333333333333333333333333333333333333333 0 MSTORE 32 0 REVERT";
    const load = "CALLDATASIZE 0 64 CALLDATACOPY ";
    const create = "CALLDATASIZE 64 0 CREATE POP ";
    const create2 = "9 CALLDATASIZE 64 0 CREATE2 POP ";
    const nested = [_]c.Contract{.{ .at = 0xaa, .code = fill ++ call ++ again ++ load ++ create ++ "0 MLOAD RET" }};
    const outer = "CALLDATASIZE 0 0 CALLDATACOPY 32 0 CALLDATASIZE 0 0 0xaa GAS CALL POP 0 MLOAD RET";
    try c.checkAll(&nested, &.{
        .{ .code = fill ++ call ++ again ++ load ++ create ++ "0 MLOAD RET", .payload = failing, .word = twos, .edge = false },
        .{ .code = fill ++ call ++ again ++ load ++ create2 ++ "0 MLOAD RET", .payload = failing, .word = twos, .edge = false },
        .{ .code = fill ++ call ++ again ++ load ++ create ++ "RETURNDATASIZE RET", .payload = failing, .word = 32, .edge = false },
        .{ .code = fill ++ call ++ again ++ load ++ create ++ "32 0 128 RETURNDATACOPY 128 MLOAD RET", .payload = failing, .word = twos + twos / 2, .edge = false },
        .{ .code = outer, .payload = failing, .word = twos, .edge = false },
    });
}

test "creation transactions" {
    const S = gpu.types.Status;
    try c.checkAll(&.{}, &.{
        .{ .create = true, .code = "STOP", .out = "" },
        .{ .create = true, .code = "" },
        .{ .create = true, .code = "PUSH3 0x600035 0 MSTORE 3 29 RETURN", .out = &.{ 0x60, 0, 0x35 }, .gas = 3 + 2 + 6 + 6 + 600 },
        .{ .create = true, .code = "3 0 REVERT", .status = .revert, .out = &.{ 0, 0, 0 } },
        .{ .create = true, .code = "INVALID", .status = .invalid_opcode },
        .{ .create = true, .code = "0xef 0 MSTORE8 1 0 RETURN", .status = S.code_prefix },
        .{ .create = true, .code = "PUSH2 24577 0 RETURN", .limit = 8_000_000, .status = S.code_too_large },
        .{ .create = true, .code = "PUSH2 1000 0 RETURN", .limit = 200_000, .status = .out_of_gas },
        .{ .create = true, .code = "7 1 SSTORE CALLVALUE 2 SSTORE", .value = 12 },
        .{ .create = true, .code = "CALLDATASIZE CODESIZE EQ RET", .status = .success },
        .{ .create = true, .code = "ADDRESS 1 SSTORE 1 0 LOG0 ORIGIN CALLER SUB 2 SSTORE", .logs = 1, .edge = false },
        // The new contract destroys itself: nothing is left of it.
        .{ .create = true, .code = "7 1 SSTORE 0xabc SELFDESTRUCT", .value = 12 },
        .{ .create = true, .code = "7 1 SSTORE ADDRESS SELFDESTRUCT", .value = 12 },
        .{ .create = true, .code = make ++ "0 0 0 CREATE RET", .edge = false },
    });
}

test "SELFDESTRUCT" {
    const world = [_]c.Contract{
        .{ .at = 0xd1, .code = "0xbeef SELFDESTRUCT", .balance = 40 },
        .{ .at = 0xd2, .code = "ADDRESS SELFDESTRUCT", .balance = 40 },
        .{ .at = 0xd3, .code = "0xbeef SELFDESTRUCT" },
        .{ .at = 0xd4, .code = "0xd1 SELFDESTRUCT", .balance = 40 },
        .{ .at = 0xd5, .code = "0 0 0 0 0 0xd1 GAS CALL 0 0 REVERT" },
    };
    const gone = "0xbeef SELFDESTRUCT";
    try c.checkAll(&world, &.{
        // An old account only pays out (EIP-6780). A new beneficiary costs 25000, but only with a balance.
        .{ .code = "0 0 0 0 0 0xd1 GAS CALL RET", .word = 1, .gas = 15 + 2600 + 3 + 5000 + 2600 + 25000 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 0 0xd2 GAS CALL RET", .word = 1, .gas = 15 + 2600 + 2 + 5000 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 0 0xd3 GAS CALL RET", .word = 1, .gas = 15 + 2600 + 3 + 5000 + 2600 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 0 0xd4 GAS CALL RET", .word = 1, .gas = 15 + 2600 + 3 + 5000 + 2600 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 0 0xd5 GAS CALL 0xbeef BALANCE ADD RET", .word = 0, .edge = false },
        .{ .code = "0 0 0 0 0 0xd1 GAS CALL POP 0xd1 EXTCODESIZE 0xbeef BALANCE ADD RET", .word = 44, .edge = false },
        // The code of a contract that destroyed itself runs until the transaction ends.
        .{ .code = make ++ "0 0 0 0 0 DUP6 GAS CALL 0 0 0 0 0 DUP7 GAS CALL ADD RET", .payload = "PUSH3 0x5aff00 0 MSTORE 2 29 RETURN", .word = 2, .edge = false },
        .{ .code = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 8 CREATE DUP1 BALANCE SWAP1 EXTCODESIZE ADD RET", .value = 9, .payload = gone, .word = 0, .edge = false },
        .{ .code = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 8 CREATE BALANCE RET", .value = 9, .payload = "ADDRESS SELFDESTRUCT", .word = 0, .edge = false },
        .{ .code = "0xbeef SELFDESTRUCT", .balance = 6, .limit = 3 + 5000 + 2600 + 24999, .status = .out_of_gas },
        .{ .code = "0xbeef SELFDESTRUCT", .balance = 6, .gas = 3 + 5000 + 2600 + 25000 },
    });
}
