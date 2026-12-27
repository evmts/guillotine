//! Directed GPU tests for the opt-in synthetic quote reduction.
const std = @import("std");
const gpu = @import("gpu");
const reduce = gpu.mev_reduce;

test "quote reduction handles tails, high limbs, ties, and reused output buffers" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var reducer = try reduce.Reducer.init(dev, 513);
    defer reducer.deinit();
    var receipts = try dev.buffer(513 * @sizeOf(gpu.abi.Receipt));
    defer receipts.deinit();
    var outputs = try dev.buffer(513 * 32);
    defer outputs.deinit();
    const addresses = reduce.Source{
        .receipts = receipts.address,
        .out = outputs.address,
        .count = 513,
        .out_words = 513 * 8,
        .log_words = 0,
    };
    const step: u256 = (@as(u256, 1) << 128) + 17;
    const price: u256 = (@as(u256, 1) << 160) + 23;
    for ([_]u32{ 1, 255, 256, 257, 511, 512, 513 }) |count| {
        var source = addresses;
        source.count = count;
        for ([_]bool{ true, false }) |winning| {
            for (receipts.slice(gpu.abi.Receipt)[0..count], 0..) |*receipt, i| {
                receipt.* = .{ .status = 2, .gas_used = @intCast(7 + i % 3), .out_off = @intCast(i * 8), .out_len = 32 };
                const cost = step * (i % 5 + 1) + price * receipt.gas_used;
                const net: u256 = if (winning) (@as(u256, 1) << 224) + 3 else 0;
                std.mem.writeInt(u256, outputs.ptr[i * 32 ..][0..32], cost + net, .big);
            }
            const allocated = dev.allocated();
            const result = try reducer.run(source, .{ .count = count, .sizes = 5, .step = step, .price = price });
            try std.testing.expectEqual(@as(usize, if (winning) count else 0), result.ranking.profitable);
            try std.testing.expectEqual(winning, result.ranking.best != null);
            if (result.ranking.best) |best| {
                try std.testing.expectEqual(@as(usize, 0), best.index);
                try std.testing.expectEqual((@as(u256, 1) << 224) + 3, best.net);
                try std.testing.expectEqual(step + price * 7 + best.net, best.output);
                try std.testing.expectEqual(price * 7, best.gas_cost);
            }
            try std.testing.expectEqual(@as(u32, (count + 255) / 256), result.groups);
            try std.testing.expect(result.device_ns > 0);
            try std.testing.expectEqual(allocated, dev.allocated());
        }
    }
    var single = addresses;
    single.count = 1;
    receipts.slice(gpu.abi.Receipt)[0] = .{ .status = 2, .out_len = 32 };
    std.mem.writeInt(u256, outputs.ptr[0..32], std.math.maxInt(u256), .big);
    for ([_]u256{ std.math.maxInt(u256), @as(u256, 1) << 224, @as(u256, 1) << 255 }) |output| {
        std.mem.writeInt(u256, outputs.ptr[0..32], output, .big);
        const maximum = try reducer.run(single, .{ .count = 1, .sizes = 1, .step = 1, .price = 0 });
        try std.testing.expectEqual(output - 1, maximum.ranking.best.?.net);
    }
    std.mem.writeInt(u256, outputs.ptr[0..32], std.math.maxInt(u256), .big);
    const even = try reducer.run(single, .{
        .count = 1,
        .sizes = 1,
        .step = std.math.maxInt(u256),
        .price = 0,
    });
    try std.testing.expectEqual(@as(usize, 0), even.ranking.profitable);
    @memset(outputs.ptr[0..outputs.len], 0);
    for (receipts.slice(gpu.abi.Receipt), 0..) |*receipt, i| {
        receipt.* = .{ .status = 2, .out_off = @intCast(i * 8), .out_len = 32 };
    }
    for ([_]usize{ 255, 256, 512 }) |i| std.mem.writeInt(u256, outputs.ptr[i * 32 ..][0..32], 2, .big);
    const tied = try reducer.run(addresses, .{ .count = 513, .sizes = 1, .step = 1, .price = 0 });
    try std.testing.expectEqual(@as(usize, 3), tied.ranking.profitable);
    try std.testing.expectEqual(@as(usize, 255), tied.ranking.best.?.index);
}

