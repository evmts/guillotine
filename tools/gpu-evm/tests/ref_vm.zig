//! What contracts see and what they leave behind: environment, logs, failure reasons, transient storage,
//! self-destruction, delegation, precompiles.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("ref_case.zig");

const types = gpu.types;
const expectEqual = std.testing.expectEqual;
const code = c.code;
const Arena = std.heap.ArenaAllocator;

/// Runs calls of `target` with the given code, one after the other.
fn runCode(arena: std.mem.Allocator, fork: types.Fork, program: []const u8, gas: []const u64) !gpu.diff.Execution {
    const txs = try arena.alloc(types.Transaction, gas.len);
    for (txs, gas, 0..) |*tx, limit, nonce| tx.* = c.call(nonce, c.target, limit);
    return c.run(arena, .{
        .fork = fork,
        .accounts = try arena.dupe(types.Account, &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .balance = 1000, .code = program },
        }),
        .txs = txs,
    });
}

fn word(output: []const u8, index: usize) u256 {
    return std.mem.readInt(u256, output[32 * index ..][0..32], .big);
}

test "the block and the transaction reach the contract" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const program = comptime code(.{
        .origin,      0,     .mstore, .gasprice,     0x20,  .mstore, .coinbase,   0x40,  .mstore, //
        .timestamp,   0x60,  .mstore, .number,       0x80,  .mstore, .prevrandao, 0xa0,  .mstore,
        .gaslimit,    0xc0,  .mstore, .chainid,      0xe0,  .mstore, .basefee,    0x100, .mstore,
        .blobbasefee, 0x120, .mstore, .selfbalance,  0x140, .mstore, .caller,     0x160, .mstore,
        .callvalue,   0x180, .mstore, .calldatasize, 0x1a0, .mstore,
    }) ++ code(.{
        0,     .calldataload, 0x1c0,      .mstore, 999, .blockhash, 0x1e0, .mstore, //
        998,   .blockhash,    0x200,      .mstore, 997, .blockhash, 0x220, .mstore,
        1000,  .blockhash,    0x240,      .mstore, 0,   .blobhash,  0x260, .mstore,
        0x280, 0,             .@"return",
    });
    var tx = c.call(0, c.target, 200_000);
    tx.kind = .dynamic_fee;
    tx.max_fee = 50;
    tx.priority_fee = 4;
    tx.value = 9;
    tx.data = "\xab\xcd";
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .balance = 1000, .code = program },
        },
        .txs = &.{tx},
    });
    const from = std.mem.readInt(u160, &c.sender, .big);
    const coinbase = std.mem.readInt(u160, &c.coinbase, .big);
    const first: u256 = @bitCast(@as([32]u8, @splat(0xaa)));
    const second: u256 = @bitCast(@as([32]u8, @splat(0xbb)));
    const wanted = [_]u256{
        from, 11,   coinbase, 1_700_000_000, 1000,          0x1234, 60_000_000, 1, 7, 3, //
        1009, from, 9,        2,             0xabcd << 240, first,  second,     0, 0, 0,
    };
    try expectEqual(types.Status.success, done.receipts[0].status);
    for (wanted, 0..) |value, i| {
        errdefer std.debug.print("word {d}\n", .{i});
        try expectEqual(value, word(done.receipts[0].output, i));
    }
}

test "logs keep their order, topics and data, and vanish with a revert" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const inner: types.Address = @splat(0x44);
    const inner_word = 0x4444444444444444444444444444444444444444;
    // Two logs, then a call that logs and reverts, then a log with four topics.
    const outer = code(.{
        0xaabbcc, 0,     .mstore, 3,          29,   .log0, //
        1,        0,     0,       .log1,      0,    0,
        0,        0,     0,       inner_word, .gas, .call,
        .pop,     4,     3,       2,          1,    32,
        0,        .log4,
    });
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .code = outer },
            .{ .address = inner, .code = code(.{ 7, 0, 0, .log1, 0, 0, .revert }) },
        },
        .txs = &.{ c.call(0, c.target, 200_000), c.call(1, inner, 200_000), c.call(2, inner, 21_300) },
    });
    const logs = done.receipts[0].logs;
    try expectEqual(3, logs.len);
    try std.testing.expectEqualSlices(u8, "\xaa\xbb\xcc", logs[0].data);
    try expectEqual(0, logs[0].topics.len);
    try std.testing.expectEqualSlices(u256, &.{1}, logs[1].topics);
    try std.testing.expectEqualSlices(u256, &.{ 1, 2, 3, 4 }, logs[2].topics);
    try expectEqual(32, logs[2].data.len);
    try expectEqual(c.target, logs[2].address);
    try expectEqual(types.Status.revert, done.receipts[1].status);
    try expectEqual(0, done.receipts[1].logs.len);
    try expectEqual(types.Class.halt, done.receipts[2].status.class());
}

