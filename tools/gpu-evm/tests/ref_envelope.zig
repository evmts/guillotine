//! Transaction envelope: validation, fees, intrinsic gas, refunds, creation.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("ref_case.zig");

const types = gpu.types;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const code = c.code;

const Arena = std.heap.ArenaAllocator;

fn arenaInit() Arena {
    return .init(std.testing.allocator);
}

test "a transfer pays the recipient and the coinbase and burns the base fee" {
    var arena = arenaInit();
    defer arena.deinit();
    var tx = c.call(0, c.other, 30_000);
    tx.value = 5;
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{.{ .address = c.sender, .balance = c.rich }},
        .txs = &.{tx},
    });
    try expectEqual(types.Status.success, done.receipts[0].status);
    try expectEqual(21_000, done.receipts[0].gas_used);
    try expectEqual(c.rich - 21_000 * 10 - 5, c.balance(done.state, c.sender));
    try expectEqual(1, c.account(done.state, c.sender).?.nonce);
    try expectEqual(5, c.balance(done.state, c.other));
    try expectEqual(21_000 * 3, c.balance(done.state, c.coinbase));
}

test "the tip of a dynamic fee is limited by the maximum fee" {
    var arena = arenaInit();
    defer arena.deinit();
    var txs: [3]types.Transaction = undefined;
    for (&txs, [_]u256{ 100, 8, 7 }, [_]u256{ 2, 5, 7 }, 0..) |*tx, max, priority, nonce| {
        tx.* = c.call(nonce, c.other, 21_000);
        tx.kind = .dynamic_fee;
        tx.max_fee = max;
        tx.priority_fee = priority;
    }
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{.{ .address = c.sender, .balance = c.rich }},
        .txs = &txs,
    });
    // Effective prices 9, 8 and 7, tips 2, 1 and 0. The recipient is touched and stays empty.
    try expectEqual(c.rich - 21_000 * (9 + 8 + 7), c.balance(done.state, c.sender));
    try expectEqual(21_000 * 3, c.balance(done.state, c.coinbase));
    try expectEqual(null, c.account(done.state, c.other));
}

test "every invalid transaction has its reason and changes nothing" {
    var arena = arenaInit();
    defer arena.deinit();
    const contract: types.Address = @splat(0x44);
    const last: types.Address = @splat(0x55);
    const accounts = [_]types.Account{
        .{ .address = c.sender, .nonce = 5, .balance = 21_000 * 10 },
        .{ .address = c.other, .nonce = 5, .balance = c.rich },
        .{ .address = contract, .nonce = 1, .balance = c.rich, .code = code(.{.stop}) },
        .{ .address = last, .nonce = std.math.maxInt(u64), .balance = c.rich },
    };
    const good: types.Transaction = c.call(5, c.other, 21_000);
    const from_rich = with(c.call(5, c.sender, 21_000), .{ .from = c.other });
    const list: []const types.Access = &.{.{ .address = c.other }};
    const Fault = struct { tx: types.Transaction, status: types.Status };
    const faults = [_]Fault{
        .{ .tx = with(good, .{ .nonce = 4 }), .status = .bad_nonce },
        .{ .tx = with(good, .{ .nonce = 6 }), .status = .bad_nonce },
        .{ .tx = with(good, .{ .value = 1 }), .status = .bad_balance },
        .{ .tx = with(good, .{ .gas_limit = 20_999 }), .status = .bad_intrinsic },
        .{ .tx = with(from_rich, .{ .data = "\x00" }), .status = .bad_intrinsic },
        .{ .tx = with(from_rich, .{ .to = null }), .status = .bad_intrinsic },
        .{ .tx = with(from_rich, .{ .max_fee = 6 }), .status = .bad_fee },
        .{ .tx = with(from_rich, .{ .kind = .dynamic_fee, .max_fee = 6 }), .status = .bad_fee },
        .{ .tx = with(from_rich, .{ .kind = .dynamic_fee, .priority_fee = 11 }), .status = .bad_tip },
        .{ .tx = with(from_rich, .{ .from = contract, .nonce = 1 }), .status = .bad_sender },
        .{ .tx = with(from_rich, .{ .gas_limit = (1 << 24) + 1 }), .status = .bad_gas_cap },
        .{ .tx = with(from_rich, .{ .from = last, .nonce = std.math.maxInt(u64) }), .status = .bad_nonce_max },
        .{ .tx = with(from_rich, .{ .access_list = list, .gas_limit = 90_000 }), .status = .bad_type },
        .{
            .tx = with(from_rich, .{ .to = null, .gas_limit = 5_000_000, .data = &(@as([49_153]u8, @splat(0))) }),
            .status = .bad_initcode,
        },
        .{ .tx = with(from_rich, .{ .kind = .blob }), .status = .unsupported_tx },
        .{ .tx = with(from_rich, .{ .kind = .set_code }), .status = .unsupported_tx },
    };
    var txs: [faults.len]types.Transaction = undefined;
    for (&txs, faults) |*tx, fault| tx.* = fault.tx;
    const done = try c.run(arena.allocator(), .{ .accounts = &accounts, .txs = &txs });
    for (faults, done.receipts, 0..) |fault, receipt, i| {
        errdefer std.debug.print("fault {d}: wanted {t}, got {any}\n", .{ i, fault.status, receipt.status });
        try expectEqual(fault.status, receipt.status);
        try expectEqual(0, receipt.gas_used);
    }
    const before = try gpu.diff.normalize(arena.allocator(), &accounts);
    try c.agree(.serial, .{ .state = before }, .{ .state = done.state });
}