test "quote reduction validates losing receipts and detects arithmetic overflow" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var reducer = try reduce.Reducer.init(dev, 257);
    defer reducer.deinit();
    var receipts = try dev.buffer(257 * @sizeOf(gpu.abi.Receipt));
    defer receipts.deinit();
    var outputs = try dev.buffer(257 * 32);
    defer outputs.deinit();
    const source = reduce.Source{
        .receipts = receipts.address,
        .out = outputs.address,
        .count = 257,
        .out_words = 257 * 8,
        .log_words = 0,
    };
    for (receipts.slice(gpu.abi.Receipt), 0..) |*receipt, i| {
        receipt.* = .{ .status = 2, .gas_used = 1, .out_off = @intCast(i * 8), .out_len = 32 };
    }
    const config: reduce.Settings = .{ .count = 257, .sizes = 2, .step = 1, .price = 1 };
    const last = &receipts.slice(gpu.abi.Receipt)[256];
    const valid = last.*;
    for (0..8) |mutation| {
        last.* = valid;
        switch (mutation) {
            0 => last.status = 1,
            1 => last.out_len = 31,
            2 => last.out_len = 33,
            3 => last.out_off = std.math.maxInt(u32),
            4 => last.log_count = 1,
            5 => last.log_words = 1,
            6 => last.log_off = 1,
            7 => last.created.w[4] = 1,
            else => return error.BadTestCase,
        }
        try std.testing.expectError(error.InvalidQuote, reducer.run(source, config));
    }
    last.* = valid;
    var short = source;
    short.out_words -= 1;
    try std.testing.expectError(error.InvalidQuote, reducer.run(short, config));
    var overflow = config;
    overflow.step = std.math.maxInt(u256);
    try std.testing.expectError(error.QuoteOverflow, reducer.run(source, overflow));
    overflow = config;
    overflow.price = std.math.maxInt(u256);
    last.gas_used = 2;
    try std.testing.expectError(error.QuoteOverflow, reducer.run(source, overflow));
    last.* = valid;
    try std.testing.expectError(error.QuoteOverflow, reducer.run(source, overflow));
    try std.testing.expectEqual(@as(usize, 0), (try reducer.run(source, config)).ranking.profitable);
    var bad = config;
    bad.count = 0;
    try std.testing.expectError(error.BadReductionSize, reducer.run(source, bad));
    bad = config;
    bad.sizes = 0;
    try std.testing.expectError(error.BadReductionSize, reducer.run(source, bad));
    bad = config;
    bad.count -= 1;
    try std.testing.expectError(error.BadReductionSize, reducer.run(source, bad));
}

test "quote reduction matches independent full width oracle, seed 901257" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var reducer = try reduce.Reducer.init(dev, 65536);
    defer reducer.deinit();
    var receipts = try dev.buffer(65536 * @sizeOf(gpu.abi.Receipt));
    defer receipts.deinit();
    var outputs = try dev.buffer(65536 * 32);
    defer outputs.deinit();
    var counters = try dev.buffer(@sizeOf(gpu.abi.Counters));
    defer counters.deinit();
    var rng = std.Random.DefaultPrng.init(901257);
    for ([_]u32{ 1, 257, 1025, 65536 }) |count| {
        const settings: reduce.Settings = .{
            .count = count,
            .sizes = 512,
            .step = (@as(u256, 1) << 190) + 250000000000000000,
            .price = (@as(u256, 1) << 192) + 10000000000000,
        };
        var expected: reduce.Ranking = .{};
        for (receipts.slice(gpu.abi.Receipt)[0..count], 0..) |*receipt, i| {
            const gas = rng.random().int(u32);
            const cost = settings.step * (i % settings.sizes + 1) + settings.price * gas;
            const value = switch (i % 5) {
                0 => cost,
                1 => cost - 1,
                2 => cost + 1,
                else => rng.random().int(u256),
            };
            // 131 is coprime to every count here: deliberately permute arena locations.
            const slot = (i * 131 + 17) % count;
            receipt.* = .{ .status = 2, .gas_used = gas, .out_off = @intCast(slot * 8), .out_len = 32 };
            std.mem.writeInt(u256, outputs.ptr[slot * 32 ..][0..32], value, .big);
            // Host u256 arithmetic is independent of the shader's eight-limb operations.
            if (value <= cost) continue;
            expected.profitable += 1;
            const net = value - cost;
            if (expected.best == null or net > expected.best.?.net) {
                expected.best = .{ .index = i, .net = net, .output = value, .gas_cost = settings.price * gas };
            }
        }
        counters.slice(gpu.abi.Counters)[0] = .{ .committed = 1, .out = count * 8 };
        for ([_]u64{ 0, counters.address }) |counter| {
            const actual = try reducer.run(.{
                .receipts = receipts.address,
                .out = outputs.address,
                .count = count,
                .out_words = count * 8,
                .log_words = 0,
                .counters = counter,
            }, settings);
            try std.testing.expectEqualDeep(expected, actual.ranking);
        }
    }
}

