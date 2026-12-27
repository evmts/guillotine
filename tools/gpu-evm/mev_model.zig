//! Two constant-product venues per market. Inputs and outputs use native-token wei.
const std = @import("std");
const types = @import("gpu").types;
pub const ether = 1_000_000_000_000_000_000;

pub const Config = struct {
    markets: usize = 64,
    sizes: usize = 32,
    rounds: usize = 12,
    warmup: usize = 3,
    gas_gwei: usize = 20,
    seed: u64 = 901,
    reuse_input: bool = false,
    blocking_wait: bool = false,
    gpu_reduce: bool = false,
    fuse_reduce: bool = false,
    compact_lanes: bool = false,
    profile: bool = false,

    /// Only the synthetic quote program uses this smaller initial scratch layout.
    /// Keep all larger retry classes intact.
    pub fn classes(self: Config) @TypeOf(@import("gpu").engine.lanes.default) {
        var result = @import("gpu").engine.lanes.default;
        if (self.compact_lanes) result[0] = .{
            .lanes = @min(16384, std.mem.alignForward(u32, @intCast(self.count()), 32)),
            .budget = 4096,
            .stack = 32,
            .memory = 256,
            .accts = 4,
            .slots = 8,
            .journal = 16,
            .frames = 2,
            .logs = 8,
            .code = 32,
        };
        return result;
    }

    pub fn count(self: Config) usize {
        return self.markets * self.sizes * 2;
    }

    pub fn candidate(self: Config, i: usize) Candidate {
        return .{ .market = i / self.sizes / 2, .reverse = i / self.sizes % 2 == 1, .size = i % self.sizes };
    }
};

pub fn parse(args: anytype) error{BadArguments}!Config {
    if (args.len % 2 != 0) return error.BadArguments;
    var cfg: Config = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const key = args[i];
        const n = std.fmt.parseInt(usize, args[i + 1], 10) catch return error.BadArguments;
        if (std.mem.eql(u8, key, "--markets")) {
            cfg.markets = n;
        } else if (std.mem.eql(u8, key, "--sizes")) {
            cfg.sizes = n;
        } else if (std.mem.eql(u8, key, "--rounds")) {
            cfg.rounds = n;
        } else if (std.mem.eql(u8, key, "--warmup")) {
            cfg.warmup = n;
        } else if (std.mem.eql(u8, key, "--gas-gwei")) {
            cfg.gas_gwei = n;
        } else if (std.mem.eql(u8, key, "--seed")) {
            cfg.seed = n;
        } else if (std.mem.eql(u8, key, "--reuse-input")) {
            if (n > 1) return error.BadArguments;
            cfg.reuse_input = n == 1;
        } else if (std.mem.eql(u8, key, "--gpu-reduce")) {
            if (n > 1) return error.BadArguments;
            cfg.gpu_reduce = n == 1;
        } else if (std.mem.eql(u8, key, "--fuse-reduce")) {
            if (n > 1) return error.BadArguments;
            cfg.fuse_reduce = n == 1;
        } else if (std.mem.eql(u8, key, "--compact-lanes")) {
            if (n > 1) return error.BadArguments;
            cfg.compact_lanes = n == 1;
        } else if (std.mem.eql(u8, key, "--profile")) {
            if (n > 1) return error.BadArguments;
            cfg.profile = n == 1;
        } else if (std.mem.eql(u8, key, "--blocking-wait")) {
            if (n > 1) return error.BadArguments;
            cfg.blocking_wait = n == 1;
        } else return error.BadArguments;
    }
    if (cfg.markets == 0 or cfg.markets > 1024 or cfg.sizes == 0 or cfg.sizes > 512 or
        cfg.count() > 65536 or cfg.rounds == 0 or cfg.rounds > 100 or cfg.warmup > 20 or cfg.gas_gwei > 10000)
        return error.BadArguments;
    if (cfg.fuse_reduce and (!cfg.gpu_reduce or cfg.profile)) return error.BadArguments;
    return cfg;
}

pub const Candidate = struct {
    market: usize,
    reverse: bool,
    size: usize,

    pub fn input(self: Candidate) u256 {
        return @as(u256, self.size + 1) * (ether / 4);
    }

    pub fn keys(self: Candidate) [2]usize {
        const base = self.market * 4;
        return if (self.reverse) .{ base + 2, base + 1 } else .{ base, base + 3 };
    }

    pub fn output(self: Candidate, reserves: []const u256) u256 {
        const a, const b = self.keys();
        const tokens = quote(self.input(), reserves[a], reserves[a + 1]);
        return quote(tokens, reserves[b], reserves[b - 1]);
    }
};

