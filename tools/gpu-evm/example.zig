//! A complete run on one page: a state, a batch of transactions, the GPU, its receipts, and the same batch on
//! the CPU to check every receipt and the whole state.
//!
//!     zig build gpu-evm-example
const std = @import("std");
const gpu = @import("gpu");
const cli = @import("cli.zig");
const types = gpu.types;

const users = 4096;
const gwei: u256 = 1_000_000_000;
const ether: u256 = 1_000_000_000 * gwei;

const ledger: types.Address = @splat(0xa1);
/// storage[caller] += word, then LOG1(word, topic caller). A zero word reverts.
const ledger_code = [_]u8{
    0x60, 0x00, 0x35, // word = CALLDATALOAD(0)
    0x80, 0x15, 0x60, 0x18, 0x57, // if (word == 0) goto 0x18
    0x33, 0x54, 0x81, 0x01, 0x33, 0x55, // SSTORE(caller, SLOAD(caller) + word)
    0x60, 0x00, 0x52, // MSTORE(0, word)
    0x33, 0x60, 0x20, 0x60, 0x00, 0xa1, 0x00, // LOG1(0, 32, caller), STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x18: REVERT(0, 0)
};
const counter: types.Address = @splat(0xc1);
/// storage[0] += 1 and returns the new count: every call depends on the call before it.
const counter_code = [_]u8{
    0x60, 0x00, 0x54, 0x60, 0x01, 0x01, // count = SLOAD(0) + 1
    0x80, 0x60, 0x00, 0x55, // SSTORE(0, count)
    0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3, // return count
};

const block: types.Block = .{ .coinbase = @splat(0xfe), .number = 100, .timestamp = 1_800_000_000, .base_fee = 7 * gwei };

fn user(i: usize) types.Address {
    var address: types.Address = @splat(0x11);
    std.mem.writeInt(u32, address[16..20], @intCast(i % users), .big);
    return address;
}

fn state(arena: std.mem.Allocator) ![]types.Account {
    const accounts = try arena.alloc(types.Account, users + 2);
    for (accounts[0..users], 0..) |*account, i| account.* = .{ .address = user(i), .balance = ether };
    accounts[users] = .{ .address = ledger, .nonce = 1, .code = &ledger_code };
    accounts[users + 1] = .{ .address = counter, .nonce = 1, .code = &counter_code };
    return accounts;
}

/// One transaction per user: payments, ledger entries, 64 calls of the counter, 64 reverts, 64 wrong nonces.
fn batch(arena: std.mem.Allocator) ![]types.Transaction {
    const txs = try arena.alloc(types.Transaction, users);
    const words = try arena.alloc([32]u8, users);
    for (txs, words, 0..) |*tx, *word, i| {
        std.mem.writeInt(u256, word, i, .big);
        tx.* = .{ .kind = .dynamic_fee, .from = user(i), .to = ledger, .gas_limit = 100_000, .max_fee = 20 * gwei, .priority_fee = gwei };
        switch (i % 64) {
            0 => tx.to = counter,
            1 => tx.data = &@as([32]u8, @splat(0)),
            2 => tx.nonce = 5,
            else => if (i % 2 == 0) {
                tx.data = word;
            } else {
                tx.to = user(i * 7 + 3);
                tx.value = i * gwei;
                tx.gas_limit = 21_000;
            },
        }
    }
    return txs;
}

const usage =
    \\guillotine-gpu-example [--help]
    \\  Compare 4,096 GPU transactions with the CPU and check that a refused batch leaves state unchanged.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (cli.help(argv)) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    if (argv.len > 1) {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    }
    try run(init, arena);
    return 0;
}