test "quote reduction borrows actual engine buffers across reuse and both tiers" {
    const sender: gpu.types.Address = @splat(0x41);
    const target: gpu.types.Address = @splat(0xd1);
    // SSTORE(0, 9); return calldata[0:32] by REVERT. The write must roll back.
    const code = "\x60\x09\x60\x00\x55\x60\x00\x35\x60\x00\x52\x60\x20\x60\x00\xfd";
    var data: [32]u8 = @splat(0);
    std.mem.writeInt(u256, &data, 1000007, .big);
    const accounts = [_]gpu.types.Account{
        .{ .address = sender, .balance = 1000000000 },
        .{ .address = target, .nonce = 1, .code = code, .storage = &.{.{ .key = 0, .value = 3 }} },
    };
    const txs = [_]gpu.types.Transaction{.{
        .from = sender,
        .to = target,
        .gas_limit = 100000,
        .max_fee = 1,
        .data = &data,
    }};
    const block: gpu.types.Block = .{ .base_fee = 1 };
    for ([_]gpu.engine.Tier{ .interpreter, .compiled }) |tier| {
        for ([_]bool{ false, true }) |profile| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var engine = try gpu.engine.Engine.init(std.testing.allocator, .{
                .accounts = 16,
                .slots = 16,
                .max_txs = 1,
                .data_bytes = 32,
                .tier = tier,
                .promote_hot_contracts = false,
                .profile = profile,
            });
            defer engine.deinit();
            var reducer = try reduce.Reducer.init(engine.core.dev, 1);
            defer reducer.deinit();
            var cpu = try gpu.ref.Reference.init(std.testing.allocator, .osaka);
            defer cpu.deinit();
            try engine.load(&accounts);
            var batch = try engine.encode(&txs);
            var previous: ?gpu.engine.Outcome = null;
            var address: ?u64 = null;
            var request: reduce.Request = .{
                .reducer = &reducer,
                .settings = .{ .count = 1, .sizes = 1, .step = 1, .price = 1 },
                .io = std.testing.io,
            };
            for (0..4) |iteration| {
                if (iteration != 0) {
                    try engine.load(&accounts);
                    batch = try engine.reuse(batch);
                    try std.testing.expectError(error.StaleBatch, reduce.view(&engine, previous.?));
                }
                try cpu.load(&accounts);
                // Force an output-arena retry after the first attached dispatch. The real buffers stay live.
                if (iteration == 3) engine.core.flights[batch.flight].?.caps.out = 1;
                const outcome = if (iteration == 0) blk: {
                    try engine.submit(batch, block);
                    try std.testing.expectError(error.BatchesInProgress, engine.executeQuote(batch, block, &request));
                    try std.testing.expectError(error.BatchesInProgress, reduce.view(&engine, .{ .committed = .{} }));
                    break :blk try engine.finish();
                } else try engine.executeQuote(batch, block, &request);
                // Fault injection is confined to this finished, idle test engine and restored before use.
                {
                    const flight = engine.core.flights[outcome.committed.flight].?;
                    const counters = flight.count();
                    const saved = counters.*;
                    defer counters.* = saved;
                    counters.out = std.math.maxInt(u32);
                    try std.testing.expectError(error.CorruptReceipt, reduce.view(&engine, outcome));
                    counters.* = saved;
                    counters.log = std.math.maxInt(u32);
                    try std.testing.expectError(error.CorruptReceipt, reduce.view(&engine, outcome));
                }
                {
                    const flight = engine.core.flights[outcome.committed.flight].?;
                    const saved = flight.input;
                    defer flight.input = saved;
                    flight.input.count = 2;
                    try std.testing.expectError(error.CorruptReceipt, reduce.view(&engine, outcome));
                }
                {
                    engine.core.failed = true;
                    defer engine.core.failed = false;
                    try std.testing.expectError(error.EngineFailed, reduce.view(&engine, outcome));
                }
                const view = try reduce.view(&engine, outcome);
                if (iteration != 3) if (address) |old| try std.testing.expectEqual(old, view.out);
                address = view.out;
                if (iteration != 0) {
                    var modified = request;
                    modified.settings.sizes = 0;
                    try std.testing.expectError(error.StaleReduction, modified.take(&engine, outcome));
                    modified = request;
                    modified.settings.count = std.math.maxInt(u32);
                    try std.testing.expectError(error.StaleReduction, modified.take(&engine, outcome));
                }
                const reduced = if (iteration == 0)
                    try reducer.runCommitted(&engine, outcome, request.settings)
                else if (iteration == 2 and !profile) blk: {
                    // Another reduction must invalidate this request's summary generation.
                    const standalone = try reducer.runCommitted(&engine, outcome, request.settings);
                    try std.testing.expectError(error.StaleReduction, request.take(&engine, outcome));
                    break :blk standalone;
                } else blk: {
                    const result = try request.take(&engine, outcome);
                    try std.testing.expectEqual(!profile, request.appended);
                    try std.testing.expectEqual(!profile and iteration != 3, result.fused);
                    try std.testing.expectEqual(result.fused, result.device_ns == 0);
                    if (iteration == 3) try std.testing.expect(outcome.committed.launches > 1);
                    try std.testing.expectError(error.StaleReduction, request.take(&engine, outcome));
                    break :blk result;
                };
                try std.testing.expectEqual(@as(usize, 1), reduced.ranking.profitable);
                const actual = try engine.receipts(arena.allocator(), outcome);
                const expected = try cpu.execute(arena.allocator(), &txs, block);
                const state = try engine.dump(arena.allocator());
                const report = gpu.diff.compare(
                    .{ .receipts = expected, .state = try cpu.dump(arena.allocator()) },
                    .{ .receipts = actual, .state = state },
                );
                try std.testing.expect(report.equal());
                try std.testing.expectEqual(@as(u256, 1000007), std.mem.readInt(u256, actual[0].output[0..32], .big));
                try std.testing.expectEqual(@as(u256, actual[0].gas_used), reduced.ranking.best.?.gas_cost);
                try std.testing.expectEqual(@as(u256, 1000006) - actual[0].gas_used, reduced.ranking.best.?.net);
                try std.testing.expectError(error.BatchRefused, reduce.view(&engine, .{
                    .refused = .{ .tx = 0, .status = .unsupported_tx, .detail = 0 },
                }));
                for (state) |account| {
                    if (std.mem.eql(u8, &account.address, &target)) {
                        try std.testing.expectEqual(@as(usize, 1), account.storage.len);
                        try std.testing.expectEqual(@as(u256, 3), account.storage[0].value);
                    }
                }
                previous = outcome;
            }
            try std.testing.expectError(error.StaleBatch, engine.executeQuote(batch, block, &request));
            try std.testing.expectError(error.StaleReduction, request.take(&engine, previous.?));
            try engine.load(&accounts);
            try cpu.load(&accounts);
            var rejected = txs[0];
            rejected.max_fee = @as(u256, 1) << 128;
            const refusal = try engine.executeQuote(try engine.encode(&.{rejected}), block, &request);
            try std.testing.expect(refusal == .refused);
            try std.testing.expect(!request.appended);
            try std.testing.expectError(error.StaleReduction, request.take(&engine, refusal));
            const unchanged = gpu.diff.compare(
                .{ .receipts = &.{}, .state = try cpu.dump(arena.allocator()) },
                .{ .receipts = &.{}, .state = try engine.dump(arena.allocator()) },
            );
            try std.testing.expect(unchanged.equal());
            try engine.load(&accounts);
            request.settings.price = std.math.maxInt(u256);
            const overflow = try engine.executeQuote(try engine.encode(&txs), block, &request);
            try std.testing.expect(overflow == .committed);
            try std.testing.expectError(error.QuoteOverflow, request.take(&engine, overflow));
            try std.testing.expectError(error.StaleReduction, request.take(&engine, overflow));
        }
    }
}

