//! Directed cases about balances: blind credits, sufficient balances, emptiness, several payers and the
//! coinbase (rules 5 and 10 to 13 of DESIGN.md).
const std = @import("std");
const gpu = @import("gpu");
const scenes = @import("differential_scene.zig");

const Scene = scenes.Scene;
const Command = scenes.Command;
const Case = scenes.Case;
const actor = scenes.actor;
const user = scenes.user;
const sink = scenes.sink;
const rich = scenes.rich;

fn set(key: u256, value: u256) Command {
    return .{ .store = .{ .a = key, .b = value } };
}
fn send(to: gpu.types.Address, value: u256) Command {
    return .{ .send = .{ .to = to, .value = value } };
}

/// 200 credits to a contract, an existing user and an absent account. Every sum carries through 7 limbs.
fn credits(s: *Scene) !void {
    try s.users(200, rich);
    try s.contract(0, (1 << 224) - 1, &.{});
    try s.add(.{ .address = user(900), .balance = (1 << 224) - 5 });
    for (0..200) |n| switch (n % 3) {
        0 => try s.pay(@intCast(n), user(900), (1 << 64) - 1),
        1 => try s.call(@intCast(n), 0, (1 << 32) - 1, &.{}),
        else => try s.pay(@intCast(n), sink, n * n),
    };
}

/// Readers between the credits, with BALANCE from outside and SELFBALANCE from inside.
fn creditsWithReaders(s: *Scene) !void {
    try s.users(40, rich);
    try s.contract(0, 3, &.{});
    try s.contract(1, 0, &.{});
    for (0..40) |n| switch (n) {
        13 => try s.call(13, 1, 0, &.{ .{ .balance = actor(0) }, .{ .balance = sink } }),
        27 => try s.call(27, 0, 50, &.{.self}),
        else => if (n % 2 == 0) try s.pay(@intCast(n), sink, 1 + n) else try s.call(@intCast(n), 0, 1 + n, &.{}),
    };
}

/// Credits that are undone by their call frame or transaction, next to credits that stay.
fn creditsUndone(s: *Scene) !void {
    try s.users(12, rich);
    try s.contract(0, 0, &.{});
    try s.contract(1, 1000, &.{});
    const inner = try s.list(&.{ .{ .send = .{ .to = actor(0), .value = 10 } }, .{ .fail = 1 } });
    for (0..12) |n| switch (n % 4) {
        0 => try s.call(@intCast(n), 0, 7, &.{.{ .fail = 2 }}),
        1 => try s.call(@intCast(n), 0, 9, &.{}),
        2 => try s.call(@intCast(n), 1, 0, &.{.{ .call = .{ .to = actor(1), .script = inner } }}),
        else => try s.call(@intCast(n), 0, 11, &.{.invalid}),
    };
}

/// Balances around 2^255, where a credit stops being blind.
fn creditsAtTheLimit(s: *Scene) !void {
    try s.users(30, rich);
    try s.contract(0, 0, &.{});
    const half: u256 = 1 << 255;
    try s.add(.{ .address = user(900), .balance = half - 3 });
    try s.add(.{ .address = user(901), .balance = half });
    try s.add(.{ .address = user(902), .balance = half - 1000 });
    for (0..30) |n| try s.pay(@intCast(n), user(900 + @as(u16, @intCast(n % 3))), 2 + n);
    try s.call(3, 0, 0, &.{ .{ .balance = user(900) }, .{ .balance = user(901) } });
}

/// Everybody sends to the next one and receives from the one before.
fn ring(s: *Scene) !void {
    try s.users(100, rich);
    for (0..100) |n| try s.pay(@intCast(n), user(@intCast((n + 1) % 100)), 1000 + n);
}

const gas_money: u256 = 21_000 * 10;

/// Each account can only pay with what it receives from the one before, to the last wei.
fn relay(s: *Scene) !void {
    try s.users(1, 100 * gas_money);
    for (0..20) |n| {
        const left: u256 = 100 * gas_money - (n + 1) * gas_money;
        try s.pay(@intCast(n), user(@intCast(n + 1)), left);
    }
}

