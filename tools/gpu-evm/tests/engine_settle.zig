//! The settle kernels alone: random Access records against a model that compares every pair of groups
//! and applies the records in block order. The execution kernel does not run.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const engine = gpu.engine;
const testing = std.testing;

const accounts = 40;
const slots = 60;
/// Keys above these counts are absent from the tables.
const present_accounts = 28;
const present_slots = 40;

const Record = struct { group: u32, key: u32, kind: u32, nonce: u64, code: u32, share: u32, budget: u32, value: u256 };

fn addressOf(n: u32) abi.Addr {
    return .{ .w = .{ n *% 0x9e3779b1, n, 0, 7, 1 } };
}

fn slotOwner(key: u32) abi.Addr {
    return addressOf(key % 5);
}

fn slotKey(key: u32) abi.U256 {
    return .from(@as(u256, key) << 128 | key);
}

const World = struct {
    dev: gpu.device.Device,
    library: gpu.device.Library,
    pool: gpu.schedule.threads.Pool,
    state: gpu.state.State,
    launcher: engine.launching.Launcher,
    flight: engine.flights.Flight,

    fn init(self: *World, options: gpu.state.Options) !void {
        self.dev = try .init(testing.allocator);
        self.library = try self.dev.library(@embedFile("metallib"));
        self.state = try .init(testing.allocator, self.dev, options);
        self.launcher = try .init(self.dev, self.library, .{ .fork = .osaka, .classes = engine.lanes.default });
        self.flight = try .init(self.dev, .{ .max_txs = 1024, .data_bytes = 1024 });
        self.flight.params = engine.flights.blockParams(.{}, .osaka, 0);
    }

    fn deinit(self: *World) void {
        self.flight.deinit();
        self.launcher.deinit();
        self.state.deinit();
        self.library.deinit();
        self.dev.deinit();
    }

    fn fill(self: *World, random: std.Random) !void {
        self.state.accts.count = 0;
        self.state.slots.count = 0;
        self.state.code.clear();
        try self.state.reindex();
        for (0..present_accounts) |i| _ = try self.state.addAccount(.{
            .addr = addressOf(@intCast(i)),
            .nonce = .{ random.int(u32) >> 4, 0 },
            .balance = .from(@as(u256, random.int(u64)) << 40),
        });
        for (0..present_slots) |i| _ = try self.state.addSlot(.{
            .addr = slotOwner(@intCast(i)),
            .key = slotKey(@intCast(i)),
            .value = .from(random.int(u256)),
        });
    }

    /// Runs the settle kernels over the records that are in the access arena.
    fn settle(self: *World, records: u32, flags: u32) !*abi.Counters {
        const n = self.flight.count();
        n.* = .{ .access = records };
        self.flight.syncTables(&self.state);
        self.flight.syncCode(&self.state);
        const range: gpu.schedule.Range = .{ .first = 0, .count = 0 };
        const order: engine.launching.Order = .{ .runs = &.{}, .range = range, .flags = flags };
        var launched = try self.launcher.launch(&self.state, &self.flight, order);
        _ = try launched.main.wait();
        if (n.fault == 0) {
            self.state.accts.count = n.accts;
            self.state.slots.count = n.slots;
        }
        return n;
    }

    fn write(self: *World, list: []const Record) void {
        for (self.flight.access.slice(abi.Access)[0..list.len], list) |*to, from| {
            const slot = from.kind & abi.acc_slot != 0;
            const id = if (slot)
                self.state.slots.find(self.state.seed, &.{ .addr = slotOwner(from.key), .key = slotKey(from.key) })
            else
                self.state.accts.find(self.state.seed, &.{ .addr = addressOf(from.key) });
            var key: abi.U256 = .{};
            key.l[0..5].* = .{ @truncate(from.nonce), @truncate(from.nonce >> 32), from.code, from.share, from.budget };
            to.* = .{
                .kind = from.kind | if (id == null) abi.acc_new else 0,
                .group = from.group,
                .id = id orelse abi.none,
                .addr = if (slot) slotOwner(from.key) else addressOf(from.key),
                .key = if (slot) slotKey(from.key) else key,
                .value = .from(from.value),
            };
        }
    }
};

/// Kinds of an account record that the execution kernels emit.
fn accountKind(random: std.Random) u32 {
    const changed = abi.acc_bal | abi.acc_write;
    const money = [_]u32{ 0, abi.acc_bal, changed, abi.acc_spend, abi.acc_add, abi.acc_add, abi.acc_pay };
    var kind = money[random.uintLessThan(usize, money.len)];
    if (random.uintLessThan(u32, 4) == 0) kind |= abi.acc_code;
    if (random.uintLessThan(u32, 24) == 0) kind |= abi.acc_code_write;
    return if (kind == 0) abi.acc_code else kind;
}

