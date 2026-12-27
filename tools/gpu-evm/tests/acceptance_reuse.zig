//! Resident sender evidence versus fresh strict-interpreter schedules.
const std = @import("std");
const gpu = @import("gpu");
const h = @import("acceptance_host.zig");
const code = @import("acceptance_asm.zig").code;
const types = gpu.types;
const testing = std.testing;

fn newEngine(tier: gpu.engine.Tier) !gpu.engine.Engine {
    return .init(testing.allocator, .{
        .accounts = 32,
        .slots = 32,
        .max_txs = 16,
        .data_bytes = 4096,
        .tier = tier,
        .promote_hot_contracts = false,
    });
}

// Mapping supplies no sender hints, so even a small batch exercises learning from scheduling.
fn mapped(engine: *gpu.engine.Engine, txs: []const types.Transaction) !gpu.engine.Batch {
    const room = try engine.map(txs.len, 4096, 0);
    const input = gpu.batch.encode(&engine.core.pool, txs, room.arrays);
    try testing.expect(input.fits and input.reject == null);
    return engine.seal(room);
}

fn equal(a: *gpu.engine.Engine, actual: gpu.engine.Outcome, b: *gpu.engine.Engine, expected: gpu.engine.Outcome) !void {
    try testing.expect(actual == .committed and expected == .committed);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const report = gpu.diff.compare(
        .{ .receipts = try b.receipts(alloc, expected), .state = try b.dump(alloc) },
        .{ .receipts = try a.receipts(alloc, actual), .state = try a.dump(alloc) },
    );
    try testing.expect(report.equal());
}

fn counter(comptime step: []const u8) []const u8 {
    return comptime code("0 sload @shared jumpi 1 caller sstore caller sload 0 mstore 32 0 return " ++
        "shared: 1 sload " ++ step ++ " add 1 sstore 1 sload 0 mstore 32 0 return");
}

test "resident sender evidence survives snapshots but never suppresses new conflicts or code selection" {
    var a = try newEngine(.compiled);
    defer a.deinit();
    var b = try newEngine(.interpreter);
    defer b.deinit();
    var slots = [_]types.Slot{ .{ .key = 0, .value = 0 }, .{ .key = 1, .value = 10 } };
    var pre = [_]types.Account{ h.person(h.alice), h.person(h.bob), h.person(h.carol), h.contract(h.cell, counter("1")) };
    pre[3].storage = &slots;
    var txs = [_]types.Transaction{
        h.call(h.alice, 0, h.cell, 0, &.{ 0, 0, 0, 0 }),
        h.call(h.bob, 0, h.cell, 0, &.{ 0, 0, 0, 0 }),
        h.call(h.carol, 0, h.cell, 0, &.{ 0, 0, 0, 0 }),
    };
    var previous: ?gpu.engine.Batch = null;
    for (0..5) |iteration| {
        slots[0].value = if (iteration == 1 or iteration == 2) 1 else 0;
        slots[1].value = 10 + iteration;
        pre[3].code = if (iteration == 2) counter("2") else counter("1");
        try a.load(&pre);
        try b.load(&pre);
        const batch = if (previous) |old| try a.reuse(old) else try mapped(&a, &txs);
        const flight = a.core.flights[batch.flight].?;
        try testing.expectEqual(previous != null, flight.input.unique_senders);
        const actual = try a.execute(batch, h.block);
        const expected = try b.execute(try mapped(&b, &txs), h.block);
        try equal(&a, actual, &b, expected);
        try testing.expect(flight.input.unique_senders);
        try testing.expectEqual(@as(u32, 3), actual.committed.compiled);
        if (slots[0].value == 1) {
            try testing.expect(actual.committed.conflicts > 0 and actual.committed.rounds > 1);
        } else try testing.expectEqual(@as(u32, 0), actual.committed.conflicts);
        previous = batch;
    }

    // The same flight/count with changed senders must be scheduled again, in transaction order.
    txs[2].from = h.alice;
    txs[2].nonce = 1;
    for (0..3) |variant| {
        if (variant == 1) std.mem.swap(types.Transaction, &txs[0], &txs[2]); // Nonce order reversed.
        try a.load(&pre);
        try b.load(&pre);
        const batch = if (variant == 2) try mapped(&a, &txs) else try a.encode(&txs);
        try testing.expectError(error.StaleBatch, a.reuse(previous.?));
        const flight = a.core.flights[batch.flight].?;
        try testing.expect(!flight.input.unique_senders);
        const actual = try a.execute(batch, h.block);
        const expected = try b.execute(try mapped(&b, &txs), h.block);
        try equal(&a, actual, &b, expected);
        try testing.expect(!flight.input.unique_senders);
        previous = batch;
    }
}