/// The money arrives after the payment: every payment but the last one is invalid.
fn relayBackwards(s: *Scene) !void {
    try s.users(1, 100 * gas_money);
    var n: u16 = 10;
    while (n > 0) : (n -= 1) try s.pay(n, user(n + 1), 1);
    try s.pay(0, user(1), 5 * gas_money);
    _ = try s.send(.{ .from = user(1), .to = sink, .gas_limit = 21_000, .value = 1 });
    s.txs.items[s.txs.items.len - 1].nonce = 0;
}

/// A contract that pays out what it only owns after a credit of the same batch.
fn payout(s: *Scene) !void {
    try s.users(6, rich);
    try s.contract(0, 100, &.{});
    try s.call(0, 0, 0, &.{send(sink, 90)});
    try s.call(1, 0, 0, &.{send(sink, 90)});
    try s.call(2, 0, 80, &.{});
    try s.call(3, 0, 0, &.{send(sink, 90)});
    try s.call(4, 0, 0, &.{send(sink, 90)});
    try s.call(5, 0, 0, &.{.self});
}

/// One group spends from an account, another one reads its balance, a third one credits it.
fn watchedSender(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 0, &.{});
    const watch = [_]Command{ .{ .balance = user(0) }, .{ .hash = user(0) } };
    try s.pay(0, sink, 5);
    try s.call(1, 0, 0, &watch);
    try s.pay(0, sink, 6);
    try s.pay(2, user(0), 70);
    try s.call(3, 0, 0, &watch);
}

/// The coinbase sends and receives. Its payments commute with the fees.
fn coinbaseSends(s: *Scene) !void {
    try s.users(12, rich);
    s.block.coinbase = user(4);
    for (0..12) |n| try s.pay(@intCast(n), user(if (n % 3 == 0) 4 else 7), n);
    try s.pay(4, sink, 3);
}

/// The coinbase has only the fees of the transactions before it.
fn coinbasePoor(s: *Scene) !void {
    try s.users(4, rich);
    s.block.coinbase = user(9);
    for (0..4) |n| try s.pay(@intCast(n), sink, n);
    const fees: u256 = 4 * 21_000 * 3;
    s.max_fee = 7;
    try s.pay(9, sink, fees -| 21_000 * 7 -| 1);
    try s.pay(9, sink, 5);
}

/// Transactions that read the coinbase see all fees before them.
fn coinbaseRead(s: *Scene) !void {
    try s.users(20, rich);
    try s.contract(0, 0, &.{});
    const watch = [_]Command{ .{ .balance = scenes.coinbase }, .{ .hash = scenes.coinbase } };
    for (0..20) |n| {
        if (n % 7 == 3) try s.call(@intCast(n), 0, 0, &watch) else try s.pay(@intCast(n), sink, n);
    }
}

/// The coinbase is a contract that is paid, reads its own balance and pays out.
fn coinbaseContract(s: *Scene) !void {
    try s.users(8, rich);
    try s.contract(0, 10, &.{});
    s.block.coinbase = actor(0);
    for (0..6) |n| {
        if (n == 3) try s.call(3, 0, 5, &.{ .self, set(1, 2) }) else try s.pay(@intCast(n), sink, n);
    }
    try s.call(6, 0, 0, &.{.{ .send = .{ .to = sink, .value = 100_000 } }});
    try s.call(7, 0, 1, &.{});
}

/// Contracts without anything in common pay one account. `target` exists or not.
fn payOne(s: *Scene, target: gpu.types.Address) !void {
    try s.users(24, rich);
    for (0..24) |n| {
        try s.contract(@intCast(n), 1000, &.{});
        try s.call(@intCast(n), @intCast(n), 0, &.{send(target, 1 + n)});
    }
}

fn payExisting(s: *Scene) !void {
    try s.add(.{ .address = sink, .balance = 1 });
    try payOne(s, sink);
}

/// Only the first payment pays for a new account.
fn payAbsent(s: *Scene) !void {
    try payOne(s, sink);
}

fn payCoinbase(s: *Scene) !void {
    try s.add(.{ .address = scenes.coinbase, .balance = 1 });
    try payOne(s, scenes.coinbase);
}