test "quote reduction commit gate ignores poisoned receipts and clears every old summary" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var reducer = try reduce.Reducer.init(dev, 257);
    defer reducer.deinit();
    var receipts = try dev.buffer(257 * @sizeOf(gpu.abi.Receipt));
    defer receipts.deinit();
    var outputs = try dev.buffer(257 * 32);
    defer outputs.deinit();
    var counters = try dev.buffer(@sizeOf(gpu.abi.Counters));
    defer counters.deinit();
    const input: reduce.Source = .{
        .receipts = receipts.address,
        .out = outputs.address,
        .counters = counters.address,
        .count = 257,
        .out_words = 257 * 8,
        .log_words = 0,
    };
    const settings: reduce.Settings = .{ .count = 257, .sizes = 1, .step = 1, .price = 0 };
    for (receipts.slice(gpu.abi.Receipt), 0..) |*receipt, i| {
        receipt.* = .{ .status = 2, .out_off = @intCast(i * 8), .out_len = 32 };
        std.mem.writeInt(u256, outputs.ptr[i * 32 ..][0..32], 9, .big);
    }
    counters.slice(gpu.abi.Counters)[0] = .{ .committed = 1, .out = 257 * 8 };
    try std.testing.expectEqual(@as(usize, 257), (try reducer.run(input, settings)).ranking.profitable);
    // Any attempted leaf read would be InvalidQuote; the gate must report InvalidReduction instead.
    @memset(receipts.ptr[0..receipts.len], 0xff);
    counters.slice(gpu.abi.Counters)[0].committed = 0;
    try std.testing.expectError(error.InvalidReduction, reducer.run(input, settings));
    for (reducer.parts.slice(reduce.Part)) |part| {
        try std.testing.expectEqual(@as(u32, 4), part.errors);
        try std.testing.expectEqual(gpu.abi.none, part.index);
        try std.testing.expectEqual(@as(u32, 0), part.count);
        try std.testing.expectEqual(@as(u256, 0), part.net.int());
    }
    counters.slice(gpu.abi.Counters)[0] = .{ .committed = 1, .out = 257 * 8 + 1 };
    try std.testing.expectError(error.InvalidQuote, reducer.run(input, settings));
    counters.slice(gpu.abi.Counters)[0] = .{ .committed = 1, .out = 257 * 8, .fault = 1 };
    try std.testing.expectError(error.InvalidQuote, reducer.run(input, settings));
}