fn generate(
    random: std.Random,
    list: *std.ArrayList(Record),
    groups: u32,
    density: u32,
    state: *const gpu.state.State,
) !void {
    list.clearRetainingCapacity();
    for (0..groups) |group| {
        for (0..accounts) |key| {
            if (random.uintLessThan(u32, density) != 0) continue;
            var record: Record = .{
                .group = @intCast(group),
                .key = @intCast(key),
                .kind = accountKind(random),
                .nonce = random.int(u16),
                .code = random.uintLessThan(u32, 9),
                .share = 0,
                .budget = 0,
                .value = @as(u256, random.int(u16)) << @intCast(random.uintLessThan(u8, 9) * 25),
            };
            if (record.kind & abi.acc_pay != 0) {
                if (state.findAccount(addressOf(record.key)) == null) continue;
                record.budget = 1000;
                record.share = random.uintLessThan(u32, 5) * 150;
                record.value = 0 -% @as(u256, record.share);
            }
            try list.append(testing.allocator, record);
        }
        for (0..slots) |key| {
            if (random.uintLessThan(u32, density) != 0) continue;
            const kind = if (random.uintLessThan(u32, 4) == 0) abi.acc_slot | abi.acc_write else abi.acc_slot;
            const value = random.int(u256);
            try list.append(testing.allocator, .{
                .group = @intCast(group),
                .key = @intCast(key),
                .kind = kind,
                .nonce = 0,
                .code = 0,
                .share = 0,
                .budget = 0,
                .value = value,
            });
        }
    }
    random.shuffle(Record, list.items);
}

const Relation = enum { none, conflict, over };

/// DESIGN.md, correctness rules 3, 10, 11 and 13 for two records of one location.
fn relation(a: Record, b: Record) Relation {
    const slot = a.kind & abi.acc_slot;
    if (a.key != b.key or slot != b.kind & abi.acc_slot) return .none;
    const either = a.kind | b.kind;
    if (slot != 0) return if (either & abi.acc_write != 0) .conflict else .none;
    const code = abi.acc_code | abi.acc_code_write;
    if (either & abi.acc_code_write != 0 and a.kind & code != 0 and b.kind & code != 0) return .conflict;
    const exact = abi.acc_bal | abi.acc_write;
    const changes = abi.acc_write | abi.acc_spend | abi.acc_add | abi.acc_pay;
    if (a.kind & exact != 0 and b.kind & changes != 0) return .conflict;
    if (b.kind & exact != 0 and a.kind & changes != 0) return .conflict;
    const owner = abi.acc_spend;
    if (a.kind & owner != 0 and b.kind & (owner | abi.acc_pay) != 0) return .conflict;
    if (b.kind & owner != 0 and a.kind & abi.acc_pay != 0) return .conflict;
    const payers = a.kind & abi.acc_pay != 0 and b.kind & abi.acc_pay != 0 and a.share != 0 and b.share != 0;
    return if (payers) .over else .none;
}

/// Smallest member of every connected set of groups.
fn components(list: []const Record, live: []const u32, groups: u32, out: []u32) void {
    for (out[0..groups], 0..) |*root, i| root.* = @intCast(i);
    var needs: [accounts]u64 = @splat(0);
    for (list) |r| {
        if (live[r.group] != 0 and r.kind & abi.acc_pay != 0) needs[r.key] += r.share;
    }
    for (list) |a| for (list) |b| {
        if (a.group == b.group or live[a.group] == 0 or live[b.group] == 0) continue;
        switch (relation(a, b)) {
            .none => continue,
            .conflict => {},
            .over => if (needs[a.key] <= a.budget) continue,
        }
        unite(out[0..groups], a.group, b.group);
    };
}

fn unite(roots: []u32, a: u32, b: u32) void {
    const low = @min(roots[a], roots[b]);
    const high = @max(roots[a], roots[b]);
    if (low == high) return;
    for (roots) |*root| {
        if (root.* == high) root.* = low;
    }
}