fn payAbsentCoinbase(s: *Scene) !void {
    try payOne(s, scenes.coinbase);
}

/// SELFDESTRUCT asks the same question as CALL. The first heir exists, the second one does not.
fn heirs(s: *Scene) !void {
    try s.users(12, rich);
    try s.add(.{ .address = user(900), .nonce = 1 });
    for (0..12) |n| {
        try s.contract(@intCast(n), 5 * n, &.{});
        try s.call(@intCast(n), @intCast(n), 0, &.{.{ .destroy = if (n % 2 == 0) user(900) else sink }});
    }
}

/// EXTCODEHASH of accounts that other transactions pay: 0 for an empty account only.
fn hashOfPaid(s: *Scene) !void {
    try s.users(12, rich);
    try s.add(.{ .address = user(900), .balance = 1 });
    try s.contract(0, 0, &.{});
    for (0..6) |n| {
        try s.pay(@intCast(2 * n), if (n < 2) user(900) else sink, 5);
        try s.call(@intCast(2 * n + 1), 0, 0, &.{ .{ .hash = sink }, .{ .hash = user(900) } });
    }
}

/// An address with money is created and destroyed in one transaction while others pay it and look at it.
fn bornAndGone(s: *Scene) !void {
    try s.users(8, rich);
    try s.contract(0, 0, &.{});
    try s.contract(1, 100, &.{});
    const init = try gpu.fuzz.script.destroyer(s.arena, sink);
    const place = gpu.fuzz.script.create2Address(actor(0), 9, init);
    try s.add(.{ .address = place, .balance = 50 });
    try s.pay(0, place, 1);
    try s.call(1, 1, 0, &.{ send(place, 2), .{ .hash = place } });
    try s.call(2, 0, 0, &.{.{ .create2 = .{ .word = 9, .init = init } }});
    try s.pay(3, place, 3);
    try s.call(4, 1, 0, &.{ .{ .hash = place }, send(place, 4) });
    try s.call(5, 1, 0, &.{.{ .balance = place }});
}

/// Withdrawals of many senders from one contract that together take `share` percent of its balance.
fn withdrawals(s: *Scene, balance: u256) !void {
    try s.users(20, rich);
    try s.add(.{ .address = sink, .balance = 1 });
    try s.contract(0, balance, &.{});
    for (0..20) |n| try s.call(@intCast(n), 0, 0, &.{ send(sink, 100), set(n, 1) });
}

fn withdrawEnough(s: *Scene) !void {
    try withdrawals(s, 4000);
}

fn withdrawExactly(s: *Scene) !void {
    try withdrawals(s, 2000);
}

/// One wei is missing: the last payment fails.
fn withdrawTooMuch(s: *Scene) !void {
    try withdrawals(s, 1999);
}

/// Everybody deposits and takes out the own deposit. The contract itself has nothing.
fn ownDeposits(s: *Scene) !void {
    try s.users(16, rich);
    try s.contract(0, 0, &.{});
    try s.add(.{ .address = sink, .balance = 1 });
    for (0..16) |n| try s.call(@intCast(n), 0, 10 + n, &.{});
    for (0..16) |n| try s.call(@intCast(n), 0, 0, &.{send(sink, 10 + n)});
}

/// Deposits, withdrawals in frames that revert, a creation by the payer and readers between the payments.
fn payersAndReaders(s: *Scene) !void {
    try s.users(14, rich);
    try s.contract(0, 500, &.{});
    try s.contract(1, 0, &.{});
    try s.add(.{ .address = sink, .balance = 1 });
    const undone = try s.list(&.{ send(sink, 400), .{ .fail = 1 } });
    for (0..14) |n| switch (n) {
        2 => try s.call(2, 0, 0, &.{.{ .call = .{ .to = actor(0), .script = undone } }}),
        4 => try s.call(4, 1, 0, &.{.{ .balance = actor(0) }}),
        6 => try s.call(6, 0, 300, &.{}),
        8 => try s.call(8, 0, 0, &.{.{ .create = .{ .word = 5, .init = &.{} } }}),
        9 => try s.call(9, 0, 0, &.{.self}),
        11 => try s.call(11, 0, 0, &.{ send(sink, 90), .{ .fail = 3 } }),
        else => try s.call(@intCast(n), 0, 0, &.{send(sink, 60 + n)}),
    };
}