/// A copy of a transaction with some fields replaced.
fn with(tx: types.Transaction, changes: anytype) types.Transaction {
    var out = tx;
    inline for (comptime std.meta.fieldNames(@TypeOf(changes))) |name| @field(out, name) = @field(changes, name);
    return out;
}

test "the block gas limit bounds every transaction alone" {
    var arena = arenaInit();
    defer arena.deinit();
    var block = c.block;
    block.gas_limit = 50_000;
    const done = try c.run(arena.allocator(), .{
        .block = block,
        .accounts = &.{.{ .address = c.sender, .balance = c.rich }},
        .txs = &.{ c.call(0, c.other, 50_001), c.call(0, c.other, 50_000), c.call(1, c.other, 50_000) },
    });
    try expectEqual(types.Status.bad_block_gas, done.receipts[0].status);
    try expectEqual(types.Status.success, done.receipts[1].status);
    try expectEqual(types.Status.success, done.receipts[2].status);
}

test "the gas limit cap applies from Osaka" {
    var arena = arenaInit();
    defer arena.deinit();
    const txs = [_]types.Transaction{c.call(0, c.other, (1 << 24) + 1)};
    const accounts = [_]types.Account{.{ .address = c.sender, .balance = c.rich }};
    for ([_]types.Fork{ .cancun, .prague, .osaka }) |fork| {
        const done = try c.run(arena.allocator(), .{ .fork = fork, .accounts = &accounts, .txs = &txs });
        const want: types.Status = if (fork == .osaka) .bad_gas_cap else .success;
        try expectEqual(want, done.receipts[0].status);
    }
}

test "the balance has to cover the whole gas limit at the maximum fee and the value" {
    var arena = arenaInit();
    defer arena.deinit();
    var tx = c.call(0, c.other, 30_000);
    tx.kind = .dynamic_fee;
    tx.max_fee = 100;
    tx.value = 17;
    const need = 30_000 * 100 + 17;
    for ([_]u256{ need - 1, need }, [_]types.Status{ .bad_balance, .success }) |have, status| {
        const done = try c.run(arena.allocator(), .{
            .accounts = &.{.{ .address = c.sender, .balance = have }},
            .txs = &.{tx},
        });
        try expectEqual(status, done.receipts[0].status);
    }
}

test "calldata costs its tokens, from Prague at least the floor" {
    var arena = arenaInit();
    defer arena.deinit();
    var tx = c.call(0, c.target, 100_000);
    tx.data = "\x00\x00\x00\x01\x02";
    for ([_]types.Fork{ .cancun, .prague, .osaka }, [_]u64{ 21_044, 21_110, 21_110 }) |fork, gas| {
        const done = try c.run(arena.allocator(), .{
            .fork = fork,
            .accounts = &.{
                .{ .address = c.sender, .balance = c.rich },
                .{ .address = c.target, .code = code(.{.stop}) },
            },
            .txs = &.{tx},
        });
        try expectEqual(gas, done.receipts[0].gas_used);
        try expectEqual(gas * 3, c.balance(done.state, c.coinbase));
    }
}

test "an access list costs gas and makes the first access warm" {
    var arena = arenaInit();
    defer arena.deinit();
    // SLOAD of slot 1 and BALANCE of 0x22..22: warm 100 each.
    const program = code(.{ 1, .sload, 0x2222222222222222222222222222222222222222, .balance, .stop });
    var tx = c.call(0, c.target, 100_000);
    const accounts = [_]types.Account{
        .{ .address = c.sender, .balance = c.rich },
        .{ .address = c.target, .code = program },
    };
    const cold = try c.run(arena.allocator(), .{ .accounts = &accounts, .txs = &.{tx} });
    try expectEqual(21_000 + 3 + 2100 + 3 + 2600, cold.receipts[0].gas_used);
    tx.kind = .access_list;
    tx.access_list = &.{ .{ .address = c.target, .keys = &.{ 1, 2 } }, .{ .address = c.other } };
    const warm = try c.run(arena.allocator(), .{ .accounts = &accounts, .txs = &.{tx} });
    try expectEqual(21_000 + 2 * 2400 + 2 * 1900 + 3 + 100 + 3 + 100, warm.receipts[0].gas_used);
}

