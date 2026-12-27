//! Encoding of transactions into ABI arrays.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const types = gpu.types;
const batch = gpu.batch;

const Buffers = struct {
    txs: []abi.Tx,
    data: []align(4) u8,
    aux: []u32,

    fn init(arena: std.mem.Allocator, count: usize, data: usize, aux: usize) !Buffers {
        const self: Buffers = .{
            .txs = try arena.alloc(abi.Tx, count),
            .data = try arena.alignedAlloc(u8, .@"4", data),
            .aux = try arena.alloc(u32, aux),
        };
        @memset(self.data, 0xaa);
        return self;
    }

    fn arrays(self: Buffers) batch.Arrays {
        return .{ .txs = self.txs, .data = self.data, .aux = self.aux };
    }
};

fn transaction(arena: std.mem.Allocator, random: std.Random) !types.Transaction {
    const data = try arena.alloc(u8, random.uintLessThan(usize, 200) * random.uintLessThan(usize, 2));
    random.bytes(data);
    const list = try arena.alloc(types.Access, random.uintLessThan(usize, 4) * random.uintLessThan(usize, 2));
    for (list) |*entry| {
        const keys = try arena.alloc(u256, random.uintLessThan(usize, 4));
        for (keys) |*key| key.* = random.int(u256);
        entry.* = .{ .address = undefined, .keys = keys };
        random.bytes(&entry.address);
    }
    var tx: types.Transaction = .{
        .kind = random.enumValue(types.Kind),
        .from = undefined,
        .to = null,
        .nonce = random.int(u64),
        .gas_limit = random.int(u32),
        .max_fee = random.int(u128),
        .priority_fee = random.int(u128),
        .value = random.int(u256),
        .data = data,
        .access_list = list,
    };
    random.bytes(&tx.from);
    var to: types.Address = undefined;
    random.bytes(&to);
    if (random.boolean()) tx.to = to;
    return tx;
}

fn expectSame(tx: types.Transaction, got: abi.Tx, buffers: Buffers) !void {
    try std.testing.expectEqualSlices(u8, &tx.from, &got.from.wire());
    if (tx.to) |to| try std.testing.expectEqualSlices(u8, &to, &got.to.wire());
    const create: u32 = if (tx.to == null) abi.tx_create else 0;
    try std.testing.expectEqual(@as(u32, @backingInt(tx.kind)) | create, got.flags);
    try std.testing.expectEqual(tx.gas_limit, got.gas_limit);
    try std.testing.expectEqual(tx.nonce, @as(u64, @bitCast(got.nonce)));
    try std.testing.expectEqual(tx.value, got.value.int());
    try std.testing.expectEqual(tx.max_fee, @as(u128, @bitCast(got.max_fee)));
    const plain = tx.kind == .legacy or tx.kind == .access_list;
    try std.testing.expectEqual(if (plain) tx.max_fee else tx.priority_fee, @as(u128, @bitCast(got.tip)));
    try std.testing.expectEqual(tx.data.len, got.data_len);
    try std.testing.expectEqual(@as(u32, 0), got.data_off % 4);
    try std.testing.expectEqualSlices(u8, tx.data, buffers.data[got.data_off..][0..got.data_len]);
    for (buffers.data[got.data_off + got.data_len ..][0..batch.pad]) |byte| try std.testing.expectEqual(0, byte);
    var words = buffers.aux[got.acl_off..][0..got.acl_words];
    for (tx.access_list) |entry| {
        try std.testing.expectEqual(abi.Addr.from(entry.address), abi.Addr{ .w = words[0..5].* });
        try std.testing.expectEqual(entry.keys.len, words[5]);
        for (entry.keys, 0..) |key, k| {
            try std.testing.expectEqual(key, (abi.U256{ .l = words[6 + 8 * k ..][0..8].* }).int());
        }
        words = words[6 + 8 * entry.keys.len ..];
    }
    try std.testing.expectEqual(@as(usize, 0), words.len);
}

