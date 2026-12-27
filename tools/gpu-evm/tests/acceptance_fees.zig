//! Fee ownership and checked beneficiary settlement. These cases use artificial high balances;
//! they do not assume that the sum of all account balances fits in one u256.
const std = @import("std");
const gpu = @import("gpu");
const h = @import("acceptance_host.zig");
const code = @import("acceptance_asm.zig").code;
const types = gpu.types;
const testing = std.testing;
const max = std.math.maxInt(u256);

fn transfer(from: types.Address, nonce: u64, value: u256) types.Transaction {
    return .{ .from = from, .to = h.bob, .nonce = nonce, .gas_limit = 21_000, .max_fee = 1, .value = value };
}

fn balance(accounts: []const types.Account, address: types.Address) u256 {
    for (accounts) |account| if (std.mem.eql(u8, &account.address, &address)) return account.balance;
    return 0;
}

test "native fees may cross the high-balance threshold and the next batch rechecks it" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const initial: u256 = (@as(u256, 1) << 255) - 1;
    try engine.load(&.{ h.person(h.alice), .{ .address = h.miner, .balance = initial } });
    const first = try engine.execute(try engine.encode(&.{transfer(h.alice, 0, 0)}), h.block);
    try testing.expect(first == .committed);
    try testing.expectEqual(@as(u32, 1), first.committed.native_transfers);
    try testing.expect(!first.committed.serial);
    try testing.expectEqual(initial + 21_000, balance(try engine.dump(alloc), h.miner));
    const second = try engine.execute(try engine.encode(&.{transfer(h.alice, 1, 0)}), h.block);
    try testing.expect(second == .committed);
    try testing.expect(second.committed.serial);
    try testing.expectEqual(@as(u32, 0), second.committed.native_transfers);
    try testing.expectEqual(initial + 42_000, balance(try engine.dump(alloc), h.miner));
}

test "high coinbase spends before each fee credit, also on warm state" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try engine.load(&.{ h.person(h.alice), .{ .address = h.miner, .balance = max } });
    for (0..3) |batch| {
        const nonce: u64 = @intCast(batch * 2);
        const txs = [_]types.Transaction{
            transfer(h.miner, nonce, 21_000),     transfer(h.alice, nonce, 0),
            transfer(h.miner, nonce + 1, 21_000), transfer(h.alice, nonce + 1, 0),
        };
        const outcome = try engine.execute(try engine.encode(&txs), h.block);
        try testing.expect(outcome == .committed);
        try testing.expect(outcome.committed.serial);
        for (try engine.receipts(alloc, outcome)) |receipt| {
            try testing.expectEqual(types.Status.success, receipt.status);
            try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
        }
        const state = try engine.dump(alloc);
        try testing.expectEqual(max, balance(state, h.miner));
        try testing.expectEqual(@as(u256, (batch + 1) * 42_000), balance(state, h.bob));
        try testing.expectEqual(h.rich - (batch + 1) * 42_000, balance(state, h.alice));
    }
}

test "a later coinbase spend cannot repair an earlier overflowing fee" {
    const pre = [_]types.Account{ h.person(h.alice), .{ .address = h.miner, .balance = max } };
    try h.refused(&pre, &.{ transfer(h.alice, 0, 0), transfer(h.miner, 0, 21_000) }, 0, .unsupported_tx);
}

test "a full coinbase sender receives its unused gas and own tip after a revert" {
    var tx = h.call(h.miner, 0, h.cell, 1, &.{});
    tx.max_fee = 1;
    const pre = [_]types.Account{
        .{ .address = h.miner, .balance = max }, h.contract(h.cell, comptime code("0 0 revert")),
    };
    var result = try h.run(&pre, &.{tx});
    defer result.deinit();
    try testing.expect(result.stats.serial);
    try testing.expectEqual(types.Status.revert, result.receipts[0].status);
    try testing.expectEqual(@as(u64, 21_004), result.receipts[0].gas_used);
    try testing.expectEqual(max, result.account(h.miner).?.balance);
    try testing.expectEqual(@as(u64, 1), result.account(h.miner).?.nonce);
    try testing.expectEqual(@as(u256, 0), result.account(h.cell).?.balance);
}

test "invalid and zero-tip transactions pay no fee to a full coinbase" {
    var txs = [_]types.Transaction{
        transfer(h.alice, 1, 0), // wrong nonce
        transfer(h.carol, 0, 0), // insufficient funds
        transfer(h.alice, 0, max), // fee plus value exceeds u256
        transfer(h.alice, 0, 0), // invalid dynamic fee envelope
        transfer(h.alice, 0, 7), // valid, base fee only
    };
    txs[3].kind = .dynamic_fee;
    txs[3].priority_fee = 2;
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try engine.load(&.{ h.person(h.alice), .{ .address = h.miner, .balance = max } });
    var block = h.block;
    block.base_fee = 1;
    const outcome = try engine.execute(try engine.encode(&txs), block);
    try testing.expect(outcome == .committed);
    const want = [_]types.Status{ .bad_nonce, .bad_balance, .bad_balance, .bad_tip, .success };
    for (try engine.receipts(alloc, outcome), want) |receipt, status| {
        try testing.expectEqual(status, receipt.status);
        try testing.expectEqual(@as(u64, if (status == .success) 21_000 else 0), receipt.gas_used);
    }
    const state = try engine.dump(alloc);
    try testing.expectEqual(max, balance(state, h.miner));
    try testing.expectEqual(h.rich - 21_007, balance(state, h.alice));
    try testing.expectEqual(@as(u256, 7), balance(state, h.bob));
}