test "quote reduction discards speculative results across conflicts, parts and undo refusal" {
    const sender: gpu.types.Address = @splat(0x41);
    const peer: gpu.types.Address = @splat(0x42);
    const target: gpu.types.Address = @splat(0xd1);
    // Read the other sender, then write and revert. The read dependency survives REVERT.
    const code = [_]u8{0x73} ++ peer ++ [_]u8{
        0x31, 0x50, 0x60, 0x09, 0x60, 0x00, 0x55, 0x60, 0x00,
        0x35, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xfd,
    };
    var data: [32]u8 = @splat(0);
    std.mem.writeInt(u256, &data, 1000007, .big);
    const accounts = [_]gpu.types.Account{
        .{ .address = sender, .balance = 1000000000 },
        .{ .address = peer, .balance = 1000000000 },
        .{ .address = target, .nonce = 1, .code = &code, .storage = &.{.{ .key = 0, .value = 3 }} },
    };
    for (0..3) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var engine = try gpu.engine.Engine.init(std.testing.allocator, .{
            .accounts = 16,
            .slots = 16,
            .max_txs = 2,
            .data_bytes = 64,
            .tier = .interpreter,
            .promote_hot_contracts = false,
        });
        defer engine.deinit();
        var reducer = try reduce.Reducer.init(engine.core.dev, 2);
        defer reducer.deinit();
        var cpu = try gpu.ref.Reference.init(std.testing.allocator, .osaka);
        defer cpu.deinit();
        try engine.load(&accounts);
        try cpu.load(&accounts);
        const txs = [_]gpu.types.Transaction{
            .{ .from = sender, .to = target, .gas_limit = 100000, .max_fee = 2, .data = &data },
            .{ .from = peer, .to = target, .gas_limit = 100000, .max_fee = 2, .data = &data, .kind = if (case == 2) .blob else .legacy },
        };
        const block: gpu.types.Block = .{ .base_fee = 1, .coinbase = if (case == 0) @splat(0) else peer };
        var request: reduce.Request = .{
            .reducer = &reducer,
            .settings = .{ .count = 2, .sizes = 1, .step = 1, .price = 2 },
            .io = std.testing.io,
        };
        const batch = try engine.encode(&txs);
        const outcome = try engine.executeQuote(batch, block, &request);
        try std.testing.expect(request.appended);
        const state = try engine.dump(arena.allocator());
        if (case == 2) {
            try std.testing.expect(outcome == .refused);
            // The first serial part committed before the later unsupported transaction; undo restores it.
            try std.testing.expect(engine.core.flights[batch.flight].?.stats.parts > 1);
            try std.testing.expectError(error.StaleReduction, request.take(&engine, outcome));
            const report = gpu.diff.compare(
                .{ .receipts = &.{}, .state = try cpu.dump(arena.allocator()) },
                .{ .receipts = &.{}, .state = state },
            );
            try std.testing.expect(report.equal());
            continue;
        }
        try std.testing.expect(outcome == .committed);
        try std.testing.expect(outcome.committed.launches > 1);
        if (case == 0) try std.testing.expect(outcome.committed.conflicts > 0);
        if (case == 1) try std.testing.expect(outcome.committed.parts > 1);
        const reduced = try request.take(&engine, outcome);
        try std.testing.expect(!reduced.fused and reduced.device_ns > 0);
        const actual = try engine.receipts(arena.allocator(), outcome);
        const expected = try cpu.execute(arena.allocator(), &txs, block);
        const report = gpu.diff.compare(
            .{ .receipts = expected, .state = try cpu.dump(arena.allocator()) },
            .{ .receipts = actual, .state = state },
        );
        try std.testing.expect(report.equal());
        var ranking: reduce.Ranking = .{};
        for (expected, 0..) |receipt, i| {
            try std.testing.expectEqual(gpu.types.Status.revert, receipt.status);
            const output = std.mem.readInt(u256, receipt.output[0..32], .big);
            const gas: u256 = @as(u256, receipt.gas_used) * 2;
            if (output <= 1 + gas) continue;
            ranking.profitable += 1;
            const net = output - 1 - gas;
            if (ranking.best == null or net > ranking.best.?.net)
                ranking.best = .{ .index = i, .net = net, .output = output, .gas_cost = gas };
        }
        try std.testing.expectEqualDeep(ranking, reduced.ranking);
    }
}