test "encoded transactions decode to the input, with one and with many threads" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0xba7c4);
    for ([_]u32{ 1, 6 }) |width| {
        var pool = try gpu.schedule.threads.Pool.init(std.testing.allocator, width);
        defer pool.deinit();
        for ([_]usize{ 0, 1, 1024, 5000, 10000, 24577 }) |count| {
            const txs = try arena.allocator().alloc(types.Transaction, count);
            for (txs) |*tx| tx.* = try transaction(arena.allocator(), prng.random());
            const small = try Buffers.init(arena.allocator(), count, 80, 4);
            const probe = batch.encode(&pool, txs, small.arrays());
            const buffers = try Buffers.init(arena.allocator(), count, probe.data, probe.aux);
            const done = batch.encode(&pool, txs, buffers.arrays());
            try std.testing.expect(done.fits and done.reject == null and done.wide_gas == null);
            try std.testing.expectEqual(count, done.count);
            for (txs, buffers.txs) |tx, got| try expectSame(tx, got, buffers);
            try std.testing.expect(batch.verify(&pool, buffers.arrays(), done.data, done.aux) == null);
            if (count == 0) continue;
            buffers.txs[count / 2].data_off += 2;
            const bad = batch.verify(&pool, buffers.arrays(), done.data, done.aux).?;
            try std.testing.expectEqual(batch.Reject{ .tx = @intCast(count / 2), .reason = .layout }, bad);
        }
    }
}

test "values that the ABI cannot hold name the first transaction and the reason" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var pool = try gpu.schedule.threads.Pool.init(std.testing.allocator, 4);
    defer pool.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    const txs = try arena.allocator().alloc(types.Transaction, 16385);
    for (txs) |*tx| {
        tx.* = try transaction(arena.allocator(), prng.random());
        tx.kind = .dynamic_fee;
    }
    const probe = batch.encode(&pool, txs, (try Buffers.init(arena.allocator(), txs.len, 64, 0)).arrays());
    const buffers = try Buffers.init(arena.allocator(), txs.len, probe.data, probe.aux);
    txs[8000].max_fee = 1 << 128;
    txs[4000].priority_fee = 1 << 200;
    txs[7000].gas_limit = 1 << 32;
    txs[6000].gas_limit = std.math.maxInt(u64);
    const done = batch.encode(&pool, txs, buffers.arrays());
    try std.testing.expectEqual(batch.Reject{ .tx = 4000, .reason = .priority_fee }, done.reject.?);
    try std.testing.expectEqual(@as(?u32, 6000), done.wide_gas);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), buffers.txs[7000].gas_limit);
}

test "all_plain_xfer and isPlainXfer classify plain transfers across serial and parallel thresholds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pool = try gpu.schedule.threads.Pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    const n: usize = 16385;
    const txs = try alloc.alloc(types.Transaction, n);
    for (txs, 0..) |*tx, i| {
        var from: types.Address = @splat(0);
        var to: types.Address = @splat(0);
        std.mem.writeInt(u32, from[16..20], @intCast(i + 1), .big);
        std.mem.writeInt(u32, to[16..20], @intCast(i + 100_000), .big);
        tx.* = .{
            .kind = if (i % 3 == 0) .legacy else if (i % 3 == 1) .access_list else .dynamic_fee,
            .from = from,
            .to = to,
            .nonce = i,
            .gas_limit = 21_000,
            .max_fee = 10,
            .priority_fee = 2,
            .value = i + 1,
        };
    }
    const buffers = try Buffers.init(alloc, n, batch.data_start + n * 128, 1024);

    const short = batch.encode(&pool, txs[0..4096], buffers.arrays());
    try std.testing.expect(short.fits and short.all_plain_xfer);
    try std.testing.expect(batch.isPlainXfer(buffers.txs[0..4096]));
    const plain = batch.encode(&pool, txs, buffers.arrays());
    try std.testing.expect(plain.fits and plain.all_plain_xfer);
    try std.testing.expect(batch.isPlainXfer(buffers.txs));

    // Only the last parallel chunk has a payload.
    var payload: [68]u8 = @splat(0);
    payload[0..4].* = .{ 0xa9, 0x05, 0x9c, 0xbb };
    txs[n - 1].data = &payload;
    const with_data = batch.encode(&pool, txs, buffers.arrays());
    try std.testing.expect(with_data.fits and !with_data.all_plain_xfer);
    try std.testing.expect(!batch.isPlainXfer(buffers.txs));
    try std.testing.expect(batch.verify(&pool, buffers.arrays(), with_data.data, with_data.aux) == null);
    txs[n - 1].data = &.{};

    // Contract creation clears all_plain_xfer.
    txs[10].to = null;
    const with_create = batch.encode(&pool, txs, buffers.arrays());
    try std.testing.expect(!with_create.all_plain_xfer and !batch.isPlainXfer(buffers.txs));
    txs[10].to = txs[0].to;

    // Access list clears all_plain_xfer.
    const acl = [_]types.Access{.{ .address = txs[0].to.?, .keys = &.{1} }};
    txs[20].access_list = &acl;
    const with_acl = batch.encode(&pool, txs, buffers.arrays());
    try std.testing.expect(!with_acl.all_plain_xfer and !batch.isPlainXfer(buffers.txs));
    txs[20].access_list = &.{};

    // Unsupported type (blob) clears all_plain_xfer.
    txs[30].kind = .blob;
    const with_blob = batch.encode(&pool, txs, buffers.arrays());
    try std.testing.expect(!with_blob.all_plain_xfer and !batch.isPlainXfer(buffers.txs));
}

