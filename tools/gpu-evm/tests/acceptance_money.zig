//! Acceptance tests of balances: credits and payments that commute, readers in between, the coinbase.
const std = @import("std");
const gpu = @import("gpu");
const h = @import("acceptance_host.zig");
const types = gpu.types;
const testing = std.testing;

const alice = h.alice;
const bob = h.bob;
const carol = h.carol;
const vault = h.vault;
const reader = h.reader;
const factory = h.factory;
const miner = h.miner;
const rich = h.rich;
const address = h.address;
const number = h.number;
const reader_code = h.reader_code;
const vault_code = h.vault_code;
const factory_code = h.factory_code;
const word = h.word;
const run = h.run;
const refused = h.refused;
const person = h.person;
const contract = h.contract;
const call = h.call;
const hasher_code = h.hasher_code;
const payer = h.payer;
const purse_code = h.purse_code;
const undo = h.undo;
const madeAddress = h.madeAddress;

test "blind credits do not conflict, and a reader sees the credits before it" {
    var pre: [66]types.Account = undefined;
    var txs: [65]types.Transaction = undefined;
    for (0..64) |i| {
        pre[i] = person(address(@intCast(0x20 + i)));
        txs[i] = call(pre[i].address, 0, vault, i + 1, &.{});
    }
    pre[64] = contract(vault, vault_code);
    // Every addition of 1 to this balance carries through seven limbs.
    pre[64].balance = (1 << 224) - 1;
    pre[65] = contract(reader, reader_code);
    var credits = try run(&pre, txs[0..64]);
    defer credits.deinit();
    try testing.expectEqual((1 << 224) - 1 + 64 * 65 / 2, credits.account(vault).?.balance);
    try credits.parallel();
    try testing.expect(credits.stats.groups > 1);

    // The reader comes after 32 credits.
    std.mem.copyBackwards(types.Transaction, txs[33..65], txs[32..64]);
    txs[32] = call(pre[0].address, 1, reader, 0, &word(number(vault)));
    var mixed = try run(&pre, &txs);
    defer mixed.deinit();
    try testing.expectEqual((1 << 224) - 1 + 32 * 33 / 2, try mixed.output(32));
    try testing.expectEqual((1 << 224) - 1 + 64 * 65 / 2, mixed.account(vault).?.balance);
    try mixed.speculated();
}

test "a blind credit creates an account" {
    const pre = [_]types.Account{ person(alice), person(bob) };
    var r = try run(&pre, &.{ call(alice, 0, carol, 3, &.{}), call(bob, 0, carol, 4, &.{}) });
    defer r.deinit();
    try testing.expectEqual(@as(u256, 7), r.account(carol).?.balance);
    try r.parallel();
}

test "a ring of transfers in which everybody sends and receives has no conflict" {
    var pre: [64]types.Account = undefined;
    var txs: [64]types.Transaction = undefined;
    for (0..64) |i| pre[i] = person(address(@intCast(0x20 + i)));
    for (&txs, 0..) |*tx, i| {
        tx.* = call(pre[i].address, 0, pre[(i + 1) % 64].address, 5 + i, &.{});
        tx.max_fee = 1;
    }
    var r = try run(&pre, &txs);
    defer r.deinit();
    for (pre, 0..) |one, i| {
        const got = r.account(one.address).?;
        try testing.expectEqual(rich - 21_000 - (5 + i) + (5 + (i + 63) % 64), got.balance);
        try testing.expectEqual(@as(u64, 1), got.nonce);
    }
    try testing.expectEqual(@as(u256, 64 * 21_000), r.account(miner).?.balance);
    try testing.expectEqual(@as(u32, 64), r.stats.groups);
    try testing.expectEqual(@as(u32, 64), r.stats.native_transfers);
    try r.parallel();
}

test "a sender may spend what it received earlier in the batch, not what it receives later" {
    const pre = [_]types.Account{ person(alice), person(bob) };
    const fund = call(alice, 0, carol, 100, &.{});
    const spend = call(carol, 0, bob, 60, &.{});
    var after = try run(&pre, &.{ fund, spend });
    defer after.deinit();
    try testing.expectEqual(types.Status.success, after.receipts[1].status);
    try testing.expectEqual(@as(u256, 40), after.account(carol).?.balance);
    try testing.expectEqual(rich + 60, after.account(bob).?.balance);
    try testing.expectEqual(@as(u32, 0), after.stats.native_transfers);
    try after.speculated();
    var before = try run(&pre, &.{ spend, fund });
    defer before.deinit();
    try testing.expectEqual(types.Status.bad_balance, before.receipts[0].status);
    try testing.expectEqual(@as(u256, 100), before.account(carol).?.balance);
    try testing.expectEqual(rich, before.account(bob).?.balance);
}

