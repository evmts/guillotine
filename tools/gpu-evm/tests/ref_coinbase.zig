//! The fee recipient is paid after every transaction, and later transactions of the batch see it.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("ref_case.zig");

const types = gpu.types;
const expectEqual = std.testing.expectEqual;
const code = c.code;
const Arena = std.heap.ArenaAllocator;

const tip = 21_000 * 3;

test "a transaction sees the tips of the transactions before it" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const program = code(.{ .coinbase, .balance, 0, .mstore, 32, 0, .@"return" });
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{
            .{ .address = c.sender, .balance = c.rich },
            .{ .address = c.target, .code = program },
        },
        .txs = &.{
            c.call(0, c.target, 100_000),
            c.call(1, c.other, 21_000),
            c.call(2, c.other, 21_000),
            c.call(3, c.target, 100_000),
        },
    });
    try expectEqual(0, std.mem.readInt(u256, done.receipts[0].output[0..32], .big));
    const seen = std.mem.readInt(u256, done.receipts[3].output[0..32], .big);
    try expectEqual(@as(u256, done.receipts[0].gas_used) * 3 + 2 * tip, seen);
}

test "the coinbase spends its tips in the same batch" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    var pay = c.call(0, c.other, 21_000);
    pay.from = c.coinbase;
    pay.max_fee = 7;
    var receive = c.call(2, c.coinbase, 21_000);
    receive.value = 11;
    var txs: std.ArrayList(types.Transaction) = .empty;
    try txs.append(arena.allocator(), pay); // refused: no balance yet
    for (0..2) |nonce| try txs.append(arena.allocator(), c.call(nonce, c.other, 21_000));
    try txs.append(arena.allocator(), receive);
    try txs.append(arena.allocator(), pay); // refused: 3 tips of 63000 and 11 are 189011, a transfer costs 147000
    const done = try c.run(arena.allocator(), .{
        .accounts = &.{.{ .address = c.sender, .balance = c.rich }},
        .txs = txs.items,
    });
    try expectEqual(types.Status.bad_balance, done.receipts[0].status);
    try expectEqual(types.Status.success, done.receipts[4].status);
    try expectEqual(3 * tip + 11 - 21_000 * 7, c.balance(done.state, c.coinbase));
    try expectEqual(1, c.account(done.state, c.coinbase).?.nonce);
}

test "a coinbase that is created and destroyed burns its tip" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const creator = gpu.fuzz.case.hex("6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0").*;
    const place = gpu.fuzz.case.hex("343c43a37d37dff08ae8c4a11544c718abb4fcf8").*;
    var block = c.block;
    block.coinbase = place;
    var before = c.call(0, c.other, 21_000);
    before.from = creator;
    var create = c.call(1, null, 200_000);
    create.from = creator;
    create.data = code(.{ .address, .selfdestruct });
    const done = try c.run(arena.allocator(), .{
        .block = block,
        .accounts = &.{.{ .address = creator, .balance = c.rich }},
        .txs = &.{ before, create },
    });
    try expectEqual(types.Status.success, done.receipts[1].status);
    try expectEqual(null, c.account(done.state, place));
    try expectEqual(1, done.state.len);
}