fn run(init: std.process.Init, arena: std.mem.Allocator) !void {
    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    const accounts = try state(arena);
    const txs = try batch(arena);

    var engine: gpu.engine.Engine = try .init(std.heap.c_allocator, .{
        .accounts = 2 * users,
        .slots = 2 * users,
        .max_txs = users,
        .data_bytes = 32 * users,
    });
    defer engine.deinit();
    try engine.load(accounts);
    const outcome = try engine.execute(try engine.encode(txs), block);
    const stats = try committed(out, outcome);
    const receipts = try engine.receipts(arena, outcome);
    const after = try engine.dump(arena);

    var cpu: gpu.ref.Reference = try .init(std.heap.c_allocator, .osaka);
    defer cpu.deinit();
    try cpu.load(accounts);
    const expected = try cpu.execute(arena, txs, block);
    const report = gpu.diff.compare(
        .{ .receipts = expected, .state = try cpu.dump(arena) },
        .{ .receipts = receipts, .state = after },
    );
    if (!report.equal()) {
        try out.print("GPU and CPU differ:\n{f}\n", .{report});
        try out.flush();
        return error.ResultsDiffer;
    }

    try out.print("{s}: {d} transactions, {d} opcodes, {d} gas\n", .{
        engine.core.dev.info().text(), txs.len, stats.steps, stats.gas,
    });
    var classes: std.EnumArray(types.Class, u32) = .initFill(0);
    for (receipts) |receipt| classes.getPtr(receipt.status.class()).* += 1;
    try out.print("success {d}, revert {d}, invalid {d}\n", .{
        classes.get(.success), classes.get(.revert), classes.get(.invalid),
    });
    for ([_]usize{ 0, 1, 2, 3, 4, 64 }) |i| {
        const receipt = receipts[i];
        try out.print("  tx {d}: {t}, {d} gas, {d} logs, output 0x{x}\n", .{
            i, receipt.status, receipt.gas_used, receipt.logs.len, receipt.output,
        });
    }
    try out.print("{d} rounds, {d} conflicting records, {d} groups of transactions at the end\n", .{
        stats.rounds, stats.conflicts, stats.groups,
    });
    try out.print("device {d} us, submission to result {d} us (first batch, cold)\n", .{
        stats.gpu_ns / 1000, stats.wall_ns / 1000,
    });
    try out.print("all {d} receipts and {d} accounts equal the CPU reference\n", .{ receipts.len, after.len });

    // A batch with something the engine does not run is refused as a whole, before anything changes.
    var mixed = [_]types.Transaction{ txs[3], txs[5] };
    mixed[0].nonce = 1;
    mixed[1] = .{ .kind = .blob, .from = user(5), .to = user(6), .nonce = 1, .gas_limit = 21_000, .max_fee = 20 * gwei };
    const refusal = try checkRefusal(try engine.execute(try engine.encode(&mixed), block));
    try out.print("second batch: transaction {d} refused ({t})", .{ refusal.tx, refusal.status });
    var unchanged: gpu.diff.Report = .{};
    gpu.diff.compareStates(&unchanged, after, try engine.dump(arena));
    if (!unchanged.equal()) return error.RefusalChangedState;
    try out.writeAll(", state unchanged\n");
    try out.flush();
}

fn committed(out: *std.Io.Writer, outcome: gpu.engine.Outcome) !gpu.engine.Stats {
    switch (outcome) {
        .committed => |stats| return stats,
        .refused => |refusal| {
            try out.print("transaction {d} refused: {t}\n", .{ refusal.tx, refusal.status });
            try out.flush();
            return error.UnexpectedRefusal;
        },
    }
}

fn checkRefusal(outcome: gpu.engine.Outcome) !gpu.engine.rounds.Refusal {
    switch (outcome) {
        .committed => return error.RefusalExpected,
        .refused => |refusal| {
            if (refusal.tx != 1 or refusal.status != .unsupported_tx) return error.WrongRefusal;
            return refusal;
        },
    }
}

test "the checked example needs a committed first batch" {
    const refused: gpu.engine.Outcome = .{ .refused = .{ .tx = 7, .status = .unsupported_tx, .detail = 0 } };
    var buf: [128]u8 = undefined;
    var out = std.Io.Writer.Discarding.init(&buf);
    try std.testing.expectError(error.UnexpectedRefusal, committed(&out.writer, refused));
    const stats = try committed(&out.writer, .{ .committed = .{ .gas = 21_000 } });
    try std.testing.expectEqual(21_000, stats.gas);
}

test "the second batch must reject the blob transaction for the expected reason" {
    try std.testing.expectError(error.RefusalExpected, checkRefusal(.{ .committed = .{} }));
    for ([_]u32{ 0, 1, 2, std.math.maxInt(u32) }) |tx| {
        for (std.enums.values(types.Status)) |status| {
            const result: gpu.engine.Outcome = .{ .refused = .{ .tx = tx, .status = status, .detail = 0 } };
            if (tx == 1 and status == .unsupported_tx) {
                _ = try checkRefusal(result);
            } else {
                try std.testing.expectError(error.WrongRefusal, checkRefusal(result));
            }
        }
    }
}