test "encodeWithProbe detects unique senders, uniform calls, and mixed plain-to-call fallback" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pool = try gpu.schedule.threads.Pool.init(std.testing.allocator, 1);
    defer pool.deinit();
    var sched = try gpu.schedule.Scheduler.init(std.testing.allocator, &pool, .{ .max_txs = 256 });
    defer sched.deinit();

    const n: usize = 64;
    const txs = try alloc.alloc(types.Transaction, n);
    var target: types.Address = @splat(0);
    target[19] = 0x42;
    var payload: [68]u8 = @splat(0);
    payload[0..4].* = .{ 0xa9, 0x05, 0x9c, 0xbb };
    payload[67] = 7;

    for (txs, 0..) |*tx, i| {
        var from: types.Address = @splat(0);
        std.mem.writeInt(u32, from[16..20], @intCast(i + 1), .big);
        tx.* = .{
            .kind = .dynamic_fee,
            .from = from,
            .to = target,
            .nonce = 0,
            .gas_limit = 60_000,
            .max_fee = 10,
            .priority_fee = 2,
            .data = &payload,
        };
    }
    const buffers = try Buffers.init(alloc, n, batch.data_start + n * 136, 256);

    // Distinct senders + identical (to, selector) -> unique_senders && uniform_call && uniform_min4.
    const uniform = batch.encodeWithProbe(&pool, txs, buffers.arrays(), sched.senderProbe());
    try std.testing.expect(uniform.fits and !uniform.all_plain_xfer);
    try std.testing.expect(uniform.unique_senders and uniform.uniform_call and uniform.uniform_min4);
    try std.testing.expectEqual(abi.Addr.from(target), uniform.uniform_to);
    try std.testing.expectEqual(@as(u32, @bitCast(payload[0..4].*)), uniform.uniform_sel);
    for (txs, buffers.txs) |tx, got| try expectSame(tx, got, buffers);

    // Zero-prefix 96-byte calldata (selector == 0) keeps uniform_min4 = true; mixing a 2-byte payload clears it.
    var zero_word: [96]u8 = @splat(0);
    zero_word[31] = 1;
    for (txs) |*tx| tx.data = &zero_word;
    const zero_uniform = batch.encodeWithProbe(&pool, txs, buffers.arrays(), sched.senderProbe());
    try std.testing.expect(zero_uniform.unique_senders and zero_uniform.uniform_call and zero_uniform.uniform_min4);
    try std.testing.expectEqual(@as(u32, 0), zero_uniform.uniform_sel);

    const short_zero = [_]u8{ 0, 0 };
    txs[n - 1].data = &short_zero;
    const with_short = batch.encodeWithProbe(&pool, txs, buffers.arrays(), sched.senderProbe());
    try std.testing.expect(with_short.unique_senders and with_short.uniform_call and !with_short.uniform_min4);
    for (txs) |*tx| tx.data = &payload;

    // Different selector clears uniform_call while preserving unique_senders.
    var other_payload = payload;
    other_payload[0] = 0x09;
    txs[n - 1].data = &other_payload;
    const diff_sel = batch.encodeWithProbe(&pool, txs, buffers.arrays(), sched.senderProbe());
    try std.testing.expect(diff_sel.unique_senders and !diff_sel.uniform_call);
    txs[n - 1].data = &payload;

    // Duplicate sender clears unique_senders while preserving uniform_call.
    txs[n - 1].from = txs[0].from;
    const dup = batch.encodeWithProbe(&pool, txs, buffers.arrays(), sched.senderProbe());
    try std.testing.expect(!dup.unique_senders and dup.uniform_call);
    std.mem.writeInt(u32, txs[n - 1].from[16..20], @intCast(n), .big);

    // Plain transfer prefix followed by a contract call falls cleanly into the general loop.
    for (txs[0..16]) |*tx| tx.data = &.{};
    const mixed = batch.encodeWithProbe(&pool, txs, buffers.arrays(), sched.senderProbe());
    try std.testing.expect(mixed.fits and !mixed.all_plain_xfer and !mixed.unique_senders and !mixed.uniform_call);
    for (txs, buffers.txs) |tx, got| try expectSame(tx, got, buffers);
}

