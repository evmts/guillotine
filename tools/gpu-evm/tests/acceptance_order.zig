//! Acceptance tests of ordering: writes and reads that interleave, rollback, retries, refusals.
const std = @import("std");
const gpu = @import("gpu");
const h = @import("acceptance_host.zig");
const types = gpu.types;
const testing = std.testing;

const alice = h.alice;
const bob = h.bob;
const carol = h.carol;
const cell = h.cell;
const other_cell = h.other_cell;
const door_a = h.door_a;
const door_b = h.door_b;
const door_c = h.door_c;
const vault = h.vault;
const reader = h.reader;
const factory = h.factory;
const link = h.link;
const lock = h.lock;
const picky = h.picky;
const delegated = h.delegated;
const rich = h.rich;
const number = h.number;
const cell_code = h.cell_code;
const reader_code = h.reader_code;
const vault_code = h.vault_code;
const factory_code = h.factory_code;
const link_code = h.link_code;
const lock_code = h.lock_code;
const picky_code = h.picky_code;
const delegation = h.delegation;
const door = h.door;
const undo = h.undo;
const ignore = h.ignore;
const word = h.word;
const run = h.run;
const refused = h.refused;
const person = h.person;
const contract = h.contract;
const call = h.call;
const shared = h.shared;
const madeAddress = h.madeAddress;

test "write-read-write: a present slot returns to its value" {
    const pre = shared(&.{.{ .key = 0, .value = 5 }});
    var r = try run(&pre, &.{
        call(alice, 0, door_a, 0, &word(7)),
        call(bob, 0, door_b, 0, &.{}),
        call(alice, 1, door_a, 0, &word(5)),
    });
    defer r.deinit();
    try testing.expectEqual(@as(u256, 7), try r.output(1));
    try testing.expectEqual(@as(u256, 5), r.slot(cell, 0));
    try r.speculated();
}

test "write-read-write: a slot is absent before and after" {
    const pre = shared(&.{});
    var r = try run(&pre, &.{
        call(alice, 0, door_a, 0, &word(1)),
        call(bob, 0, door_b, 0, &.{}),
        call(alice, 1, door_a, 0, &word(0)),
    });
    defer r.deinit();
    try testing.expectEqual(@as(u256, 1), try r.output(1));
    try testing.expectEqual(@as(u256, 0), r.slot(cell, 0));
    try r.speculated();
}

test "write-read-write: a balance returns to its value" {
    var bank = contract(vault, vault_code);
    bank.balance = 50;
    const pre = [_]types.Account{ person(alice), person(bob), bank, contract(reader, reader_code) };
    var r = try run(&pre, &.{
        call(alice, 0, vault, 100, &.{}),
        call(bob, 0, reader, 0, &word(number(vault))),
        call(alice, 1, vault, 0, &.{}),
    });
    defer r.deinit();
    try testing.expectEqual(@as(u256, 150), try r.output(1));
    try testing.expectEqual(@as(u256, 50), r.account(vault).?.balance);
    try testing.expectEqual(rich, r.account(alice).?.balance);
    try r.speculated();
}

test "write-read-write: an account is absent before and after" {
    const made = madeAddress();
    const pre = [_]types.Account{
        person(alice), person(bob), contract(reader, reader_code), contract(factory, factory_code),
    };
    var r = try run(&pre, &.{
        call(alice, 0, made, 100, &.{}),
        call(bob, 0, reader, 0, &word(number(made))),
        call(alice, 1, factory, 0, &.{}),
    });
    defer r.deinit();
    try testing.expectEqual(@as(u256, 100), try r.output(1));
    try testing.expectEqual(number(made), try r.output(2));
    try testing.expect(r.account(made) == null);
    try testing.expectEqual(rich, r.account(alice).?.balance);
    try r.speculated();
}

test "a write that rolls back is not a write" {
    var one = contract(cell, cell_code);
    one.storage = &.{.{ .key = 0, .value = 5 }};
    const pre = [_]types.Account{
        person(alice),                person(bob),                  person(carol),                    one,
        contract(door_a, undo(cell)), contract(door_b, door(cell)), contract(door_c, ignore(door_a)),
    };
    var r = try run(&pre, &.{
        call(alice, 0, door_a, 0, &word(7)), // the transaction reverts
        call(bob, 0, door_b, 0, &.{}),
        call(carol, 0, door_c, 0, &word(8)), // only an inner frame reverts
        call(bob, 1, door_b, 0, &.{}),
    });
    defer r.deinit();
    try testing.expectEqual(types.Status.revert, r.receipts[0].status);
    try testing.expectEqual(@as(u256, 5), try r.output(1));
    try testing.expectEqual(types.Status.success, r.receipts[2].status);
    try testing.expectEqual(@as(u256, 5), try r.output(3));
    try testing.expectEqual(@as(u256, 5), r.slot(cell, 0));
    try r.parallel();
}

