//! Trades and liquidity changes on Uniswap V2 pools.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const calldata = @import("calldata.zig");
const amm = @import("amm.zig");
const zipf = @import("mainnet.zig").zipf;
const Batch = @import("batch.zig").Batch;
const World = world.World;
const Pool = amm.Pool;
const word = world.word;

/// Path of a trade.
pub const Kind = enum { token_to_weth, weth_to_token, ether_to_token, token_to_ether, add, remove };

/// Swaps of a token against WETH. Transaction `k` of a batch trades in pool `k % pools`, so a batch
/// has `pools` independent chains of equal length. The default is one pool per transaction.
/// `conflict` percent of the transactions trade in pool 0 instead.
pub const Swaps = struct {
    amm: amm.Amm,
    /// Pool of every user.
    home: []u32,

    pub fn init(w: *World) !*Swaps {
        return create(w, .mainnet, w.options.pools);
    }
    /// The same trades on Router.sol and Pair.sol.
    pub fn initSolidity(w: *World) !*Swaps {
        return create(w, .solidity, w.options.pools);
    }
    /// All trades in one pool: every transaction depends on the one before it.
    pub fn initHot(w: *World) !*Swaps {
        return create(w, .mainnet, 1);
    }

    /// Pool k gets 1/(k + 1) of the traders of pool 0, and every trader owns liquidity.
    pub fn initPopular(w: *World) !*Swaps {
        const self = try prepare(w, .mainnet, w.options.pools);
        for (self.home, 0..) |*home, i| home.* = @intCast(zipf(i, self.amm.pools.len));
        for (w.users, self.home) |user, home| try provide(self.amm, self.amm.pools[home], user.address);
        return self;
    }

    fn prepare(w: *World, flavor: amm.Flavor, wanted: u32) !*Swaps {
        const self = try w.arena.create(Swaps);
        const count = if (wanted == 0) w.options.txs else wanted;
        self.* = .{
            .amm = try .init(w, flavor, try tokens.weth(w), count),
            .home = try w.arena.alloc(u32, w.users.len),
        };
        return self;
    }

    fn create(w: *World, flavor: amm.Flavor, wanted: u32) !*Swaps {
        const self = try prepare(w, flavor, wanted);
        for (w.users, self.home, 0..) |user, *home, i| {
            home.* = @intCast(i % self.amm.pools.len);
            try self.amm.fund(self.amm.pools[home.*], user.address);
            if (w.options.conflict > 0 and home.* != 0) try self.amm.fund(self.amm.pools[0], user.address);
        }
        return self;
    }

    pub fn emit(self: *Swaps, b: *Batch) !void {
        const w = b.world;
        const trader = w.turn();
        const index = if (w.chance(w.options.conflict)) 0 else self.home[trader];
        const kind: Kind = if (w.chance(50)) .token_to_weth else .weth_to_token;
        try trade(self.amm, b, trader, self.amm.pools[index], kind);
    }

    /// 35 % ether to token, 35 % token to ether, 30 % token and WETH.
    pub fn emitAny(self: *Swaps, b: *Batch) !void {
        const trader = b.world.turn();
        const kind: Kind = switch (b.world.below(100)) {
            0...34 => .ether_to_token,
            35...69 => .token_to_ether,
            70...84 => .token_to_weth,
            else => .weth_to_token,
        };
        try trade(self.amm, b, trader, self.amm.pools[self.home[trader]], kind);
    }

    /// A token for another one, through WETH: two pools in one transaction.
    pub fn emitRoute(self: *Swaps, b: *Batch) !void {
        const trader = b.world.turn();
        const count = self.amm.pools.len;
        const first = self.home[trader];
        const second = zipf(b.world.prng.random().int(u32), count);
        const other = if (second == first) (first + 1) % count else second;
        try route(self.amm, b, trader, self.amm.pools[first], self.amm.pools[other]);
    }

    pub fn emitLiquidity(self: *Swaps, b: *Batch) !void {
        const trader = b.world.turn();
        const kind: Kind = if (b.world.chance(50)) .add else .remove;
        try trade(self.amm, b, trader, self.amm.pools[self.home[trader]], kind);
    }
};

/// Adds and removes liquidity through the router: square roots, a protocol fee and shares.
pub const Liquidity = struct {
    amm: amm.Amm,

    pub fn init(w: *World) !*Liquidity {
        const self = try w.arena.create(Liquidity);
        const count = if (w.options.pools == 0) w.options.txs else w.options.pools;
        self.amm = try .init(w, .mainnet, try tokens.weth(w), count);
        for (w.users, 0..) |user, i| try provide(self.amm, self.amm.pools[i % count], user.address);
        return self;
    }

    pub fn emit(self: *Liquidity, b: *Batch) !void {
        const trader = b.world.turn();
        const pool = self.amm.pools[trader % self.amm.pools.len];
        try trade(self.amm, b, trader, pool, if (b.world.chance(50)) .add else .remove);
    }
};

/// Funds a trader and hands it shares of the pool.
pub fn provide(market: amm.Amm, pool: Pool, trader: world.Address) !void {
    try market.fund(pool, trader);
    const shares = pool.shares.contract.get(0) / 1000;
    try pool.shares.mint(trader, shares);
    try pool.shares.approve(trader, market.router.address, tokens.max);
}

/// Sends one trade and moves the model.
pub fn trade(market: amm.Amm, b: *Batch, trader: u32, pool: Pool, kind: Kind) !void {
    const now = market.reserves(pool);
    // Between 0.001 % and 0.1 % of the reserve.
    const share = 1 + b.world.below(100);
    switch (kind) {
        .token_to_weth, .token_to_ether => try sell(market, b, trader, pool, now.token * share / 100_000, kind),
        .weth_to_token, .ether_to_token => try buy(market, b, trader, pool, now.ether * share / 100_000, kind),
        .add => try add(market, b, trader, pool, now.token * share / 100_000),
        .remove => try remove(market, b, trader, pool),
    }
}