const Model = struct {
    balances: [accounts]u256,
    nonces: [accounts]u64,
    codes: [accounts]u32,
    values: [slots]u256,

    fn read(state: *const gpu.state.State) Model {
        var self: Model = undefined;
        for (0..accounts) |i| {
            const rec = state.findAccount(addressOf(@intCast(i)));
            self.balances[i] = if (rec) |r| r.balance.int() else 0;
            self.nonces[i] = if (rec) |r| @bitCast(r.nonce) else 0;
            self.codes[i] = if (rec) |r| r.code else 0;
        }
        for (0..slots) |i| {
            const rec = state.findSlot(slotOwner(@intCast(i)), slotKey(@intCast(i)));
            self.values[i] = if (rec) |r| r.value.int() else 0;
        }
        return self;
    }

    fn apply(self: *Model, list: []const Record, live: []const u32) void {
        for (list) |r| {
            if (live[r.group] == 0) continue;
            if (r.kind & abi.acc_slot != 0) {
                if (r.kind & abi.acc_write != 0) self.values[r.key] = r.value;
                continue;
            }
            if (r.kind & abi.acc_write != 0) self.balances[r.key] = r.value;
            if (r.kind & (abi.acc_add | abi.acc_spend | abi.acc_pay) != 0) self.balances[r.key] +%= r.value;
            if (r.kind & (abi.acc_write | abi.acc_spend) != 0) self.nonces[r.key] = r.nonce;
            if (r.kind & abi.acc_code_write != 0) self.codes[r.key] = r.code;
        }
    }
};

test "conflict pairs, commits and undo equal a pairwise model" {
    var world: World = undefined;
    try world.init(.{ .accounts = 2048, .slots = 2048, .seed = 5 });
    defer world.deinit();
    var list: std.ArrayList(Record) = .empty;
    defer list.deinit(testing.allocator);
    var log: engine.undo.Log = .{ .allocator = testing.allocator };
    defer log.deinit();
    const live = world.flight.liveWords();
    var clean: u32 = 0;
    var dirty: u32 = 0;
    for (0..400) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        try world.fill(random);
        const groups = 1 + random.uintLessThan(u32, 90);
        try generate(random, &list, groups, 2 + random.uintLessThan(u32, 300), &world.state);
        for (live[0..groups]) |*word| word.* = @intFromBool(random.uintLessThan(u32, 8) != 0);
        while (true) {
            world.write(list.items);
            const before: Model = .read(&world.state);
            const n = try world.settle(@intCast(list.items.len), engine.kernels.stale | engine.kernels.undo);
            try testing.expectEqual(@as(u32, 0), n.fault);
            var expected: [90]u32 = undefined;
            components(list.items, live, groups, &expected);
            var actual: [90]u32 = undefined;
            for (actual[0..groups], 0..) |*root, i| root.* = @intCast(i);
            for (world.flight.pairs.slice([2]u32)[0..n.conflicts]) |pair| {
                try testing.expect(pair[0] != pair[1] and live[pair[0]] != 0 and live[pair[1]] != 0);
                unite(actual[0..groups], pair[0], pair[1]);
            }
            try testing.expectEqualSlices(u32, expected[0..groups], actual[0..groups]);
            var model = before;
            if (n.committed != 0) model.apply(list.items, live);
            try testing.expectEqualDeep(model, Model.read(&world.state));
            if (n.committed == 0) {
                try testing.expect(n.conflicts != 0);
                dirty += 1;
                // Keep one group of every set and try again.
                for (actual[0..groups], 0..) |root, i| {
                    if (root != i) live[i] = 0;
                }
                continue;
            }
            try testing.expectEqual(@as(u32, 0), n.conflicts);
            clean += 1;
            try log.keep(world.flight.access.slice(abi.Access)[0..list.items.len], live);
            log.restore(&world.state);
            try testing.expectEqualDeep(before, Model.read(&world.state));
            break;
        }
    }
    try testing.expect(clean == 400 and dirty > 100);
}

test "more paying contracts than budget entries stay correct" {
    var world: World = undefined;
    try world.init(.{ .accounts = 4096, .slots = 16 });
    defer world.deinit();
    const contracts = 1500;
    for (0..contracts) |i| {
        _ = try world.state.addAccount(.{ .addr = addressOf(@intCast(i)), .balance = .from(1000) });
    }
    var list: std.ArrayList(Record) = .empty;
    defer list.deinit(testing.allocator);
    // Two payers per contract that fit into its budget; every tenth contract gets a third one that does not.
    for (0..contracts) |i| {
        const payers: u32 = if (i % 10 == 0) 3 else 2;
        for (0..payers) |k| try list.append(testing.allocator, .{
            .group = @intCast(i * 3 + k),
            .key = @intCast(i),
            .kind = abi.acc_pay,
            .nonce = 0,
            .code = 0,
            .share = 400,
            .budget = 1000,
            .value = 0 -% @as(u256, 400),
        });
    }
    world.write(list.items);
    const n = try world.settle(@intCast(list.items.len), 0);
    try testing.expect(n.conflicts != 0 and n.committed == 0);
    var linked: [contracts]u32 = @splat(0);
    for (world.flight.pairs.slice([2]u32)[0..n.conflicts]) |pair| {
        try testing.expectEqual(pair[0] / 3, pair[1] / 3);
        linked[pair[0] / 3] += 1;
    }
    var without: u32 = 0;
    for (linked, 0..) |links, i| {
        // Over budget all three are one set. Without an entry payers form a chain as well.
        if (i % 10 == 0) try testing.expect(links >= 2) else without += @intFromBool(links != 0);
    }
    // 512 entries: most contracts have none.
    try testing.expect(without > 500 and without < contracts * 9 / 10);
}