test "a balance that one group spends from and another one reads" {
    const pre = [_]types.Account{ person(alice), person(bob), person(carol), contract(reader, reader_code) };
    var r = try run(&pre, &.{
        call(alice, 0, carol, 5, &.{}),
        call(bob, 0, reader, 0, &word(number(alice))),
        call(alice, 1, carol, 6, &.{}),
    });
    defer r.deinit();
    try testing.expectEqual(rich - 5, try r.output(1));
    try testing.expectEqual(rich - 11, r.account(alice).?.balance);
    try r.speculated();
}

test "a coinbase that sends commutes with the fees" {
    const pre = [_]types.Account{ person(alice), person(bob), person(miner) };
    var txs = [_]types.Transaction{
        call(alice, 0, carol, 1, &.{}), call(miner, 0, carol, 3, &.{}), call(bob, 0, carol, 1, &.{}),
    };
    for (&txs) |*tx| tx.max_fee = 10;
    var r = try run(&pre, &txs);
    defer r.deinit();
    // The coinbase pays its own fee to itself.
    try testing.expectEqual(rich - 3 + 2 * 210_000, r.account(miner).?.balance);
    try testing.expectEqual(@as(u256, 5), r.account(carol).?.balance);
    try r.parallel();
}

test "a transaction that reads the coinbase sees the fees before it" {
    const pre = [_]types.Account{ person(alice), person(bob), person(carol), contract(reader, reader_code) };
    var txs = [_]types.Transaction{
        call(alice, 0, bob, 1, &.{}),
        call(bob, 0, reader, 0, &word(number(miner))),
        call(carol, 0, bob, 1, &.{}),
    };
    for (&txs) |*tx| tx.max_fee = 10;
    var r = try run(&pre, &txs);
    defer r.deinit();
    try testing.expectEqual(@as(u256, 210_000), try r.output(1));
    const gas = r.receipts[0].gas_used + r.receipts[1].gas_used + r.receipts[2].gas_used;
    try testing.expectEqual(@as(u256, gas) * 10, r.account(miner).?.balance);

    // A refusal after the split takes back what was already committed.
    txs[2].kind = .blob;
    try refused(&pre, &txs, 2, .unsupported_tx);
}

/// `count` senders, each with a contract of its own that passes the value on to `target`.
fn payers(
    comptime target: types.Address,
    comptime count: usize,
) struct { [2 * count]types.Account, [count]types.Transaction } {
    var pre: [2 * count]types.Account = undefined;
    var txs: [count]types.Transaction = undefined;
    for (&txs, 0..) |*tx, i| {
        pre[2 * i] = person(address(@intCast(0x20 + i)));
        pre[2 * i + 1] = contract(address(@intCast(0xa0 + i)), payer(target));
        tx.* = call(pre[2 * i].address, 0, pre[2 * i + 1].address, i + 1, &.{});
        tx.max_fee = 10;
    }
    return .{ pre, txs };
}

test "contracts that pay one existing account do not conflict" {
    const accounts, const txs = payers(bob, 32);
    const pre = accounts ++ [_]types.Account{person(bob)};
    var r = try run(&pre, &txs);
    defer r.deinit();
    for (r.receipts) |receipt| {
        try testing.expectEqual(types.Status.success, receipt.status);
        try testing.expectEqual(r.receipts[0].gas_used, receipt.gas_used);
    }
    try testing.expectEqual(rich + 32 * 33 / 2, r.account(bob).?.balance);
    try r.parallel();
}

test "payments of contracts to the coinbase do not split the batch" {
    const accounts, const txs = payers(miner, 32);
    const pre = accounts ++ [_]types.Account{person(miner)};
    var r = try run(&pre, &txs);
    defer r.deinit();
    var gas: u64 = 0;
    for (r.receipts) |receipt| {
        try testing.expectEqual(types.Status.success, receipt.status);
        gas += receipt.gas_used;
    }
    try testing.expectEqual(rich + 32 * 33 / 2 + 10 * @as(u256, gas), r.account(miner).?.balance);
    try r.parallel();
}

test "only the first payment to an absent account pays for its creation" {
    const pre, const txs = payers(carol, 4);
    var r = try run(&pre, &txs);
    defer r.deinit();
    for (r.receipts) |receipt| try testing.expectEqual(types.Status.success, receipt.status);
    try testing.expectEqual(r.receipts[1].gas_used + 25_000, r.receipts[0].gas_used);
    try testing.expectEqual(r.receipts[1].gas_used, r.receipts[2].gas_used);
    try testing.expectEqual(r.receipts[1].gas_used, r.receipts[3].gas_used);
    try testing.expectEqual(@as(u256, 10), r.account(carol).?.balance);
    try r.speculated();
}

test "an address with a balance that is created and destroyed becomes empty for later transactions" {
    const made = madeAddress();
    const pre = [_]types.Account{
        person(alice),                 person(bob),                          contract(factory, factory_code),
        contract(reader, hasher_code), .{ .address = made, .balance = 100 },
    };
    var r = try run(&pre, &.{
        call(bob, 0, reader, 0, &word(number(made))),
        call(alice, 0, factory, 0, &.{}),
        call(bob, 1, reader, 0, &word(number(made))),
    });
    defer r.deinit();
    const no_code: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    try testing.expectEqual(no_code, try r.output(0));
    try testing.expectEqual(number(made), try r.output(1));
    try testing.expectEqual(@as(u256, 0), try r.output(2));
    try testing.expect(r.account(made) == null);
    try testing.expectEqual(rich + 100, r.account(alice).?.balance);
    try r.speculated();
}

