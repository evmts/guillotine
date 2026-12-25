//! A mix that follows the transactions of Ethereum mainnet blocks 26,497,900 to 26,498,099.
//!
//! Taken from the repository's statistics (docs/performance/THREE-TIER-EXECUTION.md and
//! bench/blocks/ultrarealistic_contracts.json): 28 % ether transfers, 31.7 % calls of USDT, 12.5 %
//! calls of USDC, 100,577 gas per transaction, 64 % of the transactions at or below 50,000 gas and
//! 91 % at or below 200,000. The split of the remaining 28 % is a choice, listed in `parts`; the
//! repository has no public breakdown of it.
//!
//! USDT, USDC, WETH9 and the Uniswap V2 router and pairs run their mainnet bytecode. The rest runs
//! contracts of this directory.
//!
//! Conflicts: 16 exchange wallets send a fifth of the ether and a quarter of the stablecoin
//! transfers and receive a tenth of both, pools and tokens follow a Zipf distribution, and every
//! WETH withdrawal and token-to-ether swap takes ether out of WETH9.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const payments = @import("payments.zig");
const swaps = @import("swaps.zig");
const compute = @import("compute.zig");
const Orders = @import("orders.zig").Orders;
const Staking = @import("staking.zig").Staking;
const Creation = @import("deploy.zig").Creation;
const Permit = @import("permit.zig").Permit;
const Payouts = @import("payouts.zig").Payouts;
const Failing = @import("failing.zig").Failing;
const Batch = @import("batch.zig").Batch;
const World = world.World;

const Part = enum {
    ether,
    usdt,
    usdc,
    other_token,
    swap,
    route,
    weth,
    liquidity,
    payout,
    staking,
    orders,
    merkle,
    permit,
    compute,
    creation,
    failing,
};

/// Transactions per 1,000.
const parts = [_]struct { part: Part, weight: u32 }{
    .{ .part = .ether, .weight = 280 },
    .{ .part = .usdt, .weight = 317 },
    .{ .part = .usdc, .weight = 125 },
    .{ .part = .other_token, .weight = 80 },
    .{ .part = .swap, .weight = 50 },
    .{ .part = .route, .weight = 12 },
    .{ .part = .weth, .weight = 8 },
    .{ .part = .liquidity, .weight = 4 },
    .{ .part = .payout, .weight = 68 },
    .{ .part = .staking, .weight = 8 },
    .{ .part = .orders, .weight = 6 },
    .{ .part = .merkle, .weight = 6 },
    .{ .part = .permit, .weight = 6 },
    .{ .part = .compute, .weight = 12 },
    .{ .part = .creation, .weight = 6 },
    .{ .part = .failing, .weight = 12 },
};

const wallets_first = 8;
const wallets = 16;
const other_tokens = 64;
const pools = 128;