/// Generated reserves stay below 2^83. Even the fee-adjusted product fits in 176 bits.
fn quote(amount: u256, x: u256, y: u256) u256 {
    const paid = amount * 997;
    return paid * y / (1000 * x + paid);
}

pub const Scenario = enum { dislocated, balanced };

pub fn fill(reserves: []u256, scenario: Scenario, seed: u64) void {
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    for (0..reserves.len / 4) |m| {
        const a = @as(u256, 500 + random.uintLessThan(u32, 1501)) * ether;
        const b = @as(u256, 500 + random.uintLessThan(u32, 1501)) * ether;
        const premium: u256 = if (scenario == .balanced) 0 else 80 + random.uintLessThan(u32, 421);
        const flip = random.boolean();
        reserves[m * 4 ..][0..4].* = .{
            a, a * 2000 * (10000 + if (flip) premium else 0) / 10000,
            b, b * 2000 * (10000 + if (flip) 0 else premium) / 10000,
        };
    }
}

pub const Winner = struct { index: usize, net: u256, output: u256, gas_cost: u256 };
pub const Ranking = struct {
    profitable: usize = 0,
    best: ?Winner = null,

    pub fn offer(self: *Ranking, index: usize, input: u256, output: u256, gas_cost: u256) void {
        if (output <= input + gas_cost) return;
        self.profitable += 1;
        const net = output - input - gas_cost;
        if (self.best == null or net > self.best.?.net)
            self.best = .{ .index = index, .net = net, .output = output, .gas_cost = gas_cost };
    }
};

/// Shared timed ranking for serial and GPU receipts. No allocation or cached batch data.
/// For <=64-bit usize and u32 gwei: input < 2^122, gas < 2^126, cost < 2^127.
/// See verify/smt/mev_rank.py for bounds, cyclic input and saturated-maximum invariants.
pub fn rank(cfg: Config, receipts: []const types.Receipt) !Ranking {
    if (receipts.len != cfg.count()) return error.MissingQuote;
    if (cfg.gas_gwei > std.math.maxInt(u32)) return rankWide(cfg, receipts);
    const price = @as(u64, cfg.gas_gwei) * 1_000_000_000;
    var result: Ranking = .{};
    var peak: u128 = 0;
    var input: u128 = 0;
    var remaining: usize = 0;
    for (receipts, 0..) |r, i| {
        if (r.status != .revert or r.output.len != 32 or r.logs.len != 0) return error.InvalidQuote;
        if (remaining == 0) {
            remaining = cfg.sizes;
            input = 0;
        }
        remaining -= 1;
        input += ether / 4;
        const gas = @as(u128, r.gas_used) * price;
        const high = std.mem.readInt(u128, r.output[0..16], .big);
        const low = std.mem.readInt(u128, r.output[16..32], .big);
        if (high != 0) {
            result.offer(i, input, (@as(u256, high) << 128) | low, gas);
            if (result.best) |best| peak = @intCast(@min(best.net, std.math.maxInt(u128)));
            continue;
        }
        const cost = input + gas;
        if (low <= cost) continue;
        result.profitable += 1;
        const net = low - cost;
        if (net <= peak) continue;
        peak = net;
        result.best = .{ .index = i, .net = net, .output = low, .gas_cost = gas };
    }
    return result;
}

// Original ranking loop: independent wide oracle and fallback for prices beyond u32 gwei.
pub fn rankWide(cfg: Config, receipts: []const types.Receipt) !Ranking {
    if (receipts.len != cfg.count()) return error.MissingQuote;
    var result: Ranking = .{};
    for (receipts, 0..) |r, i| {
        if (r.status != .revert or r.output.len != 32 or r.logs.len != 0) return error.InvalidQuote;
        const output = std.mem.readInt(u256, r.output[0..32], .big);
        result.offer(i, cfg.candidate(i).input(), output, @as(u256, r.gas_used) * cfg.gas_gwei * 1_000_000_000);
    }
    return result;
}