test "new keys that do not fit or do not find a place are found again after a repair" {
    var world: World = undefined;
    try world.init(.{ .accounts = 16, .slots = 16 });
    defer world.deinit();
    var list: std.ArrayList(Record) = .empty;
    defer list.deinit(testing.allocator);
    for (0..200) |i| try list.append(testing.allocator, .{
        .group = @intCast(i),
        .key = @intCast(i % 150),
        .kind = abi.acc_add,
        .nonce = 0,
        .code = 0,
        .share = 0,
        .budget = 0,
        .value = i,
    });
    world.write(list.items);
    var n = try world.settle(200, 0);
    try testing.expect(n.fault != 0 and n.committed == 0);
    // The index names records now. The repair has to remove these entries.
    try testing.expectEqual(@as(u32, 200), world.flight.ctl().fresh_accts);
    try engine.rounds.Rounds.repairTables(&world.state, n.fault, world.flight.ctl());
    n = try world.settle(200, 0);
    try testing.expectEqual(@as(u32, 1), n.committed);
    try testing.expectEqual(@as(u32, 150), world.state.accts.count);
    for (0..150) |i| {
        const sum: u256 = if (i < 50) 2 * i + 150 else i;
        try testing.expectEqual(sum, world.state.findAccount(addressOf(@intCast(i))).?.balance.int());
    }
}

test "fee chunks preserve wide products and exclude invalid receipts" {
    var world: World = undefined;
    try world.init(.{ .accounts = 16, .slots = 16 });
    defer world.deinit();
    const tx_count: u32 = 257;
    const gas = std.math.maxInt(u32);
    const tip = std.math.maxInt(u128);
    var executed: u64 = 0;
    for (world.flight.txs.slice(abi.Tx)[0..tx_count], world.flight.receipts.slice(abi.Receipt)[0..tx_count], 0..) |*tx, *rc, i| {
        tx.* = .{ .from = .{}, .gas_limit = gas, .max_fee = @splat(0xffff_ffff), .tip = @splat(0xffff_ffff) };
        // Success, revert and exceptional halt all pay fees. An invalid receipt pays nothing,
        // even if a stale gas field is nonzero. Cross a full 256-receipt chunk boundary.
        const status: gpu.types.Status = switch (i % 4) {
            0 => .success,
            1 => .revert,
            2 => .out_of_gas,
            else => .bad_nonce,
        };
        rc.* = .{ .status = @backingInt(status), .gas_used = gas };
        executed += @intFromBool(status != .bad_nonce);
    }
    world.flight.count().* = .{};
    world.flight.syncTables(&world.state);
    world.flight.syncCode(&world.state);
    world.flight.progress.part.range.count = tx_count;
    var launched = try world.launcher.launch(&world.state, &world.flight, .{
        .runs = &.{},
        .range = .{ .first = 0, .count = tx_count },
        .flags = 0,
    });
    _ = try launched.main.wait();
    try testing.expectEqual(@as(u32, 0), world.flight.count().fault);
    try testing.expectEqual(@as(u32, 1), world.flight.count().committed);
    const sum = try world.flight.sum();
    try testing.expectEqual(@as(u256, executed) * gas * tip, sum.fee);
    try testing.expectEqual(executed * gas, sum.gas);
}

