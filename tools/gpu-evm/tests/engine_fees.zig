//! Direct CPU/GPU fee regressions and the two documented fuzzer seeds. Link the CPU reference.
const std = @import("std");
const gpu = @import("gpu");
const h = @import("acceptance_host.zig");
const code = @import("acceptance_asm.zig").code;
const types = gpu.types;
const testing = std.testing;

fn agree(
    arena: std.mem.Allocator,
    engine: *gpu.engine.Engine,
    reference: *gpu.ref.Reference,
    txs: []const types.Transaction,
    block: types.Block,
) !gpu.engine.Stats {
    const outcome = try engine.execute(try engine.encode(txs), block);
    // Legal fixtures must execute. Refusal is not counted as agreement.
    try testing.expect(outcome == .committed);
    const report = gpu.diff.compare(.{
        .receipts = try reference.execute(arena, txs, block),
        .state = try reference.dump(arena),
    }, .{
        .receipts = try engine.receipts(arena, outcome),
        .state = try engine.dump(arena),
    });
    try testing.expect(report.equal());
    return outcome.committed;
}

test "legal high coinbase spending agrees with CPU across warm batches and forks" {
    for ([_]types.Fork{ .cancun, .prague, .osaka }) |fork| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var engine: gpu.engine.Engine = try .init(testing.allocator, .{
            .accounts = 64,
            .slots = 64,
            .max_txs = 16,
            .data_bytes = 1024,
            .fork = fork,
            .promote_hot_contracts = false,
        });
        defer engine.deinit();
        var reference = try gpu.ref.Reference.init(testing.allocator, fork);
        defer reference.deinit();
        const pre = [_]types.Account{ h.person(h.alice), .{ .address = h.miner, .balance = std.math.maxInt(u256) } };
        try engine.load(&pre);
        try reference.load(&pre);
        for (0..3) |batch| {
            const nonce: u64 = @intCast(batch * 2);
            const txs = [_]types.Transaction{
                .{ .from = h.miner, .to = h.bob, .nonce = nonce, .gas_limit = 21_000, .max_fee = 1, .value = 21_000 },
                .{ .from = h.alice, .to = h.bob, .nonce = nonce, .gas_limit = 21_000, .max_fee = 1 },
                .{ .from = h.miner, .to = h.bob, .nonce = nonce + 1, .gas_limit = 21_000, .max_fee = 1, .value = 21_000 },
                .{ .from = h.alice, .to = h.bob, .nonce = nonce + 1, .gas_limit = 21_000, .max_fee = 1 },
            };
            const stats = try agree(alloc, &engine, &reference, &txs, h.block);
            try testing.expect(stats.serial);
        }
    }
}

test "warm coinbase access, gas refunds and reverted writes agree with CPU on both tiers" {
    for ([_]gpu.engine.Tier{ .interpreter, .compiled }) |tier| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var engine: gpu.engine.Engine = try .init(testing.allocator, .{
            .accounts = 64,
            .slots = 64,
            .max_txs = 16,
            .data_bytes = 1024,
            .tier = tier,
            .promote_hot_contracts = false,
        });
        defer engine.deinit();
        var reference = try gpu.ref.Reference.init(testing.allocator, .osaka);
        defer reference.deinit();
        var contract = h.contract(h.cell, comptime code(
            "calldatasize @undo jumpi 0 0 sstore coinbase balance 0 mstore 32 0 return" ++
                " undo: 7 0 sstore coinbase balance pop 0 0 revert",
        ));
        contract.storage = &.{.{ .key = 0, .value = 1 }};
        const pre = [_]types.Account{
            h.person(h.alice), .{ .address = h.miner, .balance = std.math.maxInt(u256) - 1_000_000 }, contract,
        };
        try engine.load(&pre);
        try reference.load(&pre);
        var block = h.block;
        block.base_fee = 1;
        for (0..2) |batch| {
            var txs: [3]types.Transaction = undefined;
            for (&txs, 0..) |*tx, i| {
                tx.* = h.call(h.alice, batch * 3 + i, h.cell, 11, if (i == 1) &.{1} else &.{});
                tx.kind = .dynamic_fee;
                tx.max_fee = 3;
                tx.priority_fee = 3; // effective tip is capped to max_fee - base_fee = 2
            }
            const stats = try agree(alloc, &engine, &reference, &txs, block);
            try testing.expect(stats.serial);
            try testing.expectEqual(@as(u32, txs.len), stats.interpreted + stats.compiled);
        }
    }
}