test "refunds are capped at a fifth of the gas" {
    var arena = arenaInit();
    defer arena.deinit();
    // Clears four slots: 4 * (3 + 2 + 5000) - refunds of 4 * 4800.
    const program = code(.{ .push0, 1, .sstore, .push0, 2, .sstore, .push0, 3, .sstore, .push0, 4, .sstore });
    const slots = [_]types.Slot{
        .{ .key = 1, .value = 9 },
        .{ .key = 2, .value = 9 },
        .{ .key = 3, .value = 9 },
        .{ .key = 4, .value = 9 },
        .{ .key = 5, .value = 9 },
    };
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .code = program, .storage = &slots },
        },
        .txs = &.{c.call(0, c.target, 100_000)},
    });
    const spent = 21_000 + 4 * (2 + 3 + 5000);
    try expectEqual(spent / 5, done.receipts[0].gas_refund);
    try expectEqual(spent - spent / 5, done.receipts[0].gas_used);
    try expectEqual(1, c.account(done.state, c.target).?.storage.len);
    try expectEqual(9, c.slot(done.state, c.target, 5));
}

test "a refund below the cap is paid in full" {
    var arena = arenaInit();
    defer arena.deinit();
    const program = code(.{ .push0, 1, .sstore });
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .code = program, .storage = &.{.{ .key = 1, .value = 9 }} },
        },
        .txs = &.{c.call(0, c.target, 100_000)},
    });
    try expectEqual(4800, done.receipts[0].gas_refund);
    try expectEqual(21_000 + 5005 - 4800, done.receipts[0].gas_used);
}

test "creation derives the address, charges the deposit and stores the code" {
    var arena = arenaInit();
    defer arena.deinit();
    const creator = gpu.fuzz.case.hex("6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0").*;
    const first = gpu.fuzz.case.hex("cd234a471b72ba2f1ccf0a70fcaba648a5eecd8d").*;
    const second = gpu.fuzz.case.hex("343c43a37d37dff08ae8c4a11544c718abb4fcf8").*;
    // Returns the three bytes 0x600700 as code and keeps the value.
    const init = code(.{ 0x600700, .push0, .mstore, 3, 29, .@"return" });
    var tx: types.Transaction = .{ .from = creator, .to = null, .gas_limit = 200_000, .max_fee = 10, .data = init };
    tx.value = 77;
    var again = tx;
    again.nonce = 1;
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{.{ .address = creator, .balance = c.rich }},
        .txs = &.{ tx, again },
    });
    try expectEqual(first, done.receipts[0].created.?);
    try expectEqual(second, done.receipts[1].created.?);
    const made = c.account(done.state, first).?;
    try std.testing.expectEqualSlices(u8, "\x60\x07\x00", made.code);
    try expectEqual(1, made.nonce);
    try expectEqual(77, made.balance);
    var data_gas: u64 = 0;
    for (init) |byte| data_gas += if (byte == 0) 4 else 16;
    // PUSH3, PUSH0, MSTORE with one word, two PUSH1, and 200 gas per byte of code.
    const run_gas = 3 + 2 + 3 + 3 + 3 + 3 + 3 * 200;
    try expectEqual(53_000 + 2 + data_gas + run_gas, done.receipts[0].gas_used);
}

test "failed creations leave nothing but the nonce and the fee" {
    var arena = arenaInit();
    defer arena.deinit();
    const inits = [_][]const u8{
        code(.{ 0xef, .push0, .mstore8, 1, .push0, .@"return" }), // EIP-3541
        code(.{ 24_577, .push0, .@"return" }), // EIP-170
        code(.{ .push0, .push0, .revert }),
        code(.{.invalid}),
        code(.{ 24_576, .push0, .@"return" }), // not enough gas for the deposit
    };
    const statuses = [_]types.Class{ .halt, .halt, .revert, .halt, .halt };
    var txs: [inits.len]types.Transaction = undefined;
    for (&txs, inits, 0..) |*tx, init, nonce| {
        tx.* = with(c.call(nonce, null, 200_000), .{ .data = init, .value = 1 });
    }
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{.{ .address = c.sender, .balance = c.rich }},
        .txs = &txs,
    });
    var gas: u64 = 0;
    for (done.receipts, statuses) |receipt, class| {
        try expectEqual(class, receipt.status.class());
        try expectEqual(null, receipt.created);
        if (class == .halt) try expectEqual(200_000, receipt.gas_used);
        gas += receipt.gas_used;
    }
    try expectEqual(2, done.state.len);
    try expectEqual(5, c.account(done.state, c.sender).?.nonce);
    try expectEqual(c.rich - gas * 10, c.balance(done.state, c.sender));
}