test "fused commit handles uncontended SPEND vs credited SPEND and chunked FeePart counts" {
    var world: World = undefined;
    try world.init(.{ .accounts = 64, .slots = 16, .seed = 9 });
    defer world.deinit();

    // Account 0: uncontended GE_ACC_SPEND with multi-limb borrow (non-atomic add_balance_plain path).
    // Account 1: GE_ACC_SPEND + GE_ACC_ADD on the same account (atomic add_balance path).
    const bal0: u256 = (@as(u256, 1) << 128) + 10;
    const bal1: u256 = (@as(u256, 1) << 96) + 5;
    _ = try world.state.addAccount(.{ .addr = addressOf(0), .nonce = .{ 3, 0 }, .balance = .from(bal0) });
    _ = try world.state.addAccount(.{ .addr = addressOf(1), .nonce = .{ 7, 0 }, .balance = .from(bal1) });
    const records = [_]Record{
        .{ .group = 0, .key = 0, .kind = abi.acc_spend, .nonce = 4, .code = 0, .share = 0, .budget = 0, .value = 0 -% @as(u256, 100) },
        .{ .group = 1, .key = 1, .kind = abi.acc_spend, .nonce = 8, .code = 0, .share = 0, .budget = 0, .value = 0 -% @as(u256, 50) },
        .{ .group = 2, .key = 1, .kind = abi.acc_add, .nonce = 0, .code = 0, .share = 0, .budget = 0, .value = (@as(u256, 1) << 64) + 75 },
    };
    world.write(&records);

    // Populate 300 receipts spanning 2 contiguous 256-tx chunks with logs and outputs.
    const tx_count: u32 = 300;
    const txs = world.flight.txs.slice(abi.Tx)[0..tx_count];
    const receipts = world.flight.receipts.slice(abi.Receipt)[0..tx_count];
    const logs = world.flight.logs.slice(u32);
    // One log at word 0: 2 topics + 32 bytes data -> 7 + 16 + 8 = 31 words.
    @memset(logs[0..32], 0);
    logs[5] = 2;
    logs[6] = 32;
    for (txs, receipts, 0..) |*tx, *rc, i| {
        tx.* = .{
            .from = addressOf(@intCast(i % 2)),
            .to = addressOf(2),
            .gas_limit = 50_000,
            .max_fee = .{ 10, 0, 0, 0 },
            .tip = .{ 4, 0, 0, 0 },
        };
        rc.* = .{
            .status = 1,
            .gas_used = 21_000,
            .out_off = 0,
            .out_len = 32,
            .log_off = 0,
            .log_count = if (i % 2 == 0) 1 else 0,
            .log_words = if (i % 2 == 0) 31 else 0,
            .steps = 10,
        };
    }
    const n = world.flight.count();
    n.* = .{ .access = records.len, .log = 32, .out = 8 };
    world.flight.syncTables(&world.state);
    world.flight.syncCode(&world.state);
    var launched = try world.launcher.launch(&world.state, &world.flight, .{
        .runs = &.{},
        .range = .{ .first = 0, .count = tx_count },
        .flags = 0,
    });
    _ = try launched.main.wait();
    try testing.expectEqual(@as(u32, 0), n.fault);
    try testing.expectEqual(@as(u32, 1), n.committed);

    try testing.expectEqual(bal0 - 100, world.state.findAccount(addressOf(0)).?.balance.int());
    try testing.expectEqual(@as(u64, 4), @as(u64, @bitCast(world.state.findAccount(addressOf(0)).?.nonce)));
    try testing.expectEqual(bal1 - 50 + (@as(u256, 1) << 64) + 75, world.state.findAccount(addressOf(1)).?.balance.int());
    try testing.expectEqual(@as(u64, 8), @as(u64, @bitCast(world.state.findAccount(addressOf(1)).?.nonce)));

    const parts = world.flight.parts.slice(engine.kernels.FeePart)[0..engine.flights.Flight.feeChunks(tx_count)];
    try testing.expectEqual(@as(usize, 2), parts.len);
    // Chunk 0: 256 txs, 128 with 1 log (2 topics, 32B) + all 256 with 32B output.
    try testing.expectEqual(@as(u32, 0), parts[0].corrupt);
    try testing.expectEqual(@as(u32, 128), parts[0].logs);
    try testing.expectEqual(@as(u32, 256), parts[0].topics);
    try testing.expectEqual(@as(u32, 256 * 32 + 128 * 32), parts[0].bytes);
    try testing.expectEqual(@as(u64, 256 * 21_000), parts[0].gas);
    try testing.expectEqual(@as(u64, 256 * 10), parts[0].steps);
    // Chunk 1: 44 txs, 22 with 1 log (2 topics, 32B) + all 44 with 32B output.
    try testing.expectEqual(@as(u32, 0), parts[1].corrupt);
    try testing.expectEqual(@as(u32, 22), parts[1].logs);
    try testing.expectEqual(@as(u32, 44), parts[1].topics);
    try testing.expectEqual(@as(u32, 44 * 32 + 22 * 32), parts[1].bytes);
    try testing.expectEqual(@as(u64, 44 * 21_000), parts[1].gas);
    try testing.expectEqual(@as(u64, 44 * 10), parts[1].steps);
}