test "constant product rounding and balanced markets, seed 901" {
    const expect = std.testing.expect;
    var random = std.Random.DefaultPrng.init(901);
    for (0..2000) |_| {
        const x: u256 = random.random().uintLessThan(u64, 10000) + 1;
        const y: u256 = random.random().uintLessThan(u64, 10000) + 1;
        const a: u256 = random.random().uintLessThan(u64, 5000) + 1;
        const b = quote(a, x, y);
        try expect(b < y);
        const adjusted = x * 1000 + a * 997;
        try expect(adjusted * (y - b) >= x * y * 1000);
        try expect(adjusted * (y - b - 1) < x * y * 1000);
        try expect(quote(b, y, x) < a);
    }
}

test "gas can erase a winning trade and ties keep the first candidate" {
    const expect = std.testing.expect;
    var result: Ranking = .{};
    result.offer(0, 100, 110, 10);
    try expect(result.best == null);
    result.offer(1, 100, 122, 10);
    result.offer(2, 100, 130, 18);
    result.offer(3, 100, 150, 49);
    try expect(result.profitable == 3);
    try expect(result.best.?.index == 1 and result.best.?.net == 12);
    result.offer(4, 100, 124, 10);
    try expect(result.best.?.index == 4 and result.best.?.net == 14);
}

test "route index covers both directions and every size exactly once" {
    const cfg: Config = .{ .markets = 3, .sizes = 5 };
    var seen: [30]bool = @splat(false);
    for (0..cfg.count()) |i| {
        const c = cfg.candidate(i);
        const key = (c.market * 2 + @intFromBool(c.reverse)) * cfg.sizes + c.size;
        try std.testing.expect(!seen[key]);
        seen[key] = true;
    }
    for (seen) |present| try std.testing.expect(present);
}

test "invalid search options cannot silently change the workload" {
    for ([_][]const []const u8{
        &.{ "--markets", "0" },                     &.{ "--sizes", "99999" },   &.{ "--gas-gwei", "-1" },
        &.{ "--rounds", "0" },                      &.{ "--oops", "4" },        &.{"--seed"},
        &.{ "--markets", "512", "--sizes", "512" }, &.{ "--reuse-input", "2" },
    }) |argv| try std.testing.expectError(error.BadArguments, parse(argv));
}

test "a 5 percent gap yields a positive round trip in one direction only" {
    const cfg: Config = .{ .markets = 1, .sizes = 1 };
    const reserves = [_]u256{ 1000 * ether, 2100000 * ether, 1000 * ether, 2000000 * ether };
    const forward = cfg.candidate(0);
    const reverse = cfg.candidate(1);
    try std.testing.expect(forward.output(&reserves) > forward.input() + 100000 * 20_000_000_000);
    try std.testing.expect(reverse.output(&reserves) < reverse.input());
    var equal: [4]u256 = undefined;
    fill(&equal, .balanced, 901);
    for ([_]Candidate{ forward, reverse }) |c| try std.testing.expect(c.output(&equal) < c.input());
}

test "resident inputs and blocking waits are opt-in" {
    try std.testing.expect(!(try parse(&[_][]const u8{})).blocking_wait);
    try std.testing.expect((try parse(&[_][]const u8{ "--blocking-wait", "1" })).blocking_wait);
    try std.testing.expectError(error.BadArguments, parse(&[_][]const u8{ "--blocking-wait", "2" }));
    try std.testing.expect(!(try parse(&[_][]const u8{})).reuse_input);
    try std.testing.expect((try parse(&[_][]const u8{ "--reuse-input", "1" })).reuse_input);
}