test "quote reduction fusion eligibility excludes partial, retried and gated launches" {
    const stats: gpu.engine.Stats = .{ .parts = 1, .rounds = 1 };
    const progress: gpu.engine.flights.Progress = .{ .round = 1 };
    const order: gpu.engine.launching.Order = .{
        .range = .{ .first = 0, .count = 257 },
        .runs = &.{.{ .first = 0, .count = 1, .how = .{} }},
    };
    try std.testing.expect(reduce.eligible(257, 257, stats, progress, order, false));
    try std.testing.expect(!reduce.eligible(0, 0, stats, progress, order, false));
    try std.testing.expect(!reduce.eligible(257, 256, stats, progress, order, false));
    try std.testing.expect(!reduce.eligible(257, 257, stats, progress, order, true));
    const previous: gpu.engine.flights.Flight = undefined; // Only its address is compared, never dereferenced.
    for (0..21) |case| {
        var changed = order;
        var status = stats;
        var current = progress;
        switch (case) {
            0 => changed.range.first = 1,
            1 => changed.range.count = 256,
            2 => changed.flags = gpu.engine.kernels.hold,
            3 => changed.flags = gpu.engine.kernels.undo,
            4 => changed.flags = gpu.engine.kernels.stale,
            5 => changed.resumed = true,
            6 => changed.xfer = true,
            7 => changed.runs = &.{},
            8 => status.launches = 1,
            9 => status.parts = 2,
            10 => status.rounds = 2,
            11 => current.settle_only = true,
            12 => current.at = 1,
            13 => current.repairs = 1,
            14 => current.part.mode = .serial,
            15 => current.part.mode = .single,
            16 => changed.after = &previous,
            17 => status.serial = true,
            18 => current.resumed = true,
            19 => current.round = 2,
            20 => changed.flags = gpu.engine.kernels.serial,
            else => return error.BadTestCase,
        }
        try std.testing.expect(!reduce.eligible(257, 257, status, current, changed, false));
    }
    try std.testing.expect(reduce.single(.{ .launches = 1, .parts = 1, .rounds = 1 }));
    try std.testing.expect(!reduce.single(.{ .launches = 2, .parts = 1, .rounds = 1 }));
    try std.testing.expect(!reduce.single(.{ .launches = 1, .parts = 2, .rounds = 1 }));
    try std.testing.expect(!reduce.single(.{ .launches = 1, .parts = 1, .rounds = 2 }));
}
