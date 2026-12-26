//! Two constant-product venues per market. Inputs and outputs use native-token wei.
const std = @import("std");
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
        } else if (std.mem.eql(u8, key, "--blocking-wait")) {
            if (n > 1) return error.BadArguments;
            cfg.blocking_wait = n == 1;
        } else return error.BadArguments;
    }
    if (cfg.markets == 0 or cfg.markets > 1024 or cfg.sizes == 0 or cfg.sizes > 512 or
        cfg.count() > 65536 or cfg.rounds == 0 or cfg.rounds > 100 or cfg.warmup > 20 or cfg.gas_gwei > 10000)
        return error.BadArguments;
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
    var rank: Ranking = .{};
    rank.offer(0, 100, 110, 10);
    try expect(rank.best == null);
    rank.offer(1, 100, 122, 10);
    rank.offer(2, 100, 130, 18);
    rank.offer(3, 100, 150, 49);
    try expect(rank.profitable == 3);
    try expect(rank.best.?.index == 1 and rank.best.?.net == 12);
    rank.offer(4, 100, 124, 10);
    try expect(rank.best.?.index == 4 and rank.best.?.net == 14);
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
