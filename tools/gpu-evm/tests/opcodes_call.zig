//! Calls: results, return data, gas, context, static mode and rollback at every depth.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");

const print = std.fmt.allocPrint;
const Contract = c.Contract;

const world = [_]Contract{
    .{ .at = 0xa1, .code = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 RETURN", .balance = 100 },
    .{ .at = 0xa2, .code = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 REVERT" },
    .{ .at = 0xa3, .code = "INVALID" },
    .{
        .at = 0xa4,
        .code = "ADDRESS 0 MSTORE CALLER 32 MSTORE CALLVALUE 64 MSTORE CALLDATASIZE 96 MSTORE " ++
            "SELFBALANCE 128 MSTORE 160 0 RETURN",
        .balance = 1000,
    },
    .{ .at = 0xa5, .code = "STOP" },
    .{ .at = 0xa6, .code = "7 0 SSTORE" },
    .{ .at = 0xa7, .code = ":l @l JUMP" },
    .{ .at = 0xa8, .code = "GAS RET" },
    .{ .at = 0xa9, .nonce = 0, .balance = 5 },
    // Writes to its storage, to transient storage and a log, then does what the calldata says: 0 stop, 1 revert.
    .{ .at = 0xb1, .code = "7 1 SSTORE 8 2 TSTORE 1 0 LOG0 0 CALLDATALOAD @bad JUMPI STOP :bad 3 0 REVERT" },
    // Calls b1 with its own calldata after a write, then reverts.
    .{
        .at = 0xb2,
        .code = "5 1 SSTORE 32 0 0 CALLDATACOPY 0 0 32 0 0 0xb1 GAS CALL 2 SSTORE 1 0 LOG0 0 0 REVERT",
    },
    // The same without the revert.
    .{
        .at = 0xb3,
        .code = "5 1 SSTORE 32 0 0 CALLDATACOPY 0 0 32 0 0 0xb1 GAS CALL 2 SSTORE 1 0 LOG0",
    },
};
const word = "PUSH32 0x1111111122222222333333334444444455555555666666667777777788888888 0 MSTORE ";
const pattern: u256 = 0x1111111122222222333333334444444455555555666666667777777788888888;

test "results and return data" {
    try c.checkAll(&world, &.{
        .{ .code = "0 0 0 0 0 0xa5 GAS CALL RET", .word = 1, .gas = 15 + 2600 + c.ret },
        .{ .code = "0 0 0 0 0 0xa3 5000 CALL RET", .word = 0, .gas = 16 + 2600 + 5000 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 0 0xa7 5000 CALL RET", .word = 0, .gas = 16 + 2600 + 5000 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 0 0xa9 GAS CALL RET", .word = 1, .gas = 15 + 2600 + c.ret },
        .{ .code = "0 0 0 0 0 0xee GAS CALL RET", .word = 1, .gas = 15 + 2600 + c.ret },
        .{ .code = "0 0 0 0 0 0xa2 GAS CALL RET", .word = 0 },
        .{ .code = "0 0 0 0 0 0xa5 GAS CALL 0 0 0 0 0 0xa5 GAS CALL ADD RET", .word = 2, .gas = 33 + 2700 + c.ret },
        // The output goes to memory up to the requested length, the rest stays.
        .{ .code = word ++ "32 32 32 0 0 0xa1 GAS CALL POP 32 MLOAD RET", .word = pattern },
        .{ .code = word ++ "4 0 8 4 0 0xa1 GAS CALL POP 0 MLOAD RET", .word = pattern - 0x11111111 * (1 << 224) + 0x22222222 * (1 << 224) },
        .{ .code = word ++ "32 0 4 4 0 0xa1 GAS CALL POP 0 MLOAD RET", .word = pattern - 0x11111111 * (1 << 224) + 0x22222222 * (1 << 224) },
        .{ .code = word ++ "4 0 8 4 0 0xa2 GAS CALL POP 0 MLOAD RET", .word = pattern - 0x11111111 * (1 << 224) + 0x22222222 * (1 << 224) },
        .{ .code = word ++ "0 0 5 0 0 0xa1 GAS CALL POP RETURNDATASIZE RET", .word = 5 },
        .{ .code = word ++ "0 0 5 0 0 0xa2 GAS CALL POP RETURNDATASIZE RET", .word = 5 },
        // A call without output clears the return data.
        .{ .code = word ++ "0 0 5 0 0 0xa1 GAS CALL 0 0 0 0 0 0xa5 GAS CALL RETURNDATASIZE RET", .word = 0 },
        .{ .code = word ++ "0 0 5 0 0 0xa1 GAS CALL 0 0 0 0 0 0xa9 GAS CALL RETURNDATASIZE RET", .word = 0 },
        .{ .code = word ++ "0 0 5 0 0 0xa1 GAS CALL 0 0 0 0 0 0xa3 9 CALL RETURNDATASIZE RET", .word = 0 },
        .{ .code = word ++ "0 0 5 0 0 0xa1 GAS CALL 0 0 0 0 1 0xa5 GAS CALL RETURNDATASIZE RET", .word = 0, .edge = false },
        // The output area may grow the memory further than the input.
        .{ .code = "100 1 0 0 0 0xa5 GAS CALL MSIZE RET", .word = 128 },
        .{ .code = "0 0 100 1 0 0xa5 GAS CALL MSIZE RET", .word = 128 },
    });
}

test "gas of calls" {
    const room = 1_000_000;
    // Gas inside the callee when everything is asked for: all but one 64th, less 2 for GAS itself.
    const left = room - 17 - 2600 - 3;
    try c.checkAll(&world, &.{
        .{ .code = "32 0 0 0 0 0xa8 1000 CALL POP 0 MLOAD RET", .word = 998, .edge = false },
        .{ .code = "32 0 0 0 0 0xa8 GAS CALL POP 0 MLOAD RET", .word = (left + 1) - (left + 1) / 64 - 2, .edge = false },
        .{
            .code = "32 0 0 0 0 0xa8 PUSH32 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff CALL POP 0 MLOAD RET",
            .word = left - left / 64 - 2,
            .edge = false,
        },
        // Value: 9000, of which 2300 go to the callee. A new account costs 25000 more.
        .{ .code = "0 0 0 0 1 0xa5 0 CALL RET", .value = 9, .word = 1, .gas = 8 + 3 + 3 + 2 + 2600 + 9000 - 2300 + c.ret, .edge = false },
        .{ .code = "32 0 0 0 1 0xa8 0 CALL POP 0 MLOAD RET", .value = 9, .word = 2298, .edge = false },
        .{ .code = "32 0 0 0 1 0xa8 1000 CALL POP 0 MLOAD RET", .value = 9, .word = 3298, .edge = false },
        .{ .code = "0 0 0 0 1 0xee 0 CALL RET", .value = 9, .word = 1, .gas = 8 + 3 + 3 + 2 + 2600 + 9000 + 25000 - 2300 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 1 0xa9 0 CALL RET", .value = 9, .word = 1, .gas = 8 + 3 + 3 + 2 + 2600 + 9000 - 2300 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 1 0xee 0 CALLCODE RET", .value = 9, .word = 1, .gas = 8 + 3 + 3 + 2 + 2600 + 9000 - 2300 + c.ret, .edge = false },
        // The caller cannot pay: the call fails, the callee does not run, its gas comes back.
        .{ .code = "0 0 0 0 1 0xa3 5000 CALL RET", .word = 0, .gas = 8 + 3 + 3 + 3 + 2600 + 9000 - 2300 + c.ret, .edge = false },
        .{ .code = "0 0 0 0 1 0xa3 5000 CALLCODE RET", .word = 0, .edge = false },
        .{ .code = "0 0 0 0 1 0xa5 0 CALL RET", .limit = 16 + 2600 + 8999, .value = 9, .status = .out_of_gas },
        .{ .code = "0 0 0 0 0 0xa5 0 CALL RET", .limit = 15 + 2599, .status = .out_of_gas },
        .{ .code = "0 0 0 0 0 0xa5 0 CALL", .limit = 15 + 2600, .gas = 15 + 2600 },
    });
}

test "context of the four calls" {
    const self = c.target_base;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Row = struct { call: []const u8, words: [5]u256 };
    var wants: std.ArrayList(c.Want) = .empty;
    const rows = [_]Row{
        .{ .call = "160 0 3 0 2 0xa4 GAS CALL", .words = .{ 0xa4, 0, 2, 3, 1002 } },
        .{ .call = "160 0 3 0 2 0xa4 GAS CALLCODE", .words = .{ 0, 0, 2, 3, 9 } },
        .{ .call = "160 0 3 0 0xa4 GAS DELEGATECALL", .words = .{ 0, 1, 9, 3, 9 } },
        .{ .call = "160 0 3 0 0xa4 GAS STATICCALL", .words = .{ 0xa4, 0, 0, 3, 1000 } },
    };
    for (rows, 0..) |row, i| {
        var out: [160]u8 = undefined;
        for (row.words, 0..) |value, k| {
            var w = value;
            // 0 and 1 in the first two words stand for the recipient and the sender of the transaction.
            if (k < 2 and value < 2) w = (if (value == 0) self else c.sender_base) + i;
            std.mem.writeInt(u256, out[k * 32 ..][0..32], w, .big);
        }
        try wants.append(arena, .{
            .code = try print(arena, "{s} POP 160 0 RETURN", .{row.call}),
            .value = 9,
            .out = try arena.dupe(u8, &out),
            .edge = false,
        });
    }
    try c.checkAll(&world, wants.items);
}

const writers = [_][]const u8{
    "1 0 SSTORE",     "0 0 SSTORE",              "1 0 TSTORE",       "0 0 LOG0",     "1 0 0 LOG1",
    "1 2 0 0 LOG2",   "1 2 3 0 0 LOG3",          "1 2 3 4 0 0 LOG4", "0 0 0 CREATE", "0 0 0 0 CREATE2",
    "0 SELFDESTRUCT", "0 0 0 0 1 0xa5 GAS CALL",
};

test "static mode refuses every write, also in deeper frames" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var contracts: std.ArrayList(Contract) = .empty;
    var wants: std.ArrayList(c.Want) = .empty;
    try contracts.appendSlice(arena, &world);
    for (writers, 0..) |text, i| {
        const at: u160 = 0x1000 + i;
        try contracts.append(arena, .{ .at = at, .code = text, .balance = 10 });
        // A frame between the static call and the writer.
        const middle = try print(arena, "32 0 0 0 0 0x{x} GAS CALL RET", .{at});
        try contracts.append(arena, .{ .at = 0x2000 + i, .code = middle });
        const library = try print(arena, "32 0 0 0 0x{x} GAS DELEGATECALL RET", .{at});
        try contracts.append(arena, .{ .at = 0x3000 + i, .code = library });
        try wants.append(arena, .{
            .code = try print(arena, "0 0 0 0 0x{x} 50000 STATICCALL RET", .{at}),
            .word = 0,
            .gas = 8 + 3 + 3 + 2600 + 50000 + c.ret,
            .edge = false,
        });
        for ([_]u160{ 0x2000, 0x3000 }) |base| try wants.append(arena, .{
            .code = try print(arena, "32 0 0 0 0x{x} 90000 STATICCALL POP 0 MLOAD RET", .{base + i}),
            .word = 0,
            .edge = false,
        });
        // The same code works in an ordinary call.
        try wants.append(arena, .{
            .code = try print(arena, "0 0 0 0 0 0x{x} 90000 CALL RET", .{at}),
            .word = 1,
            .edge = false,
        });
    }
    // Reads and calls without value are fine. CALLCODE with value moves nothing.
    try contracts.append(arena, .{ .at = 0x4000, .code = "0 0 0 0 1 0xa5 GAS CALLCODE 0 SLOAD ADD 0 TLOAD ADD RET", .balance = 5 });
    try wants.append(arena, .{ .code = "32 0 0 0 0x4000 GAS STATICCALL POP 0 MLOAD RET", .word = 1, .edge = false });
    try c.checkAll(contracts.items, wants.items);
}

test "a failing frame takes back everything below it" {
    try c.checkAll(&world, &.{
        .{ .code = "0 0 0 0 0 0xb1 GAS CALL RET", .word = 1, .logs = 1, .edge = false },
        .{ .code = "1 0 MSTORE 0 0 32 0 0 0xb1 GAS CALL 1 0 LOG0 RET", .word = 0, .logs = 1, .edge = false },
        // The inner frame succeeds, the outer one reverts.
        .{ .code = "0 0 0 0 0 0xb2 GAS CALL RET", .word = 0, .logs = 0, .edge = false },
        .{ .code = "1 0 MSTORE 0 0 32 0 0 0xb2 GAS CALL RET", .word = 0, .logs = 0, .edge = false },
        .{ .code = "0 0 0 0 0 0xb3 GAS CALL RET", .word = 1, .logs = 2, .edge = false },
        // The inner frame reverts, the outer one goes on.
        .{ .code = "1 0 MSTORE 0 0 32 0 0 0xb3 GAS CALL RET", .word = 1, .logs = 1, .edge = false },
        .{ .code = "0 0 0 0 0 0xb3 GAS CALL INVALID", .status = .invalid_opcode, .logs = 0 },
        .{ .code = "0 0 0 0 0xb3 GAS DELEGATECALL POP 1 SLOAD 2 SLOAD ADD RET", .word = 6, .logs = 2, .edge = false },
        .{ .code = "0 0 0 0 0xb2 GAS DELEGATECALL POP 1 SLOAD 2 SLOAD ADD RET", .word = 0, .logs = 0, .edge = false },
        // Warm accounts of a reverted frame are cold again: b2 warms b1.
        .{ .code = "0 0 0 0 0 0xb2 GAS CALL POP GAS 0xb1 BALANCE GAS SWAP1 POP SWAP1 SUB RET", .word = 2605, .edge = false },
        .{ .code = "0 0 0 0 0 0xb3 GAS CALL POP GAS 0xb1 BALANCE GAS SWAP1 POP SWAP1 SUB RET", .word = 105, .edge = false },
    });
}

test "recursion until the gas is gone" {
    // Every level counts itself, calls itself and adds nothing. Depth is limited by the 63/64 rule.
    const caps: @import("opcodes_host.zig").Caps = .{ .lanes = 32, .frames = 600, .stack = 16384, .journal = 4096 };
    const down = "0 TLOAD 1 ADD 0 TSTORE 0 0 0 0 0 ADDRESS GAS CALL POP 0 TLOAD RET";
    const locals = "1 2 3 4 5 6 7 8 9 0 0 0 0 0 ADDRESS GAS CALL ADD ADD ADD ADD ADD ADD ADD ADD ADD RET";
    const memory = "MSIZE 64 MSTORE 32 0 96 0 0 ADDRESS GAS CALL POP 64 MLOAD MSIZE ADD RET";
    for (c.all_forks) |fork| try c.checkWith(fork, &world, &.{
        .{ .code = down, .edge = false },
        .{ .code = down, .limit = 10_000_000, .edge = false },
        .{ .code = locals, .limit = 10_000_000, .edge = false },
        .{ .code = memory, .limit = 2_000_000, .edge = false },
        .{ .code = "32 0 0 0 ADDRESS GAS DELEGATECALL 0 MLOAD ADD RET", .limit = 3_000_000, .edge = false },
    }, .{ .caps = caps });
}

test "calls between accounts with value" {
    const pay = [_]Contract{
        .{ .at = 0xc1, .code = "0 0 0 0 3 CALLER GAS CALL RET", .balance = 10 },
        .{ .at = 0xc2, .code = "0 0 0 0 11 CALLER GAS CALL RET", .balance = 10 },
        .{ .at = 0xc3, .code = "0 0 0 0 SELFBALANCE ADDRESS 5000 CALL 0 0 REVERT", .balance = 10 },
        .{ .at = 0xc4, .balance = std.math.maxInt(u256) - 3, .code = "STOP" },
        .{ .at = 0xc5, .balance = std.math.maxInt(u256) - 3 },
    };
    try c.checkAll(&pay, &.{
        .{ .code = "CALLVALUE @done JUMPI 32 0 0 0 0 0xc1 GAS CALL POP 0 MLOAD SELFBALANCE ADD RET :done STOP", .word = 4, .edge = false },
        .{ .code = "CALLVALUE @done JUMPI 32 0 0 0 0 0xc2 GAS CALL POP 0 MLOAD SELFBALANCE ADD RET :done STOP", .word = 0, .edge = false },
        .{ .code = "0 0 0 0 9 0xc3 GAS CALL SELFBALANCE ADD RET", .value = 9, .word = 9, .edge = false },
        .{ .code = "0 0 0 0 9 ADDRESS 5000 CALL SELFBALANCE ADD RET", .value = 9, .edge = false },
        .{ .code = "0 0 0 0 3 0xc4 GAS CALL RET", .value = 9, .word = 1, .edge = false },
        .{ .code = "0 0 0 0 3 0xc5 GAS CALL RET", .value = 9, .word = 1, .edge = false },
    });
}

test "precompiles as callees and as recipients" {
    const ripemd_abc: u256 = 0x8eb208f7e05d987a9b044a8e98c6b087f15a0bfc;
    const sha_empty: u256 = 0xe3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855;
    const abc = "PUSH3 0x616263 0 MSTORE ";
    try c.checkAll(&world, &.{
        .{ .code = word ++ "32 32 32 0 0 4 GAS CALL POP 32 MLOAD RET", .word = pattern, .edge = false },
        .{ .code = word ++ "0 0 33 0 0 4 GAS CALL POP RETURNDATASIZE RET", .word = 33, .edge = false },
        .{ .code = "0 0 0 0 0 4 GAS CALL RET", .word = 1, .gas = 15 + 100 + 15 + c.ret, .edge = false },
        .{ .code = "0 0 33 0 0 4 GAS CALL RET", .word = 1, .gas = 16 + 100 + 6 + 21 + c.ret - 3, .edge = false },
        .{ .code = "0 0 33 0 0 4 20 CALL RET", .word = 0, .edge = false },
        .{ .code = "0 0 33 0 0 4 21 CALL RET", .word = 1, .edge = false },
        .{ .code = "32 0 0 0 0 2 GAS CALL POP 0 MLOAD RET", .word = sha_empty, .edge = false },
        .{ .code = "32 0 0 0 0 2 59 CALL POP RETURNDATASIZE RET", .word = 0, .edge = false },
        .{ .code = "32 0 0 0 0 2 60 CALL POP RETURNDATASIZE RET", .word = 32, .edge = false },
        .{ .code = abc ++ "32 0 3 29 0 3 GAS CALL POP 0 MLOAD RET", .word = ripemd_abc, .edge = false },
        .{ .code = word ++ "32 32 32 0 4 GAS STATICCALL POP 32 MLOAD RET", .word = pattern, .edge = false },
        .{ .code = word ++ "32 32 32 0 4 GAS DELEGATECALL POP 32 MLOAD RET", .word = pattern, .edge = false },
        .{ .code = word ++ "32 32 32 0 1 4 GAS CALLCODE POP 32 MLOAD RET", .value = 3, .word = pattern, .edge = false },
        // An empty precompile account is new when it receives value.
        .{ .code = "0 0 0 0 1 4 GAS CALL RET", .value = 3, .word = 1, .gas = 16 + 100 + 9000 + 25000 - 2300 + 15 + c.ret, .edge = false },
        .{ .to = 4, .data = &.{ 1, 2, 3 }, .out = &.{ 1, 2, 3 }, .edge = false },
        .{ .to = 2, .word = sha_empty },
        .{ .to = 2, .value = 12, .word = sha_empty },
        .{ .to = 9, .data = &.{1}, .status = .precompile },
    });
    // From Prague on the calldata floor buys more gas than this.
    try c.check(.cancun, &.{}, &.{
        .{ .to = 4, .data = &.{ 1, 2, 3 }, .limit = 17, .status = .out_of_gas },
        .{ .to = 4, .data = &.{ 1, 2, 3 }, .limit = 18, .gas = 18, .out = &.{ 1, 2, 3 } },
    });
}