test "fee overflow restores earlier parallel fees and serial balance writes" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try engine.load(&.{ h.person(h.alice), .{ .address = h.carol, .balance = max } });
    const before = try engine.dump(alloc);
    var deposit = transfer(h.carol, 0, max - 42_000);
    deposit.to = h.miner;
    deposit.max_fee = 0;
    // tx0 commits and the host creates/credits the beneficiary. tx1 raises it into the high
    // range in a serial part. The last two fees fill it and then overflow. All parts roll back.
    const txs = [_]types.Transaction{
        transfer(h.alice, 0, 1), deposit, transfer(h.alice, 1, 0), transfer(h.alice, 2, 0),
    };
    const batch = try engine.encode(&txs);
    const outcome = try engine.execute(batch, h.block);
    try testing.expect(outcome == .refused);
    try testing.expectEqual(@as(u32, 3), outcome.refused.tx);
    try testing.expectEqual(types.Status.unsupported_tx, outcome.refused.status);
    try testing.expectEqual(@as(u32, 0x100), outcome.refused.detail);
    try testing.expect(engine.core.flights[batch.flight].?.stats.parts > 2);
    // Stats count committed parts only: the prefix and high deposit really ran before refusal.
    try testing.expectEqual(@as(u64, 42_000), engine.core.flights[batch.flight].?.stats.gas);
    try testing.expectEqualDeep(before, try engine.dump(alloc));
    const recovered = try engine.execute(try engine.encode(txs[0..1]), h.block);
    try testing.expect(recovered == .committed);
    try testing.expectEqual(@as(u256, 21_000), balance(try engine.dump(alloc), h.miner));
}

test "queued batches recheck the current beneficiary on the device" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try engine.load(&.{ h.person(h.alice), .{ .address = h.miner, .balance = max - 21_000 } });
    const first = try engine.encode(&.{transfer(h.alice, 0, 0)});
    const second = try engine.encode(&.{transfer(h.alice, 1, 0)});
    try engine.submit(first, h.block);
    try engine.submit(second, h.block);
    const done = try engine.finish();
    try testing.expect(done == .committed);
    const refused = try engine.finish();
    try testing.expect(refused == .refused);
    try testing.expectEqual(@as(u32, 0x100), refused.refused.detail);
    const state = try engine.dump(alloc);
    try testing.expectEqual(max, balance(state, h.miner));
    try testing.expectEqual(h.rich - 21_000, balance(state, h.alice));
    // The first committed flight is retained; the refused second one did not consume its nonce.
    var free = transfer(h.alice, 1, 1);
    free.max_fee = 0;
    try testing.expect((try engine.execute(try engine.encode(&.{free}), h.block)) == .committed);
}

test "deferred fees drain before launching the next queued batch" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try engine.load(&.{h.person(h.alice)});
    const first = try engine.encode(&.{transfer(h.alice, 0, 0)});
    const second = try engine.encode(&.{transfer(h.alice, 1, 0)});
    try engine.submit(first, h.block);
    try engine.submit(second, h.block);
    // Emulate debt from a long-lived queue without executing an impractically large prefix.
    // This is a host-accounting boundary test, not a claim that these two txs earned that debt.
    const debt: u256 = 1 << 192;
    engine.core.owed = debt - 21_000;
    engine.core.owed_to = h.miner;
    try testing.expect((try engine.finish()) == .committed);
    try testing.expectEqual(debt, engine.core.owed);
    const third = try engine.encode(&.{transfer(h.alice, 2, 0)});
    try engine.submit(third, h.block);
    try testing.expectEqual(@as(usize, 2), engine.pending());
    const flight = engine.core.flights[third.flight].?;
    try testing.expect(flight.phase == .queued);
    try testing.expectEqual(@as(u32, 0), flight.stats.launches);
    try testing.expect(flight.commands == null);
    try testing.expect(!engine.core.failed);
    try testing.expect((try engine.finish()) == .committed);
    try testing.expectEqual(@as(u256, 0), engine.core.owed);
    try testing.expectEqual(@as(usize, 1), engine.pending());
    try testing.expect(flight.commands != null);
    try testing.expect((try engine.finish()) == .committed);
    try testing.expectEqual(debt + 42_000, balance(try engine.dump(alloc), h.miner));
}

