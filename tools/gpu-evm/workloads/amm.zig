//! Uniswap V2: pools of one token against WETH, traded through the router. The model computes
//! every reserve, price accumulator and liquidity share, so the check after a run covers the
//! constant-product rule and the fee to the last wei.
const std = @import("std");
const types = @import("../types.zig");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const code = @import("code.zig");
const Address = world.Address;
const World = world.World;
const word = world.word;

pub const factory = world.literal("5c69bee701ef814a2b6a3edd4b1652cb9cc5aa6f");
/// Receives one sixth of the trading fees.
const fee_receiver = world.literal("fee0000000000000000000000000000000000fee");

/// Which bytecode runs. Both have the same interface, storage and call pattern.
pub const Flavor = enum {
    /// UniswapV2Router02 and UniswapV2Pair as deployed on mainnet (Solidity 0.6.6 and 0.5.16).
    mainnet,
    /// Router.sol and Pair.sol, compiled with Solidity 0.8.30.
    solidity,

    fn routerAddress(self: Flavor) Address {
        return switch (self) {
            .mainnet => world.literal("7a250d5630b4cf539739df2c5dacb4c659f2488d"),
            .solidity => world.named("Router", 0),
        };
    }
    fn routerCode(self: Flavor) []const u8 {
        return if (self == .mainnet) code.mainnet(.UniswapV2Router02) else code.local(.Router);
    }
    fn pairCode(self: Flavor) []const u8 {
        return if (self == .mainnet) code.mainnet(.UniswapV2Pair) else code.local(.Pair);
    }
    /// Hash of the creation code, from which the router derives pool addresses.
    fn pairHash(self: Flavor) u256 {
        return switch (self) {
            .mainnet => 0x96e8ac4277198ff8b6f785478aa9a39f403cb768dd02cbee326c3e7da348845f,
            .solidity => code.pair_code_hash,
        };
    }
};

const Slot = struct {
    const supply = 0;
    const balances = 1;
    const allowances = 2;
    const domain = 3;
    const factory = 5;
    const token0 = 6;
    const token1 = 7;
    const reserves = 8;
    const price0 = 9;
    const price1 = 10;
    const k_last = 11;
    const unlocked = 12;
};

pub const Pool = struct {
    /// The pool contract, which is an ERC-20 token of its liquidity shares too.
    shares: tokens.Token,
    /// The traded token; the other side is WETH.
    token: tokens.Token,
    /// True when `token` sorts before WETH.
    first: bool,

    pub fn address(self: Pool) Address {
        return self.shares.address();
    }
};