test "ranking keeps exact gas, wide outputs, narrow successors and first ties" {
    const cfg: Config = .{ .markets = 1, .sizes = 3, .gas_gwei = 10000 };
    const step = ether / 4;
    const wide = @as(u256, 1) << 128;
    const maximum: u256 = std.math.maxInt(u256);
    var words: [6][32]u8 = @splat(@splat(0));
    var receipts: [6]types.Receipt = undefined;
    for (&receipts, &words) |*receipt, *word| receipt.* = .{ .status = .revert, .output = word };
    receipts[0].gas_used = std.math.maxInt(u64);
    std.mem.writeInt(u256, &words[0], wide, .big);
    std.mem.writeInt(u256, &words[1], wide - 1, .big);
    var result = try rank(cfg, &receipts);
    try std.testing.expect(std.meta.eql(try rankWide(cfg, &receipts), result));
    try std.testing.expectEqual(@as(usize, 2), result.profitable);
    try std.testing.expectEqual(@as(usize, 1), result.best.?.index);
    try std.testing.expectEqual(wide - 1 - 2 * step, result.best.?.net);
    std.mem.writeInt(u256, &words[2], wide + 3 * step, .big);
    std.mem.writeInt(u256, &words[3], wide - 1, .big);
    result = try rank(cfg, &receipts);
    try std.testing.expect(std.meta.eql(try rankWide(cfg, &receipts), result));
    try std.testing.expectEqual(@as(usize, 4), result.profitable);
    try std.testing.expectEqual(@as(usize, 2), result.best.?.index);
    try std.testing.expectEqual(wide, result.best.?.net);
    std.mem.writeInt(u256, &words[4], maximum - step, .big);
    std.mem.writeInt(u256, &words[5], maximum, .big);
    result = try rank(cfg, &receipts);
    try std.testing.expect(std.meta.eql(try rankWide(cfg, &receipts), result));
    try std.testing.expectEqual(@as(usize, 6), result.profitable);
    try std.testing.expectEqual(@as(usize, 4), result.best.?.index);
    try std.testing.expectEqual(maximum - 3 * step, result.best.?.net);
    try std.testing.expectEqual(maximum - step, result.best.?.output);
    try std.testing.expectEqual(@as(u256, 0), result.best.?.gas_cost);
    // Every receipt breaks even, then every receipt ties one wei above its exact cost.
    for (&receipts, &words, 0..) |*receipt, *word, i| {
        receipt.gas_used = std.math.maxInt(u64) - i;
        const cost = cfg.candidate(i).input() + @as(u256, receipt.gas_used) * cfg.gas_gwei * 1_000_000_000;
        std.mem.writeInt(u256, word, cost, .big);
    }
    try std.testing.expect(std.meta.eql(Ranking{}, try rank(cfg, &receipts)));
    for (&words) |*word| std.mem.writeInt(u256, word, std.mem.readInt(u256, word, .big) + 1, .big);
    result = try rank(cfg, &receipts);
    try std.testing.expect(std.meta.eql(try rankWide(cfg, &receipts), result));
    try std.testing.expectEqual(@as(usize, 6), result.profitable);
    try std.testing.expectEqual(@as(usize, 0), result.best.?.index);
    try std.testing.expectEqual(@as(u256, 1), result.best.?.net);
    try std.testing.expectEqual(@as(u256, std.math.maxInt(u64)) * 10_000_000_000_000, result.best.?.gas_cost);
}

test "ranking validates every receipt even after a full-width winner" {
    const cfg: Config = .{ .markets = 1, .sizes = 2 };
    const word: [33]u8 = @splat(0xff);
    const valid: types.Receipt = .{ .status = .revert, .output = word[0..32] };
    var receipts: [5]types.Receipt = @splat(valid);
    for ([_]usize{ 0, 3, 5 }) |len| {
        try std.testing.expectError(error.MissingQuote, rank(cfg, receipts[0..len]));
        try std.testing.expectError(error.MissingQuote, rankWide(cfg, receipts[0..len]));
    }
    const logs = [_]types.Log{.{ .address = @splat(0), .topics = &.{}, .data = &.{} }};
    for (0..4) |i| {
        for ([_]usize{ 0, 31, 33 }) |len| {
            receipts[i].output = word[0..len];
            try std.testing.expectError(error.InvalidQuote, rank(cfg, receipts[0..4]));
            try std.testing.expectError(error.InvalidQuote, rankWide(cfg, receipts[0..4]));
        }
        receipts[i] = valid;
        for ([_]types.Status{ .success, .out_of_gas, .invalid, @fromBackingInt(101) }) |status| {
            receipts[i].status = status;
            try std.testing.expectError(error.InvalidQuote, rank(cfg, receipts[0..4]));
            try std.testing.expectError(error.InvalidQuote, rankWide(cfg, receipts[0..4]));
        }
        receipts[i] = valid;
        receipts[i].logs = &logs;
        try std.testing.expectError(error.InvalidQuote, rank(cfg, receipts[0..4]));
        try std.testing.expectError(error.InvalidQuote, rankWide(cfg, receipts[0..4]));
        receipts[i] = valid;
    }
    try std.testing.expect(std.meta.eql(try rankWide(cfg, receipts[0..4]), try rank(cfg, receipts[0..4])));
    try std.testing.expect(std.meta.eql(Ranking{}, try rank(.{ .markets = 0, .sizes = 0 }, &.{})));
}