test "creation fails on an account with a nonce, code or storage, but not with a balance" {
    var arena = arenaInit();
    defer arena.deinit();
    const creator = gpu.fuzz.case.hex("6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0").*;
    const place = gpu.fuzz.case.hex("cd234a471b72ba2f1ccf0a70fcaba648a5eecd8d").*;
    const tx: types.Transaction = .{ .from = creator, .to = null, .gas_limit = 100_000, .max_fee = 10, .data = "\x00" };
    const taken = [_]types.Account{
        .{ .address = place, .nonce = 1 },
        .{ .address = place, .code = "\x00" },
        .{ .address = place, .storage = &.{.{ .key = 1, .value = 1 }} },
        .{ .address = place, .balance = 3 },
    };
    for (taken, 0..) |account, i| {
        const done = try c.run(arena.allocator(), .{
            .accounts = &.{ .{ .address = creator, .balance = c.rich }, account },
            .txs = &.{tx},
        });
        if (i == 3) {
            try expectEqual(types.Status.success, done.receipts[0].status);
            try expectEqual(place, done.receipts[0].created.?);
            try expectEqual(3, c.balance(done.state, place));
        } else {
            try expectEqual(types.Class.halt, done.receipts[0].status.class());
            try expectEqual(100_000, done.receipts[0].gas_used);
            const want = [_]types.Account{account};
            try c.agree(.serial, .{ .state = &want }, .{ .state = &.{c.account(done.state, place).?} });
        }
    }
}

test "transactions see the effects of earlier ones and skip invalid ones" {
    var arena = arenaInit();
    defer arena.deinit();
    // Adds one to slot 0 and returns the new value.
    const counter = code(.{ .push0, .sload, 1, .add, .dup1, .push0, .sstore, .push0, .mstore, 32, .push0, .@"return" });
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .code = counter },
        },
        .txs = &.{
            c.call(0, c.target, 100_000),
            c.call(0, c.target, 100_000),
            c.call(1, c.target, 100_000),
            c.call(5, c.target, 100_000),
            c.call(2, c.target, 100_000),
        },
    });
    const wanted = [_]?u8{ 1, null, 2, null, 3 };
    for (done.receipts, wanted) |receipt, want| {
        const value = want orelse {
            try expectEqual(types.Status.bad_nonce, receipt.status);
            continue;
        };
        try expectEqual(32, receipt.output.len);
        try expectEqual(value, receipt.output[31]);
    }
    try expectEqual(3, c.slot(done.state, c.target, 0));
}

test "sender, recipient and coinbase may be the same account" {
    var arena = arenaInit();
    defer arena.deinit();
    var tx = c.call(0, c.sender, 21_000);
    tx.value = 9;
    var block = c.block;
    block.coinbase = c.sender;
    const done = try c.run(arena.allocator(), .{
        .block = block,
        .accounts = &.{.{ .address = c.sender, .balance = c.rich }},
        .txs = &.{tx},
    });
    try expectEqual(types.Status.success, done.receipts[0].status);
    try expectEqual(c.rich - 21_000 * 7, c.balance(done.state, c.sender));
    try expect(done.state.len == 1);
}

test "gas prepayment and reimbursement can exceed 128 bits" {
    var arena = arenaInit();
    defer arena.deinit();
    const boundary = std.math.maxInt(u128) / 100_000;
    for ([_]types.Fork{ .cancun, .prague, .osaka }) |fork| {
        for ([_]u256{ boundary, boundary + 1, 1 << 120, std.math.maxInt(u128) }) |price| {
            var tx = c.call(0, c.other, 100_000);
            tx.max_fee = price;
            const funds = price * tx.gas_limit;
            var extra = tx;
            extra.value = 1;
            const done = try c.run(arena.allocator(), .{
                .fork = fork,
                .accounts = &.{.{ .address = c.sender, .balance = funds }},
                .txs = &.{ extra, tx },
            });
            try expectEqual(types.Status.bad_balance, done.receipts[0].status);
            try expectEqual(types.Status.success, done.receipts[1].status);
            try expectEqual(1, c.account(done.state, c.sender).?.nonce);
            try expectEqual(price * 79_000, c.balance(done.state, c.sender));
            try expectEqual((price - c.block.base_fee) * 21_000, c.balance(done.state, c.coinbase));
        }
    }
}