test "resident sender evidence follows its flight when queued batch order changes" {
    var a = try newEngine(.compiled);
    defer a.deinit();
    var b = try newEngine(.interpreter);
    defer b.deinit();
    const pre = [_]types.Account{ h.person(h.alice), h.contract(h.cell, counter("1")) };
    const txs = [_]types.Transaction{
        h.call(h.alice, 0, h.cell, 0, &.{ 0, 0, 0, 0 }),
        h.call(h.alice, 1, h.cell, 0, &.{ 0, 0, 0, 0 }),
    };
    try a.load(&pre);
    // Reserve both flights before either finishes so their handles remain live.
    var handles = [_]gpu.engine.Batch{ try mapped(&a, txs[0..1]), try mapped(&a, txs[1..2]) };
    try a.submit(handles[0], h.block);
    try a.submit(handles[1], h.block);
    _ = try a.finish();
    _ = try a.finish();
    for ([_][2]usize{ .{ 1, 0 }, .{ 0, 1 } }) |order| {
        try a.load(&pre);
        try b.load(&pre);
        for (&handles) |*handle| handle.* = try a.reuse(handle.*);
        const fresh = [_]gpu.engine.Batch{ try mapped(&b, txs[0..1]), try mapped(&b, txs[1..2]) };
        for (order) |i| {
            try a.submit(handles[i], h.block);
            try b.submit(fresh[i], h.block);
        }
        const actual0 = try a.finish();
        const expected0 = try b.finish();
        const actual1 = try a.finish();
        const expected1 = try b.finish();
        try equal(&a, actual0, &b, expected0);
        try equal(&a, actual1, &b, expected1);
    }
}

fn recoverBindings(fail_after: usize, indices: bool) !void {
    var a = try newEngine(.interpreter);
    defer a.deinit();
    const pre = [_]types.Account{ h.person(h.alice), h.person(h.bob) };
    const txs = [_]types.Transaction{h.call(h.alice, 0, h.bob, 7, &.{})};
    try a.load(&pre);
    const batch = try a.encode(&txs);
    const flight = a.core.flights[batch.flight].?;
    const world = &a.core.world;
    const class = gpu.engine.lanes.count;
    flight.bind(world, class, null);
    if (indices) {
        world.strain = 3;
        world.dev.fail_after = fail_after;
        defer world.dev.fail_after = null;
        try testing.expectError(error.OutOfGpuMemory, world.relax());
    } else {
        flight.count().* = .{ .access = flight.caps.access + 1 };
        flight.dev.fail_after = fail_after;
        defer flight.dev.fail_after = null;
        try testing.expectError(error.OutOfGpuMemory, flight.reserveOutput());
    }
    // Simulate an aborted run. Check the table before any kernel can dereference it.
    a.core.failed = true;
    try a.load(&pre);
    flight.bind(world, class, null);
    const table = flight.tables[class].slice(gpu.abi.Gpu)[0];
    try testing.expectEqual(flight.access.address, table.access);
    try testing.expectEqual(flight.pairs.address, table.spare[1]);
    try testing.expectEqual(world.accts.index.address, table.acct_index);
    try testing.expectEqual(world.slots.index.address, table.slot_index);

    var b = try newEngine(.interpreter);
    defer b.deinit();
    try b.load(&pre);
    try equal(&a, try a.execute(batch, h.block), &b, try b.execute(try b.encode(&txs), h.block));
}

test "binding recovery after partial output growth" {
    for (0..3) |i| try recoverBindings(i, false);
}

test "binding recovery after partial index growth" {
    for (0..2) |i| try recoverBindings(i, true);
}