test "parallel encoding retains uniform call evidence across chunks and clears it on changed input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var serial = try gpu.schedule.threads.Pool.init(std.testing.allocator, 1);
    defer serial.deinit();
    var parallel = try gpu.schedule.threads.Pool.init(std.testing.allocator, 2);
    defer parallel.deinit();
    const n = 8193; // One transaction past the two-thread threshold; a partial last chunk.
    try std.testing.expect(parallel.parallelInput(n));
    const txs = try alloc.alloc(types.Transaction, n);
    const target: types.Address = @splat(0x42);
    const payload = [_]u8{ 0, 0, 0, 0, 7 };
    for (txs, 0..) |*tx, i| {
        var from: types.Address = @splat(0x41);
        std.mem.writeInt(u32, from[16..20], @intCast(i), .big);
        tx.* = .{ .from = from, .to = target, .gas_limit = 60_000, .data = &payload };
    }
    const a = try Buffers.init(alloc, n, batch.data_start + n * 44, 0);
    const b = try Buffers.init(alloc, n, batch.data_start + n * 44, 0);
    const small = try Buffers.init(alloc, n, batch.data_start, 0);
    // Distinct full/short selectors with the same zero padding, mixed destinations, empty
    // calldata and creation must agree with serial encoding, including chunk boundaries.
    for ([_]usize{ 0, 1024, n - 1 }) |at| {
        const original = txs[at];
        for (0..6) |variant| {
            txs[at] = original;
            switch (variant) {
                0 => {},
                1 => txs[at].data = &.{ 0, 0 },
                2 => txs[at].data = &.{ 0, 0, 0, 1 },
                3 => txs[at].to = @as(types.Address, @splat(0x43)),
                4 => txs[at].data = &.{},
                5 => txs[at].to = null,
                else => return error.InvalidVariant,
            }
            const expected = batch.encode(&serial, txs, a.arrays());
            const actual = batch.encode(&parallel, txs, b.arrays());
            try std.testing.expect(actual.fits);
            try std.testing.expectEqual(expected.uniform_call, actual.uniform_call);
            try std.testing.expectEqual(expected.uniform_min4, actual.uniform_min4);
            try std.testing.expectEqual(variant <= 1, actual.uniform_call);
            try std.testing.expectEqual(variant == 0, actual.uniform_min4);
            try std.testing.expect(!actual.unique_senders); // No sender proof from this pass.
            if (actual.uniform_call) {
                try std.testing.expectEqual(expected.uniform_to, actual.uniform_to);
                try std.testing.expectEqual(expected.uniform_sel, actual.uniform_sel);
            }
            try expectSame(txs[at], b.txs[at], b);
        }
        txs[at] = original;
    }
    // Every chunk could be uniform on its own yet disagree with transaction zero.
    for (txs[1024..2048]) |*tx| tx.data = &.{ 0, 0, 0, 2 };
    try std.testing.expect(!batch.encode(&parallel, txs, b.arrays()).uniform_call);
    for (txs[1024..2048]) |*tx| tx.data = &payload;
    const missed = batch.encode(&parallel, txs, small.arrays());
    try std.testing.expect(!missed.fits and !missed.uniform_call and !missed.uniform_min4);
    const retry = batch.encode(&parallel, txs, b.arrays());
    try std.testing.expect(retry.fits and retry.uniform_call and retry.uniform_min4);
}