test "every way to end has its status" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const End = struct { program: []const u8, gas: u64 = 100_000, status: types.Status, used: u64 };
    const ends = [_]End{
        .{ .program = code(.{.stop}), .status = .success, .used = 21_000 },
        .{ .program = code(.{ 0, 0, .@"return" }), .status = .success, .used = 21_004 },
        .{ .program = code(.{ 0, 0, .revert }), .status = .revert, .used = 21_004 },
        // A revert that uses exactly the gas limit is still a revert.
        .{ .program = code(.{ 0, 0, .revert }), .gas = 21_004, .status = .revert, .used = 21_004 },
        .{ .program = code(.{ 0, 0, .revert }), .gas = 21_003, .status = .out_of_gas, .used = 21_003 },
        .{ .program = code(.{.invalid}), .status = .invalid_opcode, .used = 100_000 },
        .{ .program = "\x0c", .status = .invalid_opcode, .used = 100_000 },
        .{ .program = code(.{ 3, .jump }), .status = .invalid_jump, .used = 100_000 },
        .{ .program = code(.{ 1, 5, .jumpi, .stop, .jumpdest }), .status = .invalid_jump, .used = 100_000 },
        .{ .program = code(.{.pop}), .status = .stack_underflow, .used = 100_000 },
        .{ .program = code(.{ .jumpdest, 0, 0, .jump }), .status = .stack_overflow, .used = 100_000 },
        .{ .program = code(.{ 1, 0, 0, .returndatacopy }), .status = .returndata_oob, .used = 100_000 },
    };
    for (ends, 0..) |end, i| {
        const done = try runCode(arena.allocator(), .osaka, end.program, &.{end.gas});
        errdefer std.debug.print("end {d}: {any}\n", .{ i, done.receipts[0] });
        try std.testing.expect(gpu.diff.sameStatus(end.status, done.receipts[0].status));
        try expectEqual(end.used, done.receipts[0].gas_used);
    }
}

test "transient storage lives for one transaction" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    // Returns the old value of transient slot 0 and stores 5.
    const program = code(.{ 0, .tload, 0, .mstore, 5, 0, .tstore, 0, .tload, 32, .mstore, 64, 0, .@"return" });
    const done = try runCode(arena.allocator(), .osaka, program, &.{ 100_000, 100_000 });
    for (done.receipts) |receipt| {
        try expectEqual(0, word(receipt.output, 0));
        try expectEqual(5, word(receipt.output, 1));
    }
}

test "CLZ exists from Osaka" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const program = code(.{ 1, .clz, 0, .mstore, 32, 0, .@"return" });
    // Even with no gas after PUSH1, an inactive opcode is invalid.
    const tight = code(.{ 2, .clz, .stop });
    for ([_]types.Fork{ .cancun, .prague, .osaka }) |fork| {
        const result = try runCode(arena.allocator(), fork, tight, &.{ 21_003, 21_007, 21_008 });
        for (result.receipts, 0..) |item, i| {
            if (fork != .osaka) {
                try expectEqual(types.Status.invalid_opcode, item.status);
            } else if (i == 2) {
                try expectEqual(types.Status.success, item.status);
            } else {
                // Serial Guillotine can report a generic halt for exhausted gas.
                try std.testing.expect(gpu.diff.sameStatus(.out_of_gas, item.status));
            }
            try expectEqual(([_]u64{ 21_003, 21_007, 21_008 })[i], item.gas_used);
        }
    }
    const prague = try runCode(arena.allocator(), .prague, program, &.{100_000});
    try expectEqual(types.Status.invalid_opcode, prague.receipts[0].status);
    const osaka = try runCode(arena.allocator(), .osaka, program, &.{100_000});
    try expectEqual(255, word(osaka.receipts[0].output, 0));
    try expectEqual(21_000 + 3 + 5 + 2 + 3 + 3 + 3 + 2, osaka.receipts[0].gas_used);
}