test "compiled mode pays fees once through serial replay on cold and warm executions" {
    var engine: gpu.engine.Engine = try .init(testing.allocator, .{
        .accounts = 256,
        .slots = 256,
        .max_txs = 16,
        .data_bytes = 1024,
        .tier = .compiled,
    });
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try engine.load(&.{
        h.person(h.alice),                                    .{ .address = h.miner, .balance = max - 1_000_000 },
        h.contract(h.cell, comptime code("1 0 sstore stop")),
    });
    var expected: u256 = max - 1_000_000;
    for (0..2) |nonce| {
        // Empty calldata is skipped by Manager.prepare and would never compile this fixture.
        var tx = h.call(h.alice, nonce, h.cell, 0, &.{ 0, 0, 0, 0 });
        tx.max_fee = 1;
        const batch = try engine.encode(&.{tx});
        try engine.submit(batch, h.block);
        const flight = engine.core.flights[batch.flight].?;
        try testing.expect(flight.input.uniform_min4);
        try testing.expect(flight.progress.plan.list()[0].how.unit != 0);
        const outcome = try engine.finish();
        try testing.expect(outcome == .committed);
        try testing.expect(outcome.committed.serial);
        // Existing serial replay uses the interpreter even when the speculative tier is compiled.
        try testing.expectEqual(@as(u32, 1), outcome.committed.interpreted);
        try testing.expectEqual(@as(u32, 0), outcome.committed.compiled);
        const receipts = try engine.receipts(alloc, outcome);
        try testing.expectEqual(types.Status.success, receipts[0].status);
        expected += receipts[0].gas_used;
        try testing.expectEqual(expected, balance(try engine.dump(alloc), h.miner));
    }
}

test "four flights preserve deferred fees through refusal and a beneficiary change" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try engine.load(&.{ h.person(h.alice), .{ .address = h.carol, .balance = max } });
    var deposit = transfer(h.carol, 0, max - 42_000);
    deposit.to = h.miner;
    deposit.max_fee = 0;
    // The first flight owes 21,000. The second commits another fee before its deposit
    // fills the beneficiary exactly; its final fee must refuse and undo only that flight.
    const first = try engine.encode(&.{transfer(h.alice, 0, 1)});
    const second = try engine.encode(&.{ transfer(h.alice, 1, 2), deposit, transfer(h.alice, 2, 5) });
    const third = try engine.encode(&.{transfer(h.alice, 1, 3)});
    const fourth = try engine.encode(&.{transfer(h.alice, 2, 4)});
    var block = h.block;
    block.coinbase = h.other_cell;
    try engine.submit(first, h.block);
    try engine.submit(second, h.block);
    try engine.submit(third, h.block);
    try engine.submit(fourth, block);
    try testing.expectEqual(@as(usize, 4), engine.pending());
    try testing.expect(engine.core.flights[third.flight].?.commands != null);
    try testing.expect(engine.core.flights[fourth.flight].?.commands == null);

    const one = try engine.finish();
    try testing.expect(one == .committed);
    try testing.expectEqual(@as(u32, 1), one.committed.native_transfers);
    try testing.expectEqual(@as(u256, 21_000), engine.core.owed);
    const saved = try engine.receipts(alloc, one);
    const refused = try engine.finish();
    try testing.expect(refused == .refused);
    try testing.expectEqual(@as(u32, 2), refused.refused.tx);
    try testing.expectEqual(types.Status.unsupported_tx, refused.refused.status);
    try testing.expectEqual(@as(u32, 0x100), refused.refused.detail);
    try testing.expectEqual(@as(u64, 42_000), engine.core.flights[second.flight].?.stats.gas);
    try testing.expectError(error.BatchRefused, engine.checkedView(refused));
    const three = try engine.finish();
    const four = try engine.finish();
    try testing.expect(three == .committed and four == .committed);
    try testing.expectEqual(@as(usize, 0), engine.pending());
    try testing.expectEqual(@as(u256, 0), engine.core.owed);
    try testing.expect(!engine.core.failed);
    for ([_]gpu.engine.Outcome{ one, three, four }) |outcome| {
        const view = try engine.checkedView(outcome);
        try testing.expectEqual(@as(usize, 1), view.receipts.len);
        try testing.expectEqual(@backingInt(types.Status.success), view.receipts[0].status);
        try testing.expectEqual(@as(u32, 21_000), view.receipts[0].gas_used);
    }
    try testing.expectEqualDeep(saved, try engine.receipts(alloc, one));
    const post = try engine.dump(alloc);
    try testing.expectEqual(h.rich - 63_008, balance(post, h.alice));
    try testing.expectEqual(@as(u256, 8), balance(post, h.bob));
    try testing.expectEqual(max, balance(post, h.carol));
    try testing.expectEqual(@as(u256, 42_000), balance(post, h.miner));
    try testing.expectEqual(@as(u256, 21_000), balance(post, h.other_cell));
    for (post) |account| {
        const nonce: u64 = if (std.mem.eql(u8, &account.address, &h.alice)) 3 else 0;
        try testing.expectEqual(nonce, account.nonce);
    }
    _ = try engine.reuse(first);
    try testing.expectError(error.StaleBatch, engine.checkedView(one));
    try testing.expectError(error.StaleBatch, engine.reuse(first));
    _ = try engine.checkedView(three);
    _ = try engine.checkedView(four);
}