test "withdrawals from one contract that has enough do not conflict" {
    var pre: [33]types.Account = undefined;
    var txs: [32]types.Transaction = undefined;
    var words: [32][32]u8 = undefined;
    for (&txs, 0..) |*tx, i| {
        pre[i] = person(address(@intCast(0x20 + i)));
        words[i] = word(i + 1);
        tx.* = call(pre[i].address, 0, vault, 0, &words[i]);
    }
    pre[32] = contract(vault, purse_code);
    pre[32].balance = 1000;
    var r = try run(&pre, &txs);
    defer r.deinit();
    for (r.receipts, pre[0..32], 1..) |receipt, one, amount| {
        try testing.expectEqual(types.Status.success, receipt.status);
        try testing.expectEqual(rich + amount, r.account(one.address).?.balance);
    }
    try testing.expectEqual(@as(u256, 1000 - 32 * 33 / 2), r.account(vault).?.balance);
    try r.parallel();
}

test "block order decides which withdrawal fails when the contract does not have enough for all" {
    var bank = contract(vault, purse_code);
    bank.balance = 100;
    const pre = [_]types.Account{ person(alice), person(bob), person(carol), bank };
    var r = try run(&pre, &.{
        call(alice, 0, vault, 0, &word(40)),
        call(bob, 0, vault, 0, &word(40)),
        call(carol, 0, vault, 0, &word(40)),
    });
    defer r.deinit();
    try testing.expectEqual(types.Status.success, r.receipts[0].status);
    try testing.expectEqual(types.Status.success, r.receipts[1].status);
    try testing.expectEqual(types.Status.revert, r.receipts[2].status);
    try testing.expectEqual(@as(u256, 20), r.account(vault).?.balance);
    try testing.expectEqual(rich, r.account(carol).?.balance);
    try r.speculated();
}

test "a group that takes out what it put in needs nothing from the contract" {
    const pre = [_]types.Account{ person(alice), person(bob), contract(vault, purse_code) };
    var r = try run(&pre, &.{
        call(alice, 0, vault, 70, &.{}),
        call(bob, 0, vault, 30, &.{}),
        call(alice, 1, vault, 0, &word(70)),
        call(bob, 1, vault, 0, &word(25)),
    });
    defer r.deinit();
    for (r.receipts) |receipt| try testing.expectEqual(types.Status.success, receipt.status);
    try testing.expectEqual(@as(u256, 5), r.account(vault).?.balance);
    try testing.expectEqual(rich, r.account(alice).?.balance);
    try testing.expectEqual(rich - 5, r.account(bob).?.balance);
    try r.parallel();
}

test "a reader between two withdrawals sees the first one" {
    var bank = contract(vault, purse_code);
    bank.balance = 100;
    const pre = [_]types.Account{ person(alice), person(bob), person(carol), bank, contract(reader, reader_code) };
    var r = try run(&pre, &.{
        call(alice, 0, vault, 0, &word(10)),
        call(bob, 0, reader, 0, &word(number(vault))),
        call(carol, 0, vault, 0, &word(20)),
    });
    defer r.deinit();
    try testing.expectEqual(@as(u256, 90), try r.output(1));
    try testing.expectEqual(@as(u256, 70), r.account(vault).?.balance);
    try r.speculated();
}

/// A contract that pays out `balance` at most.
fn purse(balance: u256) types.Account {
    var bank = contract(vault, purse_code);
    bank.balance = balance;
    return bank;
}

test "a group that withdraws twice needs the sum of both withdrawals" {
    // Each group alone finds enough, and so do the first withdrawals of both. All three do not fit.
    const pre = [_]types.Account{ person(alice), person(bob), purse(100) };
    var r = try run(&pre, &.{
        call(alice, 0, vault, 0, &word(40)),
        call(bob, 0, vault, 0, &word(40)),
        call(alice, 1, vault, 0, &word(40)),
    });
    defer r.deinit();
    try testing.expectEqual(types.Status.success, r.receipts[0].status);
    try testing.expectEqual(types.Status.success, r.receipts[1].status);
    try testing.expectEqual(types.Status.revert, r.receipts[2].status);
    try testing.expectEqual(@as(u256, 20), r.account(vault).?.balance);
    try testing.expectEqual(rich + 40, r.account(alice).?.balance);
    try r.speculated();
}

test "repeated withdrawals that fit do not conflict" {
    const pre = [_]types.Account{ person(alice), person(bob), purse(120) };
    var r = try run(&pre, &.{
        call(alice, 0, vault, 0, &word(40)),
        call(bob, 0, vault, 0, &word(40)),
        call(alice, 1, vault, 0, &word(40)),
    });
    defer r.deinit();
    for (r.receipts) |receipt| try testing.expectEqual(types.Status.success, receipt.status);
    try testing.expectEqual(@as(u256, 0), r.account(vault).?.balance);
    try testing.expectEqual(rich + 80, r.account(alice).?.balance);
    try r.parallel();
}