/// Accepts half a percent less than the quote, as wallets do.
fn floor(out: u256) u256 {
    return out - out / 200;
}

fn deadline(b: *const Batch) u256 {
    return b.block.timestamp + 1200;
}

fn sell(market: amm.Amm, b: *Batch, trader: u32, pool: Pool, amount: u256, kind: Kind) !void {
    const user = b.world.users[trader].address;
    const now = market.reserves(pool);
    const out = amm.quote(amount, now.token, now.ether);
    const words = [_]u256{
        amount,                     floor(out),                  0xa0, word(user), deadline(b), 2,
        word(pool.token.address()), word(market.weth.address()),
    };
    const unwrap = kind == .token_to_ether;
    const data = if (unwrap)
        try calldata.call(b.arena, "swapExactTokensForETH(uint256,uint256,address[],address,uint256)", &words)
    else
        try calldata.call(b.arena, "swapExactTokensForTokens(uint256,uint256,address[],address,uint256)", &words);
    const label = if (unwrap) "v2 swap token to ether" else "v2 swap token to weth";
    try b.send(label, trader, market.router.address, .{ .gas = 250_000, .data = data });
    try pool.token.moveFrom(market.router.address, user, pool.address(), amount);
    if (unwrap) {
        try market.weth.burn(pool.address(), out);
        market.weth.contract.pay(out);
    } else {
        try market.weth.move(pool.address(), user, out);
    }
    try market.update(pool, b.block);
}

fn route(market: amm.Amm, b: *Batch, trader: u32, first: Pool, second: Pool) !void {
    const user = b.world.users[trader].address;
    const from = market.reserves(first);
    const to = market.reserves(second);
    const amount = from.token * (1 + b.world.below(100)) / 100_000;
    const ether = amm.quote(amount, from.token, from.ether);
    const out = amm.quote(ether, to.ether, to.token);
    const words = [_]u256{
        amount,                      floor(out),                  0xa0,
        word(user),                  deadline(b),                 3,
        word(first.token.address()), word(market.weth.address()), word(second.token.address()),
    };
    const name = "swapExactTokensForTokens(uint256,uint256,address[],address,uint256)";
    const data = try calldata.call(b.arena, name, &words);
    try b.send("v2 swap token to token", trader, market.router.address, .{ .gas = 400_000, .data = data });
    try first.token.moveFrom(market.router.address, user, first.address(), amount);
    try market.weth.move(first.address(), second.address(), ether);
    try market.update(first, b.block);
    try second.token.move(second.address(), user, out);
    try market.update(second, b.block);
}

fn buy(market: amm.Amm, b: *Batch, trader: u32, pool: Pool, amount: u256, kind: Kind) !void {
    const user = b.world.users[trader].address;
    const now = market.reserves(pool);
    const out = amm.quote(amount, now.ether, now.token);
    const path = [_]u256{ 2, word(market.weth.address()), word(pool.token.address()) };
    if (kind == .ether_to_token) {
        const data = try calldata.call(
            b.arena,
            "swapExactETHForTokens(uint256,address[],address,uint256)",
            &([_]u256{ floor(out), 0x80, word(user), deadline(b) } ++ path),
        );
        const args: @import("batch.zig").Send = .{ .gas = 250_000, .value = amount, .data = data };
        try b.send("v2 swap ether to token", trader, market.router.address, args);
        try tokens.wrap(market.weth, pool.address(), amount);
    } else {
        const data = try calldata.call(
            b.arena,
            "swapExactTokensForTokens(uint256,uint256,address[],address,uint256)",
            &([_]u256{ amount, floor(out), 0xa0, word(user), deadline(b) } ++ path),
        );
        try b.send("v2 swap weth to token", trader, market.router.address, .{ .gas = 250_000, .data = data });
        try market.weth.moveFrom(market.router.address, user, pool.address(), amount);
    }
    try pool.token.move(pool.address(), user, out);
    try market.update(pool, b.block);
}

fn add(market: amm.Amm, b: *Batch, trader: u32, pool: Pool, units: u256) !void {
    const user = b.world.users[trader].address;
    const now = market.reserves(pool);
    const ether = units * now.ether / now.token;
    const data = try calldata.call(
        b.arena,
        "addLiquidity(address,address,uint256,uint256,uint256,uint256,address,uint256)",
        &.{
            word(pool.token.address()), word(market.weth.address()), units, 2 * ether, 0, floor(ether), word(user),
            deadline(b),
        },
    );
    try b.send("v2 add liquidity", trader, market.router.address, .{ .gas = 400_000, .data = data });
    try pool.token.moveFrom(market.router.address, user, pool.address(), units);
    try market.weth.moveFrom(market.router.address, user, pool.address(), ether);
    _ = try market.issue(pool, b.block, user, units, ether);
}

fn remove(market: amm.Amm, b: *Batch, trader: u32, pool: Pool) !void {
    const user = b.world.users[trader].address;
    const shares = @max(pool.shares.balance(user) / 10, 1);
    const data = try calldata.call(
        b.arena,
        "removeLiquidity(address,address,uint256,uint256,uint256,address,uint256)",
        &.{ word(pool.token.address()), word(market.weth.address()), shares, 1, 1, word(user), deadline(b) },
    );
    try b.send("v2 remove liquidity", trader, market.router.address, .{ .gas = 400_000, .data = data });
    try pool.shares.moveFrom(market.router.address, user, pool.address(), shares);
    try market.redeem(pool, b.block, user);
}