test "documented fee overflow seeds preserve refusal and CPU comparison contracts" {
    const seeds = [_]struct { seed: u64, limits: gpu.fuzz.subject.Limits }{
        .{ .seed = 2350, .limits = .normal },
        .{ .seed = 40232, .limits = .tight },
    };
    for (seeds) |entry| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var subject = try gpu.fuzz.subject.Gpu.init(testing.allocator, .{ .limits = entry.limits });
        defer subject.deinit();
        var reference = try gpu.ref.Reference.init(testing.allocator, .osaka);
        defer reference.deinit();
        const generated = try gpu.fuzz.batch.generate(alloc, entry.seed, .{});
        var stats: gpu.fuzz.check.Stats = .{};
        const failure = try gpu.fuzz.check.check(alloc, try generated.plan(alloc), subject.subject(), &reference, &stats);
        try testing.expect(failure == null);
        // Both seeds must exercise rollback and still execute the supported prefix.
        try testing.expect(subject.totals.refused > 0);
        try testing.expect(stats.txs > 0);
    }
}

test "partial fee chunks with duplicate senders agree with CPU after resident reuse" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var engine: gpu.engine.Engine = try .init(testing.allocator, .{
        .accounts = 64,
        .slots = 64,
        .max_txs = 259,
        .data_bytes = 1024,
        .promote_hot_contracts = false,
    });
    defer engine.deinit();
    var reference = try gpu.ref.Reference.init(testing.allocator, .osaka);
    defer reference.deinit();
    const funds: u256 = 1 << 200;
    const pre = [_]types.Account{
        .{ .address = h.alice, .balance = funds }, h.contract(h.reader, h.reader_code),
    };
    const input = h.word(h.number(h.miner));
    var txs: [259]types.Transaction = undefined;
    txs[0] = h.call(h.alice, 0, h.reader, 0, &input);
    txs[0].max_fee = 1;
    var middle: u256 = 0;
    for (txs[1..258], 1..) |*tx, i| {
        const price: u256 = (@as(u256, 1) << 96) + i;
        tx.* = .{
            .from = h.alice,
            .to = h.bob,
            .nonce = @intCast(i),
            .gas_limit = 21_000,
            .max_fee = price,
            .value = 1,
        };
        middle += 21_000 * price;
    }
    txs[258] = h.call(h.alice, 258, h.reader, 0, &input);
    txs[258].max_fee = 2;
    var previous: ?gpu.engine.Batch = null;
    for (0..2) |_| {
        try engine.load(&pre);
        try reference.load(&pre);
        const batch = if (previous) |old| try engine.reuse(old) else try engine.encode(&txs);
        const outcome = try engine.execute(batch, h.block);
        try testing.expect(outcome == .committed);
        try testing.expect(outcome.committed.serial and outcome.committed.parts >= 4);
        try testing.expect(!engine.core.flights[batch.flight].?.input.unique_senders);
        const receipts = try engine.receipts(alloc, outcome);
        const expected = try reference.execute(alloc, &txs, h.block);
        const post = try engine.dump(alloc);
        const report = gpu.diff.compare(
            .{ .receipts = expected, .state = try reference.dump(alloc) },
            .{ .receipts = receipts, .state = post },
        );
        try testing.expect(report.equal());
        // The middle part is [1, 258): two FeeParts, with a one-transaction tail.
        // The final reader observes its fees exactly once, before paying its own fee.
        try testing.expectEqualSlices(u8, &h.word(0), receipts[0].output);
        const seen = middle + receipts[0].gas_used;
        try testing.expectEqualSlices(u8, &h.word(seen), receipts[258].output);
        const total = seen + @as(u256, receipts[258].gas_used) * 2;
        for (post) |account| {
            if (std.mem.eql(u8, &account.address, &h.miner)) try testing.expectEqual(total, account.balance);
            if (std.mem.eql(u8, &account.address, &h.alice)) {
                try testing.expectEqual(funds - total - 257, account.balance);
                try testing.expectEqual(@as(u64, 259), account.nonce);
            }
        }
        const view = try engine.checkedView(outcome);
        try testing.expectEqual(receipts.len, view.receipts.len);
        try testing.expectEqualSlices(
            u8,
            receipts[258].output,
            std.mem.sliceAsBytes(view.out)[@as(usize, view.receipts[258].out_off) * 4 ..][0..32],
        );
        previous = batch;
    }
}