test "withdrawals from a balance of more than 24 bits" {
    const ether: u256 = 1_000_000_000_000_000_000;
    var pre: [33]types.Account = undefined;
    var txs: [32]types.Transaction = undefined;
    var words: [32][32]u8 = undefined;
    for (&txs, 0..) |*tx, i| {
        pre[i] = person(address(@intCast(0x20 + i)));
        words[i] = word(ether + i);
        tx.* = call(pre[i].address, 0, vault, 0, &words[i]);
    }
    pre[32] = purse(33 * ether);
    var enough = try run(&pre, &txs);
    defer enough.deinit();
    for (enough.receipts) |receipt| try testing.expectEqual(types.Status.success, receipt.status);
    try testing.expectEqual(ether - 31 * 32 / 2, enough.account(vault).?.balance);
    try enough.parallel();

    // One wei is missing, far below the unit in which the shares are counted.
    pre[32] = purse(32 * ether + 31 * 32 / 2 - 1);
    var short = try run(&pre, &txs);
    defer short.deinit();
    for (short.receipts[0..31]) |receipt| try testing.expectEqual(types.Status.success, receipt.status);
    try testing.expectEqual(types.Status.revert, short.receipts[31].status);
    try testing.expectEqual(ether + 30, short.account(vault).?.balance);
    try short.speculated();
}

test "payers commute only below 2^96 wei" {
    const limit: u256 = 1 << 96;
    for ([_]u256{ limit - 1, limit }) |balance| {
        const pre = [_]types.Account{ person(alice), person(bob), purse(balance) };
        var r = try run(&pre, &.{ call(alice, 0, vault, 0, &word(3)), call(bob, 0, vault, 0, &word(4)) });
        defer r.deinit();
        for (r.receipts) |receipt| try testing.expectEqual(types.Status.success, receipt.status);
        try testing.expectEqual(balance - 7, r.account(vault).?.balance);
        if (balance < limit) try r.parallel() else try r.speculated();
    }
}

test "a withdrawal that rolls back has still asked for the balance" {
    const pre = [_]types.Account{ person(alice), person(bob), purse(100), contract(reader, undo(vault)) };
    const undone = call(alice, 0, reader, 0, &word(80));
    var r = try run(&pre, &.{ call(bob, 0, vault, 0, &word(80)), undone });
    defer r.deinit();
    try testing.expectEqual(types.Status.success, r.receipts[0].status);
    try testing.expectEqual(types.Status.revert, r.receipts[1].status);
    try testing.expectEqual(@as(u256, 20), r.account(vault).?.balance);
    // The gas of the second transaction tells whether its inner withdrawal found 100 or 20 wei.
    const poor = [_]types.Account{ person(alice), purse(20), contract(reader, undo(vault)) };
    var after = try run(&poor, &.{undone});
    defer after.deinit();
    var before = try run(&pre, &.{undone});
    defer before.deinit();
    try testing.expect(before.receipts[0].gas_used != after.receipts[0].gas_used);
    try testing.expectEqual(after.receipts[0].gas_used, r.receipts[1].gas_used);
    try r.speculated();
}

test "a refusal after a split takes back withdrawals from a shared contract" {
    const pre = [_]types.Account{
        person(alice), person(bob), person(carol), purse(100), contract(reader, reader_code),
    };
    var txs = [_]types.Transaction{
        call(alice, 0, vault, 0, &word(40)),
        call(bob, 0, vault, 0, &word(50)),
        call(carol, 0, reader, 0, &word(number(miner))),
        call(carol, 1, bob, 1, &.{}),
    };
    var r = try run(&pre, &txs);
    defer r.deinit();
    try testing.expectEqual(@as(u256, 10), r.account(vault).?.balance);
    try testing.expect(r.stats.parts > 1);
    txs[3].kind = .blob;
    try refused(&pre, &txs, 3, .unsupported_tx);
}