test "self-destruction moves the balance and deletes only new contracts" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const beneficiary = 0x2222222222222222222222222222222222222222;
    const suicide = code(.{ beneficiary, .selfdestruct });
    // A creation whose init code destroys the contract, one with itself as beneficiary.
    var fresh = c.call(1, null, 200_000);
    fresh.value = 50;
    fresh.data = suicide;
    var burnt = c.call(2, null, 200_000);
    burnt.value = 60;
    burnt.data = code(.{ .address, .selfdestruct });
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{
                .address = c.target,
                .nonce = 1,
                .balance = 1000,
                .code = suicide,
                .storage = &.{.{ .key = 1, .value = 2 }},
            },
        },
        .txs = &.{ c.call(0, c.target, 100_000), fresh, burnt },
    });
    for (done.receipts) |receipt| try expectEqual(types.Status.success, receipt.status);
    try expectEqual(1050, c.balance(done.state, c.other));
    const kept = c.account(done.state, c.target).?;
    try expectEqual(0, kept.balance);
    try expectEqual(2, c.slot(done.state, c.target, 1));
    try expectEqual(suicide.len, kept.code.len);
    // Sender, target, beneficiary and coinbase. Both new contracts are gone, the 60 are burnt.
    try expectEqual(4, done.state.len);
    const gas = done.receipts[0].gas_used + done.receipts[1].gas_used + done.receipts[2].gas_used;
    try expectEqual(c.rich - gas * 10 - 110, c.balance(done.state, c.sender));
}

test "a delegated account runs the code of the delegate from Prague" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const delegate: types.Address = @splat(0x44);
    // Stores the caller, returns its own address and code size.
    const store = comptime code(.{ .caller, 1, .sstore, .address, 0, .mstore });
    const program = store ++ comptime code(.{ .address, .extcodesize, 32, .mstore, 64, 0, .@"return" });
    const accounts = [_]types.Account{
        .{ .address = c.sender, .balance = c.rich },
        .{ .address = c.target, .nonce = 1, .code = "\xef\x01\x00" ++ delegate },
        .{ .address = delegate, .nonce = 1, .code = program },
    };
    const txs = [_]types.Transaction{c.call(0, c.target, 100_000)};
    const prague = try c.run(arena.allocator(), .{ .fork = .prague, .accounts = &accounts, .txs = &txs });
    try expectEqual(types.Status.success, prague.receipts[0].status);
    try expectEqual(std.mem.readInt(u160, &c.target, .big), word(prague.receipts[0].output, 0));
    try expectEqual(23, word(prague.receipts[0].output, 1));
    try expectEqual(std.mem.readInt(u160, &c.sender, .big), c.slot(prague.state, c.target, 1));
    const cancun = try c.run(arena.allocator(), .{ .fork = .cancun, .accounts = &accounts, .txs = &txs });
    try expectEqual(types.Class.halt, cancun.receipts[0].status.class());
}

test "a delegated account may send transactions" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const accounts = [_]types.Account{
        .{ .address = c.sender, .balance = c.rich, .code = "\xef\x01\x00" ++ c.other },
    };
    const txs = [_]types.Transaction{c.call(0, c.other, 21_000)};
    const prague = try c.run(arena.allocator(), .{ .fork = .prague, .accounts = &accounts, .txs = &txs });
    try expectEqual(types.Status.success, prague.receipts[0].status);
    const cancun = try c.run(arena.allocator(), .{ .fork = .cancun, .accounts = &accounts, .txs = &txs });
    try expectEqual(types.Status.bad_sender, cancun.receipts[0].status);
}