pub const Mainnet = struct {
    usdt: tokens.Token,
    usdc: tokens.Token,
    others: []tokens.Token,
    swaps: *swaps.Swaps,
    staking: *Staking,
    orders: *Orders,
    merkle: *compute.Merkle,
    permit: *Permit,
    payouts: *Payouts,
    math: *compute.Math,
    keccak: *compute.Keccak,
    memory: *compute.Memory,
    creation: *Creation,
    failing: *Failing,

    pub fn init(w: *World) !*Mainnet {
        const self = try w.arena.create(Mainnet);
        const options = w.options;
        defer w.options = options;
        self.usdt = try tokens.tether(w);
        self.usdc = try tokens.usdc(w);
        self.others = try w.arena.alloc(tokens.Token, other_tokens);
        try payments.fund(w, self.usdt, 1_000_000_000_000);
        try payments.fund(w, self.usdc, 1_000_000_000_000);
        for (self.others, 0..) |*token, i| token.* = try tokens.token(w, 100 + i, w.users[1].address);
        for (w.users, 0..) |user, i| try self.others[zipf(i, other_tokens)].mint(user.address, world.ether * 1000);
        for (World.reserved..w.users.len) |i| {
            const next = w.users[w.after(@intCast(i))].address;
            try self.usdt.approve(w.users[i].address, next, tokens.max);
            try self.usdc.approve(w.users[i].address, next, 1_000_000_000_000);
        }
        w.options.pools = pools;
        self.swaps = try .initPopular(w);
        w.options.pools = 32;
        self.staking = try .init(w);
        self.orders = try .init(w);
        self.creation = try .init(w);
        w.options.txs = @max(options.txs / 32, 64);
        self.merkle = try .init(w);
        self.permit = try .init(w);
        w.options.work = 0;
        self.payouts = try .init(w);
        self.math = try .init(w);
        self.keccak = try .init(w);
        self.memory = try .init(w);
        self.failing = try .init(w);
        return self;
    }

    pub fn emit(self: *Mainnet, b: *Batch) !void {
        var pick: u32 = @intCast(b.world.below(1000));
        for (parts) |entry| {
            if (pick < entry.weight) return self.emitPart(b, entry.part);
            pick -= entry.weight;
        }
    }

    fn emitPart(self: *Mainnet, b: *Batch, part: Part) !void {
        switch (part) {
            .ether => try ether(b),
            .usdt => try stablecoin(b, self.usdt, "usdt"),
            .usdc => try stablecoin(b, self.usdc, "usdc"),
            .other_token => try self.otherToken(b),
            .swap => try self.swaps.emitAny(b),
            .route => try self.swaps.emitRoute(b),
            .weth => try self.wrapping(b),
            .liquidity => try self.swaps.emitLiquidity(b),
            .payout => {
                self.payouts.receivers = @intCast(10 + b.world.below(61));
                try self.payouts.emit(b);
            },
            .staking => try self.staking.emit(b),
            .orders => try self.orders.emit(b),
            .merkle => try self.merkle.emit(b),
            .permit => try self.permit.emit(b),
            .compute => switch (b.world.below(3)) {
                0 => try self.math.emit(b),
                1 => try self.keccak.emit(b),
                else => try self.memory.emit(b),
            },
            .creation => try self.creation.emit(b),
            .failing => try self.failing.emit(b),
        }
    }

    /// One in five transfers leaves an exchange wallet, one in ten goes to one.
    fn ether(b: *Batch) !void {
        const w = b.world;
        const from = if (w.chance(20)) wallet(w) else w.turn();
        const to = if (w.chance(10)) w.users[wallet(w)].address else payments.recipient(w, 15);
        try b.send("ether transfer", from, to, .{ .value = 1 + w.below(10_000_000_000_000_000) });
    }

    /// 88 % transfers, 6 % approvals, 6 % transferFrom. One transfer in four leaves an exchange
    /// wallet, one in ten goes to one, one in five reaches an address without a balance.
    fn stablecoin(b: *Batch, token: tokens.Token, comptime name: []const u8) !void {
        const w = b.world;
        const value = 1 + w.below(10_000_000);
        const kind = w.below(100);
        const from = if (kind < 88 and w.chance(25)) wallet(w) else w.turn();
        const holder = w.users[from].address;
        if (kind >= 94 and w.after(from) != World.reserved) {
            const spender = w.turn();
            const to = payments.recipient(w, 20);
            const data = try tokens.transferFromData(b.arena, holder, to, value);
            try b.send(name ++ " transferFrom", spender, token.address(), .{ .gas = 150_000, .data = data });
            return token.moveFrom(w.users[spender].address, holder, to, value);
        }
        if (kind >= 88) {
            const spender = w.fresh();
            const data = try tokens.approveData(b.arena, spender, value);
            try b.send(name ++ " approve", from, token.address(), .{ .gas = 100_000, .data = data });
            return token.approve(holder, spender, value);
        }
        const to = if (w.chance(10)) w.users[wallet(w)].address else payments.recipient(w, 20);
        try payments.transfer(b, name ++ " transfer", token, from, to, value);
    }

    fn otherToken(self: *Mainnet, b: *Batch) !void {
        const from = b.world.turn();
        const token = self.others[zipf(from, other_tokens)];
        const to = payments.recipient(b.world, 20);
        try payments.transfer(b, "token transfer", token, from, to, 1 + b.world.below(1 << 60));
    }

    fn wrapping(self: *Mainnet, b: *Batch) !void {
        const user = b.world.turn();
        const value = 1 + b.world.below(1_000_000_000_000);
        const weth = self.swaps.amm.weth;
        if (b.world.chance(50)) return payments.deposit(b, weth, user, value);
        try payments.withdraw(b, weth, user, value);
    }

    fn wallet(w: *World) u32 {
        return @intCast(wallets_first + w.below(wallets));
    }
};

/// Assigns an index to one of `n` classes, class k with a share proportional to 1 / (k + 1).
pub fn zipf(index: usize, n: usize) usize {
    var total: f64 = 0;
    for (0..n) |k| total += 1.0 / @as(f64, @floatFromInt(k + 1));
    const low: u32 = @truncate(world.keccakPair(index, n));
    var left = @as(f64, @floatFromInt(low)) / 4294967296.0 * total;
    for (0..n) |k| {
        left -= 1.0 / @as(f64, @floatFromInt(k + 1));
        if (left < 0) return k;
    }
    return n - 1;
}