test "fee overflow refuses without changing state and needs no reload" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tx = call(alice, 0, bob, 1, &.{});
    tx.max_fee = 1;
    var pre = [_]types.Account{ person(alice), person(miner) };
    const max = std.math.maxInt(u256);
    // Each transfer credits exactly 21,000 wei in fees. Exercise both ends of
    // the failing range and then the first balance with just enough room.
    for ([_]u256{ 0, 1, 10_500, 20_999 }) |room| {
        pre[1].balance = max - room;
        try engine.load(&pre);
        const before = try engine.dump(alloc);
        const failed = try engine.execute(try engine.encode(&.{tx}), h.block);
        try testing.expect(failed == .refused);
        try testing.expectEqual(@as(u32, 0), failed.refused.tx);
        try testing.expectEqual(types.Status.unsupported_tx, failed.refused.status);
        try testing.expectEqual(@as(u32, 0x100), failed.refused.detail);
        try testing.expectEqualDeep(before, try engine.dump(alloc));

        // Refusal is recoverable: a zero-tip transfer runs on exactly the same state.
        var free = tx;
        free.max_fee = 0;
        const recovered = try engine.execute(try engine.encode(&.{free}), h.block);
        try testing.expect(recovered == .committed);
        const receipts = try engine.receipts(alloc, recovered);
        try testing.expectEqual(types.Status.success, receipts[0].status);
    }
    pre[1].balance = max - 21_000;
    try engine.load(&pre);
    const outcome = try engine.execute(try engine.encode(&.{tx}), h.block);
    try testing.expect(outcome == .committed);
    const state = try engine.dump(alloc);
    try testing.expectEqual(3, state.len);
    for (state) |account| {
        const balance: u256 = if (std.mem.eql(u8, &account.address, &alice))
            rich - 21_001
        else if (std.mem.eql(u8, &account.address, &bob))
            1
        else if (std.mem.eql(u8, &account.address, &miner))
            max
        else
            return error.UnexpectedAccount;
        try testing.expectEqual(balance, account.balance);
    }
}

test "a contract with empty calldata falls back after a new recipient was claimed" {
    const pre = [_]types.Account{ person(alice), person(bob), contract(vault, "\x5f\x5f\xfd") };
    var r = try run(&pre, &.{ call(alice, 0, carol, 7, &.{}), call(bob, 0, vault, 5, &.{}) });
    defer r.deinit();
    try testing.expectEqual(@as(u32, 0), r.stats.native_transfers);
    try testing.expectEqual(types.Status.success, r.receipts[0].status);
    try testing.expectEqual(types.Status.revert, r.receipts[1].status);
    try testing.expectEqual(@as(u256, 7), r.account(carol).?.balance);
    try testing.expectEqual(@as(u256, 0), r.account(vault).?.balance);
    try testing.expectEqual(rich, r.account(bob).?.balance);
}

test "native transfer fast path handles fresh, duplicate fresh, zero-value, self, hot recipient and coinbase" {
    var pre: [16]types.Account = undefined;
    for (0..13) |i| pre[i] = person(address(@intCast(0x30 + i)));
    pre[13] = person(bob);
    pre[14] = person(miner);
    pre[15] = person(alice);

    const fresh_shared = address(0xe1);
    const fresh_unique = address(0xe2);
    const fresh_zero = address(0xe3);

    var txs: [15]types.Transaction = undefined;
    // 8 distinct senders paying one hot existing recipient (bob).
    for (0..8) |i| {
        txs[i] = call(pre[i].address, 0, bob, 10 + i, &.{});
        txs[i].max_fee = 5;
        txs[i].priority_fee = 2;
        txs[i].kind = .dynamic_fee;
    }
    // 2 distinct senders creating the same fresh recipient.
    txs[8] = call(pre[8].address, 0, fresh_shared, 111, &.{});
    txs[9] = call(pre[9].address, 0, fresh_shared, 222, &.{});
    // 1 sender creating a unique fresh recipient.
    txs[10] = call(pre[10].address, 0, fresh_unique, 333, &.{});
    // 0-value transfer to an absent recipient (must not materialize an account).
    txs[11] = call(pre[11].address, 0, fresh_zero, 0, &.{});
    // Self-transfer with nonzero value (only fee is debited, nonce increments).
    txs[12] = call(pre[12].address, 0, pre[12].address, 777, &.{});
    // Coinbase as sender.
    txs[13] = call(miner, 0, fresh_unique, 444, &.{});
    // Transfer to coinbase.
    txs[14] = call(alice, 0, miner, 555, &.{});
    for (txs[8..]) |*tx| tx.max_fee = 3;

    var r = try run(&pre, &txs);
    defer r.deinit();
    try r.parallel();
    for (r.receipts) |receipt| {
        try testing.expectEqual(types.Status.success, receipt.status);
        try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    }
    var hot_add: u256 = 0;
    for (0..8) |i| hot_add += 10 + i;
    try testing.expectEqual(rich + hot_add, r.account(bob).?.balance);
    try testing.expectEqual(@as(u256, 333), r.account(fresh_shared).?.balance);
    try testing.expectEqual(@as(u256, 777), r.account(fresh_unique).?.balance);
    try testing.expect(r.account(fresh_zero) == null);
    try testing.expectEqual(rich - 21_000 * 3, r.account(pre[12].address).?.balance);
    try testing.expectEqual(@as(u64, 1), r.account(pre[12].address).?.nonce);
    // Fees: 8 txs * 21_000 * 2 (base_fee = 0 -> eff_tip = min(5, 2) = 2) + 7 txs * 21_000 * 3.
    const fees: u256 = 8 * 21_000 * 2 + 7 * 21_000 * 3;
    try testing.expectEqual(rich - 444 - 21_000 * 3 + 555 + fees, r.account(miner).?.balance);
    try testing.expectEqual(@as(u64, 1), r.account(miner).?.nonce);
}