test "what a rolled back transaction observed is still observed" {
    // tx1 reverts with a gas cost that depends on the value tx0 stores.
    const pre = shared(&.{.{ .key = 0, .value = 5 }}) ++ .{contract(door_c, undo(cell))};
    const txs = [_]types.Transaction{
        call(alice, 0, door_a, 0, &word(0)),
        call(bob, 0, door_c, 0, &word(5)),
    };
    var both = try run(&pre, &txs);
    defer both.deinit();
    // Storing 5 costs 100 gas on top of the cold access while the slot holds 5, and 20000 when it holds 0.
    var alone = try run(&pre, txs[1..]);
    defer alone.deinit();
    try testing.expectEqual(types.Status.revert, both.receipts[1].status);
    try testing.expectEqual(alone.receipts[0].gas_used + 19_900, both.receipts[1].gas_used);
    try both.speculated();
}

fn chain() [9]types.Account {
    return .{
        person(alice),             person(bob),                        person(carol),
        contract(cell, cell_code), contract(other_cell, cell_code),    contract(door_a, door(cell)),
        contract(link, link_code), contract(door_c, door(other_cell)), contract(picky, picky_code),
    };
}

test "transitive retries" {
    const pre = chain();
    var r = try run(&pre, &.{
        call(alice, 0, door_a, 0, &word(1)),
        call(bob, 0, link, 0, &.{}),
        call(carol, 0, door_c, 0, &.{}),
    });
    defer r.deinit();
    // The third group is clean until the second one runs again and stores 1 in other_cell.
    try testing.expectEqual(@as(u256, 1), try r.output(2));
    try testing.expectEqual(@as(u256, 1), r.slot(other_cell, 0));
    try testing.expect(r.stats.rounds > 2);
}

test "a value that changes and returns inside a transaction does not conflict" {
    const pre = [_]types.Account{
        person(alice),                person(bob),                  contract(lock, lock_code),
        contract(door_a, door(lock)), contract(door_b, door(lock)),
    };
    var r = try run(&pre, &.{ call(alice, 0, door_a, 0, &.{}), call(bob, 0, door_b, 0, &.{}) });
    defer r.deinit();
    try testing.expectEqual(types.Status.success, r.receipts[0].status);
    try testing.expectEqual(types.Status.success, r.receipts[1].status);
    try testing.expectEqual(@as(u256, 1), r.slot(lock, number(door_a)));
    try testing.expectEqual(@as(u256, 1), r.slot(lock, number(door_b)));
    try testing.expectEqual(@as(u256, 0), r.slot(lock, 0));
    try r.parallel();
}

test "a transaction that is unsupported only on stale state does not refuse the batch" {
    const pre = chain() ++ .{contract(delegated, &delegation)};
    var r = try run(&pre, &.{
        call(alice, 0, door_a, 0, &word(1)),
        call(bob, 0, link, 0, &.{}),
        call(carol, 0, picky, 0, &.{}),
    });
    defer r.deinit();
    try testing.expectEqual(types.Status.success, r.receipts[2].status);
    try testing.expectEqual(@as(u256, 1), r.slot(other_cell, 0));
}

test "a refusal names the smallest unsupported transaction and changes nothing" {
    const pre = shared(&.{.{ .key = 0, .value = 5 }});
    var txs = [_]types.Transaction{
        call(alice, 0, door_a, 0, &word(7)),
        call(bob, 0, door_b, 0, &.{}),
        call(carol, 0, bob, 1, &.{}),
        call(carol, 1, bob, 1, &.{}),
    };
    txs[2].kind = .blob;
    txs[3].kind = .blob;
    try refused(&pre, &txs, 2, .unsupported_tx);
}

test "an invalid transaction changes nothing and the batch continues" {
    const pre = [_]types.Account{ person(alice), person(bob) };
    var r = try run(&pre, &.{
        call(alice, 1, carol, 5, &.{}), // nonce too high
        call(alice, 0, carol, 6, &.{}),
        call(bob, 0, carol, rich + 1, &.{}), // more than the balance
        call(bob, 0, carol, 7, &.{}),
    });
    defer r.deinit();
    try testing.expectEqual(types.Status.bad_nonce, r.receipts[0].status);
    try testing.expectEqual(types.Status.success, r.receipts[1].status);
    try testing.expectEqual(types.Status.bad_balance, r.receipts[2].status);
    try testing.expectEqual(types.Status.success, r.receipts[3].status);
    try testing.expectEqual(@as(u256, 13), r.account(carol).?.balance);
    try testing.expectEqual(@as(u64, 1), r.account(alice).?.nonce);
}