pub const Amm = struct {
    flavor: Flavor,
    weth: tokens.Token,
    router: *world.Contract,
    pools: []Pool,

    pub fn init(w: *World, flavor: Flavor, weth: tokens.Token, count: usize) !Amm {
        const maker = try w.deploy(factory, try tokens.shared(w, code.local(.PairFactory)));
        try maker.set(0, word(fee_receiver));
        try maker.set(3, count);
        const router = try w.deploy(flavor.routerAddress(), try tokens.shared(w, flavor.routerCode()));
        var self: Amm = .{ .flavor = flavor, .weth = weth, .router = router, .pools = &.{} };
        self.pools = try w.arena.alloc(Pool, count);
        for (self.pools, 0..) |*pool, i| pool.* = try self.create(w, maker, i);
        return self;
    }

    fn create(self: Amm, w: *World, maker: *world.Contract, index: usize) !Pool {
        const token = try tokens.token(w, 1000 + index, w.users[1].address);
        const first = word(token.address()) < word(self.weth.address());
        const low = if (first) token.address() else self.weth.address();
        const high = if (first) self.weth.address() else token.address();
        const salt = world.keccak(&(low ++ high));
        const address = world.create2(factory, salt, self.flavor.pairHash());
        const pair = try w.deploy(address, try tokens.shared(w, self.flavor.pairCode()));
        try maker.set(world.mapped2(2, word(low), word(high)), word(address));
        try maker.set(world.mapped2(2, word(high), word(low)), word(address));
        try maker.set(world.keccak(&std.mem.toBytes(std.mem.nativeToBig(u256, 3))) + index, word(address));
        try pair.set(Slot.domain, world.keccakPair(word(address), 712));
        try pair.set(Slot.factory, word(factory));
        try pair.set(Slot.token0, word(low));
        try pair.set(Slot.token1, word(high));
        try pair.set(Slot.unlocked, 1);
        const shares: tokens.Token = .{
            .contract = pair,
            .layout = .{ .balances = Slot.balances, .allowances = Slot.allowances, .supply = Slot.supply },
        };
        const pool: Pool = .{ .shares = shares, .token = token, .first = first };
        try self.seed(w, pool);
        return pool;
    }

    /// Initial liquidity: 100 to 10,000 ether against a random amount of the token.
    fn seed(self: Amm, w: *World, pool: Pool) !void {
        const ether = (100 + w.below(9900)) * world.ether;
        const units = (1000 + w.below(1 << 40)) * world.ether;
        try tokens.wrap(self.weth, pool.address(), ether);
        try pool.token.mint(pool.address(), units);
        const root = std.math.sqrt(ether * units);
        try pool.shares.mint(@splat(0), 1000);
        try pool.shares.mint(w.users[2].address, root - 1000);
        const pair = pool.shares.contract;
        const age = 12 * (1 + w.below(7200));
        const r0 = if (pool.first) units else ether;
        const r1 = if (pool.first) ether else units;
        try pair.set(Slot.reserves, pack(r0, r1, w.block.timestamp - age));
        try pair.set(Slot.price0, w.below(1 << 62));
        try pair.set(Slot.price1, w.below(1 << 62));
        try pair.set(Slot.k_last, r0 * r1);
    }

    /// Reserves of the token and of WETH.
    pub fn reserves(_: Amm, pool: Pool) struct { token: u256, ether: u256 } {
        const packed_reserves = pool.shares.contract.get(Slot.reserves);
        const r0: u112 = @truncate(packed_reserves);
        const r1: u112 = @truncate(packed_reserves >> 112);
        return if (pool.first) .{ .token = r0, .ether = r1 } else .{ .token = r1, .ether = r0 };
    }

    /// Gives a trader both assets of a pool and lets the router spend them.
    pub fn fund(self: Amm, pool: Pool, trader: Address) !void {
        const now = self.reserves(pool);
        const units = now.token / 20;
        const wrapped = now.ether / 20;
        const router = self.router.address;
        try pool.token.mint(trader, units);
        try pool.token.approve(trader, router, tokens.max);
        try tokens.wrap(self.weth, trader, wrapped);
        try self.weth.approve(trader, router, tokens.max);
    }

    /// Makes the reserves follow the balances of the pool, as `_update` does.
    pub fn update(self: Amm, pool: Pool, block: types.Block) !void {
        const pair = pool.shares.contract;
        const before = pair.get(Slot.reserves);
        const r0: u256 = @as(u112, @truncate(before));
        const r1: u256 = @as(u112, @truncate(before >> 112));
        const elapsed: u32 = @as(u32, @truncate(block.timestamp)) -% @as(u32, @intCast(before >> 224));
        if (elapsed > 0 and r0 != 0 and r1 != 0) {
            try pair.add(Slot.price0, (r1 << 112) / r0 *% elapsed);
            try pair.add(Slot.price1, (r0 << 112) / r1 *% elapsed);
        }
        const units = pool.token.balance(pool.address());
        const ether = self.weth.balance(pool.address());
        const b0 = if (pool.first) units else ether;
        const b1 = if (pool.first) ether else units;
        try pair.set(Slot.reserves, pack(b0, b1, block.timestamp));
    }

    /// One sixth of the growth of sqrt(k) goes to the protocol, as `_mintFee` does.
    fn collect(_: Amm, pool: Pool) !void {
        const pair = pool.shares.contract;
        const now = pair.get(Slot.reserves);
        const root = std.math.sqrt(@as(u256, @as(u112, @truncate(now))) * @as(u112, @truncate(now >> 112)));
        const last = std.math.sqrt(pair.get(Slot.k_last));
        if (last == 0 or root <= last) return;
        const fee = pair.get(Slot.supply) * (root - last) / (root * 5 + last);
        if (fee > 0) try pool.shares.mint(fee_receiver, fee);
    }

    fn remember(_: Amm, pool: Pool) !void {
        const pair = pool.shares.contract;
        const now = pair.get(Slot.reserves);
        try pair.set(Slot.k_last, @as(u256, @as(u112, @truncate(now))) * @as(u112, @truncate(now >> 112)));
    }

    /// Model of `mint`: shares for the assets that were just sent to the pool.
    pub fn issue(self: Amm, pool: Pool, block: types.Block, to: Address, units: u256, ether: u256) !u256 {
        const before = self.reserves(pool);
        try self.collect(pool);
        const supply = pool.shares.contract.get(Slot.supply);
        const amount = @min(units * supply / before.token, ether * supply / before.ether);
        try pool.shares.mint(to, amount);
        try self.update(pool, block);
        try self.remember(pool);
        return amount;
    }

    /// Model of `burn`: assets for the shares that were just sent to the pool.
    pub fn redeem(self: Amm, pool: Pool, block: types.Block, to: Address) !void {
        const own = pool.address();
        const shares = pool.shares.balance(own);
        try self.collect(pool);
        const supply = pool.shares.contract.get(Slot.supply);
        const units = shares * pool.token.balance(own) / supply;
        const ether = shares * self.weth.balance(own) / supply;
        try pool.shares.burn(own, shares);
        try pool.token.move(own, to, units);
        try self.weth.move(own, to, ether);
        try self.update(pool, block);
        try self.remember(pool);
    }
};

/// Output of the constant-product rule after the 0.3 % fee.
pub fn quote(amount: u256, reserve_in: u256, reserve_out: u256) u256 {
    const with_fee = amount * 997;
    return with_fee * reserve_out / (reserve_in * 1000 + with_fee);
}

fn pack(r0: u256, r1: u256, timestamp: u64) u256 {
    return @as(u256, @as(u32, @truncate(timestamp))) << 224 | r1 << 112 | r0;
}

test "the quote keeps the product from falling" {
    const out = quote(1000, 1_000_000, 2_000_000);
    try std.testing.expectEqual(@as(u256, 1992), out);
    try std.testing.expect(1_001_000 * (2_000_000 - out) >= 1_000_000 * 2_000_000);
}