test "native transfer fast path falls back cleanly on contract, precompile, invalid tx, high balance and wide value" {
    // 1) Mixed batch with fresh recipients + a transfer with empty calldata to a contract.
    //    Also verify a subsequent batch sees a clean acct_index (no stale pending entries).
    {
        var engine = try h.newEngine();
        defer engine.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const pre = [_]types.Account{ person(alice), person(bob), person(carol), contract(vault, vault_code) };
        try engine.load(&pre);
        const fresh1 = address(0xd1);
        const fresh2 = address(0xd2);
        const b1 = [_]types.Transaction{
            call(alice, 0, fresh1, 100, &.{}),
            call(bob, 0, vault, 250, &.{}), // contract callee triggers fallback
            call(carol, 0, fresh1, 50, &.{}),
        };
        const out1 = try engine.execute(try engine.encode(&b1), h.block);
        try testing.expect(out1 == .committed);
        const r1 = try engine.receipts(alloc, out1);
        for (r1) |receipt| try testing.expectEqual(types.Status.success, receipt.status);

        // Second batch creates fresh2 and sends to fresh1 on the fast path again.
        const b2 = [_]types.Transaction{
            call(alice, 1, fresh2, 75, &.{}),
            call(bob, 1, fresh1, 25, &.{}),
        };
        const out2 = try engine.execute(try engine.encode(&b2), h.block);
        try testing.expect(out2 == .committed);
        const post = try engine.dump(alloc);
        var got_fresh1: u256 = 0;
        var got_fresh2: u256 = 0;
        var got_vault: u256 = 0;
        for (post) |acct| {
            if (std.mem.eql(u8, &acct.address, &fresh1)) got_fresh1 = acct.balance;
            if (std.mem.eql(u8, &acct.address, &fresh2)) got_fresh2 = acct.balance;
            if (std.mem.eql(u8, &acct.address, &vault)) got_vault = acct.balance;
        }
        try testing.expectEqual(@as(u256, 175), got_fresh1);
        try testing.expectEqual(@as(u256, 75), got_fresh2);
        try testing.expectEqual(@as(u256, 250), got_vault);
    }

    // 2) Precompile recipient (identity = 0x04) with empty calldata triggers fallback.
    {
        var precompile: types.Address = @splat(0);
        precompile[19] = 4;
        const pre = [_]types.Account{ person(alice), person(bob) };
        const fresh = address(0xd3);
        var r = try run(&pre, &.{
            call(alice, 0, fresh, 10, &.{}),
            call(bob, 0, precompile, 20, &.{}),
        });
        defer r.deinit();
        try testing.expectEqual(types.Status.success, r.receipts[0].status);
        try testing.expectEqual(types.Status.success, r.receipts[1].status);
        try testing.expectEqual(@as(u64, 21_000), r.receipts[0].gas_used);
        try testing.expectEqual(@as(u64, 21_015), r.receipts[1].gas_used);
        try testing.expectEqual(@as(u256, 10), r.account(fresh).?.balance);
        try testing.expectEqual(@as(u256, 20), r.account(precompile).?.balance);
    }

    // 3) Invalid nonce and sender funded earlier in the same batch trigger fallback.
    {
        const pre = [_]types.Account{ person(alice), person(bob) };
        const fresh = address(0xd4);
        var r = try run(&pre, &.{
            call(alice, 0, carol, 100, &.{}),
            call(carol, 0, fresh, 60, &.{}),
            call(bob, 5, fresh, 10, &.{}), // bad nonce
        });
        defer r.deinit();
        try testing.expectEqual(types.Status.success, r.receipts[0].status);
        try testing.expectEqual(types.Status.success, r.receipts[1].status);
        try testing.expectEqual(types.Status.bad_nonce, r.receipts[2].status);
        try testing.expectEqual(@as(u256, 40), r.account(carol).?.balance);
        try testing.expectEqual(@as(u256, 60), r.account(fresh).?.balance);
    }

    // 4) Balance >= 2^255 and value >= 2^192 trigger fallback cleanly.
    {
        const huge: u256 = (@as(u256, 1) << 255) + 500;
        const wide: u256 = (@as(u256, 1) << 192) + 7;
        const pre = [_]types.Account{
            .{ .address = alice, .balance = huge },
            .{ .address = bob, .balance = wide + 1000 },
        };
        var r = try run(&pre, &.{
            call(alice, 0, carol, 100, &.{}),
            call(bob, 0, carol, wide, &.{}),
        });
        defer r.deinit();
        try testing.expectEqual(types.Status.success, r.receipts[0].status);
        try testing.expectEqual(types.Status.success, r.receipts[1].status);
        try testing.expectEqual(huge - 100, r.account(alice).?.balance);
        try testing.expectEqual(@as(u256, 1000), r.account(bob).?.balance);
        try testing.expectEqual(wide + 100, r.account(carol).?.balance);
    }
}