/// Forwards its calldata without the first two bytes to the precompile that they name. Returns the success
/// flag, the size of the return data and its first 64 bytes.
const forward = code(.{
    2,    .calldatasize, .sub,  .dup1, 2,          0x100,   .calldatacopy, //
    0x40, 0x40,          .dup3, 0x100, 0,          0,       .calldataload,
    240,  .shr,          .gas,  .call, 0,          .mstore, .returndatasize,
    0x20, .mstore,       0x80,  0,     .@"return",
});

test "precompiles agree on all forks, with and without enough input" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(7);
    var txs: std.ArrayList(types.Transaction) = .empty;
    for ([_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 0x100, 0x101 }) |number| {
        for ([_]usize{ 0, 1, 64, 96, 128, 160, 192, 213, 256, 288, 384 }) |size| {
            const data = try arena.allocator().alloc(u8, 2 + size);
            std.mem.writeInt(u16, data[0..2], number, .big);
            // Small numbers are valid points and scalars more often than random bytes.
            for (data[2..], 0..) |*byte, i| byte.* = if (i % 32 == 31) prng.random().uintLessThan(u8, 4) else 0;
            var tx = c.call(txs.items.len, c.target, 1_000_000);
            tx.data = data;
            try txs.append(arena.allocator(), tx);
        }
    }
    const accounts = [_]types.Account{
        .{ .address = c.sender, .balance = c.rich },
        .{ .address = c.target, .code = forward },
    };
    for ([_]types.Fork{ .cancun, .prague, .osaka }) |fork| {
        const done = try c.run(arena.allocator(), .{ .fork = fork, .accounts = &accounts, .txs = txs.items });
        for (done.receipts) |receipt| try expectEqual(types.Status.success, receipt.status);
    }
}

test "a chain of calls reaches depth 1024 and not further" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    // Counts in slot 0 how many frames started, then calls itself with all gas.
    const program = code(.{ 0, .sload, 1, .add, 0, .sstore, 0, 0, 0, 0, 0, .address, .gas, .call, .stop });
    var block = c.block;
    block.gas_limit = 1 << 40;
    var tx = c.call(0, c.target, 1 << 40);
    tx.max_fee = 7;
    const done = try c.run(arena.allocator(), .{
        // MinimalEvm refuses the last level: `nestingExhausted` counts the outermost frame.
        .except = &.{.minimal},
        .fork = .prague,
        .block = block,
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .code = program },
        },
        .txs = &.{tx},
    });
    try expectEqual(types.Status.success, done.receipts[0].status);
    try expectEqual(1025, c.slot(done.state, c.target, 0));
}

test "nested CALL failure preserves the parent balance before the next instruction" {
    // Seed 320007622. Return the CALL success bit and the parent's SELFBALANCE.
    const recipient = 0x2222222222222222222222222222222222222222;
    const program = code(.{
        0, 0, 0, 0, 54, recipient, 10_000, .call, 0, .mstore, .selfbalance, 32, .mstore, 64, 0, .@"return",
    });
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]types.Fork{ .cancun, .prague, .osaka }) |fork| {
        for ([_]u256{ 53, 54, 55 }) |room| {
            const initial = std.math.maxInt(u256) - room;
            const sent: u256 = if (room >= 54) 54 else 0;
            const done = try c.run(arena.allocator(), .{
                .fork = fork,
                .accounts = &.{
                    .{ .address = c.sender, .balance = c.rich },
                    .{ .address = c.target, .balance = 54, .code = program },
                    .{ .address = c.other, .balance = initial },
                },
                .txs = &.{c.call(0, c.target, 100_000)},
            });
            const receipt = done.receipts[0];
            try expectEqual(types.Status.success, receipt.status);
            try expectEqual(64, receipt.output.len);
            try expectEqual(@as(u256, @intFromBool(sent != 0)), word(receipt.output, 0));
            try expectEqual(54 - sent, word(receipt.output, 1));
            try expectEqual(54 - sent, c.balance(done.state, c.target));
            try expectEqual(initial + sent, c.balance(done.state, c.other));
        }
    }
}