test "ranking differential arbitrary words, sizes and gas, seeds 901 and 0x72616e6b" {
    var words: [2048][32]u8 = undefined;
    var receipts: [2048]types.Receipt = undefined;
    for ([_]u64{ 901, 0x72616e6b }) |seed| {
        var rng = std.Random.DefaultPrng.init(seed);
        const random = rng.random();
        for (0..96) |round| {
            const cfg: Config = .{
                .markets = 1 + random.uintLessThan(usize, 2),
                .sizes = switch (round % 8) {
                    0 => 1,
                    1 => 512,
                    else => 1 + random.uintLessThan(usize, 512),
                },
                .gas_gwei = switch (round % 6) {
                    0 => 0,
                    1 => 10000,
                    2 => std.math.maxInt(u32),
                    3 => @as(usize, std.math.maxInt(u32)) + 1,
                    4 => std.math.maxInt(usize),
                    else => random.uintLessThan(usize, 10001),
                },
            };
            for (receipts[0..cfg.count()], words[0..cfg.count()], 0..) |*receipt, *word, i| {
                const gas = random.int(u64);
                const cost = cfg.candidate(i).input() + @as(u256, gas) * cfg.gas_gwei * 1_000_000_000;
                const output: u256 = switch (random.uintLessThan(u8, 9)) {
                    0 => random.int(u256),
                    1 => random.int(u128),
                    2 => std.math.maxInt(u256),
                    3 => cost,
                    4 => cost - 1,
                    5 => cost + 1,
                    6 => @as(u256, 1) << 128,
                    7 => random.int(u64),
                    else => cost + random.uintLessThan(u32, 4),
                };
                std.mem.writeInt(u256, word, output, .big);
                receipt.* = .{ .status = .revert, .output = word, .gas_used = gas };
            }
            const expected = try rankWide(cfg, receipts[0..cfg.count()]);
            const actual = try rank(cfg, receipts[0..cfg.count()]);
            try std.testing.expect(std.meta.eql(expected, actual));
        }
    }
}

test "GPU quote reduction is explicitly opt-in" {
    try std.testing.expect(!(try parse(&[_][]const u8{})).gpu_reduce);
    try std.testing.expect((try parse(&[_][]const u8{ "--gpu-reduce", "1" })).gpu_reduce);
    try std.testing.expect(!(try parse(&[_][]const u8{ "--gpu-reduce", "0" })).gpu_reduce);
    try std.testing.expectError(error.BadArguments, parse(&[_][]const u8{ "--gpu-reduce", "2" }));
}

test "fused quote reduction requires explicit GPU reduction" {
    try std.testing.expect(!(try parse(&[_][]const u8{})).fuse_reduce);
    try std.testing.expectError(error.BadArguments, parse(&[_][]const u8{ "--fuse-reduce", "1" }));
    try std.testing.expectError(error.BadArguments, parse(&[_][]const u8{ "--fuse-reduce", "2" }));
    const cfg = try parse(&[_][]const u8{ "--gpu-reduce", "1", "--fuse-reduce", "1" });
    try std.testing.expect(cfg.gpu_reduce and cfg.fuse_reduce);
}

test "compact lanes only change the first class on request" {
    const lanes = @import("gpu").engine.lanes;
    try std.testing.expectEqualDeep(lanes.default, (try parse(&[_][]const u8{})).classes());
    try std.testing.expectError(error.BadArguments, parse(&[_][]const u8{ "--compact-lanes", "2" }));
    const cfg = try parse(&[_][]const u8{ "--compact-lanes", "1" });
    for ([_]usize{ 1, 16, 17, 8192, 8193, 32768 }, [_]u32{ 32, 32, 64, 16384, 16384, 16384 }) |markets, expected| {
        var grid = cfg;
        grid.markets = markets;
        grid.sizes = 1;
        const classes = grid.classes();
        try std.testing.expectEqual(expected, classes[0].lanes);
        try std.testing.expectEqualDeep(lanes.default[1..].*, classes[1..].*);
    }
}

test "device profiling uses separate command buffers and excludes fused ranking" {
    try std.testing.expect(!(try parse(&[_][]const u8{})).profile);
    try std.testing.expect(!(try parse(&[_][]const u8{ "--profile", "0" })).profile);
    try std.testing.expect((try parse(&[_][]const u8{ "--profile", "1" })).profile);
    try std.testing.expect((try parse(&[_][]const u8{ "--gpu-reduce", "1", "--profile", "1" })).profile);
    try std.testing.expectError(error.BadArguments, parse(&[_][]const u8{ "--profile", "2" }));
    try std.testing.expectError(error.BadArguments, parse(&[_][]const u8{ "--profile", "1", "--gpu-reduce", "1", "--fuse-reduce", "1" }));
}