test "native transfer fast path grows full account table and pipelines at depth 2" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Small initial account table forces GE_FAULT_FULL in xfer_assign and table growth + retry.
    var engine = try gpu.engine.Engine.init(testing.allocator, .{
        .accounts = 4,
        .slots = 4,
        .max_txs = 64,
        .data_bytes = 4096,
    });
    defer engine.deinit();

    var pre: [20]types.Account = undefined;
    var b1_txs: [20]types.Transaction = undefined;
    var b2_txs: [20]types.Transaction = undefined;
    for (0..20) |i| {
        const sender = address(@intCast(0x40 + i));
        const fresh = address(@intCast(0x80 + i));
        pre[i] = person(sender);
        b1_txs[i] = call(sender, 0, fresh, 1000 + i, &.{});
        b1_txs[i].max_fee = 2;
        // Batch 2 spends from the freshly created accounts of Batch 1 (depth-2 pipelined xfer -> xfer).
        b2_txs[i] = call(fresh, 0, sender, 500, &.{});
        b2_txs[i].max_fee = 0;
    }
    try engine.load(&pre);

    const enc1 = try engine.encode(&b1_txs);
    const enc2 = try engine.encode(&b2_txs);
    try engine.submit(enc1, h.block);
    try engine.submit(enc2, h.block);
    const out1 = try engine.finish();
    try testing.expect(out1 == .committed);
    const r1 = try engine.receipts(alloc, out1);
    for (r1) |receipt| try testing.expectEqual(types.Status.success, receipt.status);
    const out2 = try engine.finish();
    try testing.expect(out2 == .committed);
    const r2 = try engine.receipts(alloc, out2);
    for (r2) |receipt| try testing.expectEqual(types.Status.success, receipt.status);

    // Now that the account table has room, verify zero-retry depth-2 xfer -> xfer chaining.
    var b2a_txs: [20]types.Transaction = undefined;
    var b2b_txs: [20]types.Transaction = undefined;
    for (0..20) |i| {
        const sender = address(@intCast(0x40 + i));
        const fresh = address(@intCast(0x80 + i));
        b2a_txs[i] = call(sender, 1, fresh, 100, &.{});
        b2a_txs[i].max_fee = 1;
        b2b_txs[i] = call(fresh, 1, sender, 50, &.{});
        b2b_txs[i].max_fee = 0;
    }
    const enc2a = try engine.encode(&b2a_txs);
    const enc2b = try engine.encode(&b2b_txs);
    try engine.submit(enc2a, h.block);
    try engine.submit(enc2b, h.block);
    const out2a = try engine.finish();
    try testing.expect(out2a == .committed);
    try testing.expectEqual(@as(u32, 1), out2a.committed.launches);
    const out2b = try engine.finish();
    try testing.expect(out2b == .committed);
    try testing.expectEqual(@as(u32, 1), out2b.committed.launches);

    // Depth-2 pipeline where Batch 3 triggers xfer fallback (contract callee) while Batch 4 is queued behind it.
    const b3_pre = [_]types.Account{ person(alice), person(bob), contract(vault, vault_code) };
    try engine.load(&b3_pre);
    const enc3 = try engine.encode(&.{ call(alice, 0, vault, 99, &.{}), call(bob, 0, carol, 50, &.{}) });
    const enc4 = try engine.encode(&.{ call(alice, 1, carol, 25, &.{}), call(bob, 1, carol, 25, &.{}) });
    try engine.submit(enc3, h.block);
    try engine.submit(enc4, h.block);
    const out3 = try engine.finish();
    try testing.expect(out3 == .committed);
    const out4 = try engine.finish();
    try testing.expect(out4 == .committed);
    const post = try engine.dump(alloc);
    var carol_bal: u256 = 0;
    var vault_bal: u256 = 0;
    for (post) |acct| {
        if (std.mem.eql(u8, &acct.address, &carol)) carol_bal = acct.balance;
        if (std.mem.eql(u8, &acct.address, &vault)) vault_bal = acct.balance;
    }
    try testing.expectEqual(@as(u256, 100), carol_bal);
    try testing.expectEqual(@as(u256, 99), vault_bal);
}