/// More paying contracts than the budget table has places. Every contract has two payers.
fn manyPayers(s: *Scene) !void {
    try s.users(40, rich);
    try s.add(.{ .address = sink, .balance = 1 });
    s.gas = 10_000_000;
    for (0..640) |n| try s.contract(@intCast(n), if (n % 64 == 5) 15 else 100, &.{});
    for (0..40) |n| {
        var script: std.ArrayList(Command) = .empty;
        for (0..32) |i| {
            const inner = try s.list(&.{send(sink, 10)});
            const target = (n * 32 + i) % 640;
            try script.append(s.arena, .{ .call = .{ .to = actor(@intCast(target)), .script = inner } });
        }
        try s.call(@intCast(n), @intCast(n), 0, script.items);
    }
}

/// Each group of payers mixes a zero payment, duplicate credits and a carry across four limbs.
/// The last sender of the first batch hits a contract with empty calldata. Reusing the same
/// targets in later batches exposes stale index entries left by speculative execution.
fn reuseRecipients(s: *Scene) !void {
    try s.users(257, 1 << 191);
    try s.contract(0, 1, &.{});
    for (0..3) |batch| {
        for (0..256) |i| {
            const target = user(@intCast(1000 + i / 4));
            const value: u256 = switch (i % 4) {
                0 => 0,
                1 => (1 << 128) - 1,
                else => 1,
            };
            try s.pay(@intCast(i), target, value);
        }
        switch (batch) {
            0 => try s.pay(256, actor(0), 1),
            1 => try s.pay(256, sink, 0),
            else => try s.pay(256, sink, 1),
        }
        try s.cut();
    }
}

pub const all = [_]Case{
    .{ .name = "repeat fresh recipients after an empty-calldata contract call", .build = reuseRecipients },
    .{ .name = "blind credits", .want = .parallel, .build = credits },
    .{ .name = "blind credits with readers between them", .want = .conflict, .build = creditsWithReaders },
    .{ .name = "blind credits that roll back", .build = creditsUndone },
    .{ .name = "credits to balances around 2^255", .build = creditsAtTheLimit },
    .{ .name = "a ring of payments", .want = .parallel, .build = ring },
    .{ .name = "a relay of money to the last wei", .want = .conflict, .build = relay },
    .{ .name = "payments before the money arrives", .build = relayBackwards },
    .{ .name = "a contract pays out what it received", .build = payout },
    .{ .name = "the balance of a sender is read", .want = .conflict, .build = watchedSender },
    .{ .name = "the coinbase sends", .want = .parallel, .build = coinbaseSends },
    .{ .name = "the coinbase spends its fees", .build = coinbasePoor },
    .{ .name = "the coinbase is read", .build = coinbaseRead },
    .{ .name = "the coinbase is a contract", .build = coinbaseContract },
    .{ .name = "contracts pay an existing account", .want = .parallel, .build = payExisting },
    .{ .name = "contracts pay an absent account", .want = .conflict, .build = payAbsent },
    .{ .name = "contracts pay the coinbase", .want = .parallel, .build = payCoinbase },
    .{ .name = "contracts pay an absent coinbase", .build = payAbsentCoinbase },
    .{ .name = "self destruct in favor of old and new accounts", .want = .conflict, .build = heirs },
    .{ .name = "the code hash of accounts that are paid", .want = .conflict, .build = hashOfPaid },
    .{ .name = "an address with money is created and destroyed", .want = .conflict, .build = bornAndGone },
    .{ .name = "withdrawals below the balance", .want = .parallel, .build = withdrawEnough },
    .{ .name = "withdrawals of the whole balance", .want = .parallel, .build = withdrawExactly },
    .{ .name = "withdrawals above the balance", .want = .conflict, .build = withdrawTooMuch },
    .{ .name = "withdrawals of own deposits", .want = .parallel, .build = ownDeposits },
    .{ .name = "payers, deposits and readers", .want = .conflict, .build = payersAndReaders },
    .{ .name = "more payers than places in the table", .build = manyPayers },
};