test "GPU xfer detects duplicate senders and handles mixed uncontended, contended, and fresh credits" {
    // 1) Duplicate senders (sequential nonces and colliding nonces) mixed with fresh recipients
    // trigger GPU xfer_fallback via acct_cells and execute cleanly on the full EVM path.
    {
        const fresh = address(0xe1);
        const pre = [_]types.Account{ person(alice), person(bob) };
        var r = try run(&pre, &.{
            call(bob, 0, fresh, 40, &.{}),
            call(alice, 0, carol, 100, &.{}),
            call(alice, 1, fresh, 60, &.{}),
            call(bob, 0, carol, 5, &.{}), // duplicate nonce from bob
        });
        defer r.deinit();
        try testing.expectEqual(@as(u32, 0), r.stats.native_transfers);
        try testing.expectEqual(types.Status.success, r.receipts[0].status);
        try testing.expectEqual(types.Status.success, r.receipts[1].status);
        try testing.expectEqual(types.Status.success, r.receipts[2].status);
        try testing.expectEqual(types.Status.bad_nonce, r.receipts[3].status);
        try testing.expectEqual(@as(u256, 100), r.account(carol).?.balance);
        try testing.expectEqual(@as(u256, 100), r.account(fresh).?.balance);
        try testing.expectEqual(@as(u64, 2), r.account(alice).?.nonce);
        try testing.expectEqual(@as(u64, 1), r.account(bob).?.nonce);
    }

    // 2) Native 2-kernel xfer commits uncontended plain debits/credits, multi-limb borrows,
    // contended sender+recipient, multi-credit existing recipient, shared fresh recipient,
    // self-transfer and zero-value transfer in one launch.
    {
        const s0 = address(0xf0);
        const s1 = address(0xf1);
        const s2 = address(0xf2);
        const s3 = address(0xf3);
        const s4 = address(0xf4);
        const s5 = address(0xf5);
        const hot = address(0xf8);
        const dst_solo = address(0xf9);
        const dst_fresh = address(0xfa);
        const dst_zero = address(0xfb);
        const big_bal: u256 = (@as(u256, 1) << 128) + 100;
        const hot_bal: u256 = (@as(u256, 1) << 64) - 5;
        const pre = [_]types.Account{
            .{ .address = s0, .balance = big_bal },
            .{ .address = s1, .balance = big_bal },
            .{ .address = s2, .balance = big_bal },
            .{ .address = s3, .balance = big_bal },
            .{ .address = s4, .balance = big_bal },
            .{ .address = s5, .balance = big_bal },
            .{ .address = hot, .balance = hot_bal },
            .{ .address = dst_solo, .balance = (@as(u256, 1) << 64) - 1 },
        };
        const txs = [_]types.Transaction{
            // Uncontended debit with borrow across 2^128 -> uncontended credit with carry across 2^64.
            call(s0, 0, dst_solo, 500, &.{}),
            // Two credits to the same existing recipient `hot` (atomic GE_CELL_SEEN path).
            call(s1, 0, hot, 10, &.{}),
            call(s2, 0, hot, 20, &.{}),
            // `s3` sends to `s4` while `s4` sends to fresh `dst_fresh` (contended sender `s4`).
            call(s3, 0, s4, 777, &.{}),
            call(s4, 0, dst_fresh, 333, &.{}),
            // Second credit to the SAME fresh recipient `dst_fresh`.
            call(s5, 0, dst_fresh, 666, &.{}),
            // `hot` also sends to itself with non-zero value, and `dst_solo` sends 0 wei to absent `dst_zero`.
            call(hot, 0, hot, 123, &.{}),
            call(dst_solo, 0, dst_zero, 0, &.{}),
        };
        var r = try run(&pre, &txs);
        defer r.deinit();
        try testing.expectEqual(@as(u32, txs.len), r.stats.native_transfers);
        try testing.expectEqual(@as(u32, 1), r.stats.launches);
        try testing.expectEqual(big_bal - 500, r.account(s0).?.balance);
        try testing.expectEqual(big_bal - 10, r.account(s1).?.balance);
        try testing.expectEqual(big_bal - 20, r.account(s2).?.balance);
        try testing.expectEqual(big_bal - 777, r.account(s3).?.balance);
        try testing.expectEqual(big_bal + 777 - 333, r.account(s4).?.balance);
        try testing.expectEqual(big_bal - 666, r.account(s5).?.balance);
        try testing.expectEqual(hot_bal + 30, r.account(hot).?.balance);
        try testing.expectEqual((@as(u256, 1) << 64) - 1 + 500, r.account(dst_solo).?.balance);
        try testing.expectEqual(@as(u256, 999), r.account(dst_fresh).?.balance);
        try testing.expect(r.account(dst_zero) == null);
    }

    // 3) Profile mode splits exec/prepare and settle/commit into two unretained CBs ordered by fence.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var engine = try gpu.engine.Engine.init(testing.allocator, .{
            .accounts = 16,
            .slots = 16,
            .max_txs = 32,
            .data_bytes = 2048,
            .profile = true,
        });
        defer engine.deinit();
        const pre = [_]types.Account{ person(alice), person(bob) };
        try engine.load(&pre);
        const b = try engine.encode(&.{ call(alice, 0, carol, 55, &.{}), call(bob, 0, carol, 45, &.{}) });
        const out = try engine.execute(b, h.block);
        try testing.expect(out == .committed);
        try testing.expectEqual(@as(u32, 2), out.committed.native_transfers);
        const recs = try engine.receipts(arena.allocator(), out);
        try testing.expectEqual(@as(usize, 2), recs.len);
        const post = try engine.dump(arena.allocator());
        var carol_bal: u256 = 0;
        for (post) |acct| if (std.mem.eql(u8, &acct.address, &carol)) {
            carol_bal = acct.balance;
        };
        try testing.expectEqual(@as(u256, 100), carol_bal);
    }
}
