//! Staking.sol: reward pools after the Synthetix design.
const std = @import("std");
const types = @import("../types.zig");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const code = @import("code.zig");
const calldata = @import("calldata.zig");
const Batch = @import("batch.zig").Batch;
const World = world.World;
const word = world.word;

const Slot = struct {
    const status = 0;
    const staking_token = 1;
    const rewards_token = 2;
    const finish = 3;
    const rate = 4;
    const updated = 5;
    const per_token = 6;
    const paid = 7;
    const rewards = 8;
    const supply = 9;
    const stakes = 10;
};

/// 40 % stake, 30 % withdraw and 30 % claim. Every action updates the accumulator of its pool, so
/// all transactions of one pool depend on each other. The default is one pool for every eight
/// transactions of a batch; `conflict` percent of the transactions go to pool 0.
pub const Staking = struct {
    pools: []*world.Contract,
    stake_token: tokens.Token,
    reward_token: tokens.Token,

    pub fn init(w: *World) !*Staking {
        const self = try w.arena.create(Staking);
        const count = if (w.options.pools == 0) @max(w.options.txs / 8, 1) else w.options.pools;
        self.* = .{
            .pools = try w.arena.alloc(*world.Contract, count),
            .stake_token = try tokens.token(w, 1, w.users[1].address),
            .reward_token = try tokens.token(w, 2, w.users[1].address),
        };
        for (self.pools, 0..) |*slot, i| {
            const pool = try w.deploy(world.named("Staking", i), try tokens.shared(w, code.local(.Staking)));
            try pool.set(Slot.status, 1);
            try pool.set(Slot.staking_token, word(self.stake_token.address()));
            try pool.set(Slot.rewards_token, word(self.reward_token.address()));
            try pool.set(Slot.finish, w.block.timestamp + 30 * 24 * 3600);
            try pool.set(Slot.rate, world.ether / 100 + w.below(1 << 50));
            try pool.set(Slot.updated, w.block.timestamp - 12 * (1 + w.below(300)));
            try pool.set(Slot.per_token, w.below(1 << 60));
            try self.reward_token.mint(pool.address, world.ether * 100_000_000);
            slot.* = pool;
        }
        for (w.users, 0..) |user, i| {
            try self.join(self.pools[i % count], user.address, world.ether * 10);
            if (w.options.conflict > 0 and i % count != 0) try self.join(self.pools[0], user.address, world.ether);
        }
        return self;
    }

    fn join(self: *Staking, pool: *world.Contract, user: world.Address, amount: u256) !void {
        try self.stake_token.mint(user, world.ether * 1000);
        try self.stake_token.approve(user, pool.address, tokens.max);
        try self.stake_token.mint(pool.address, amount);
        try pool.set(world.mapped(Slot.stakes, word(user)), amount);
        try pool.add(Slot.supply, amount);
        try pool.set(world.mapped(Slot.paid, word(user)), pool.get(Slot.per_token));
    }

    pub fn emit(self: *Staking, b: *Batch) !void {
        const w = b.world;
        const user = w.turn();
        const pool = self.pools[if (w.chance(w.options.conflict)) 0 else user % self.pools.len];
        const amount = 1 + w.below(1 << 56);
        switch (w.below(10)) {
            0...3 => try self.stake(b, pool, user, amount),
            4...6 => try self.withdraw(b, pool, user, amount),
            else => try self.claim(b, pool, user),
        }
    }

    fn accrue(pool: *world.Contract, block: types.Block, user: world.Address) !u256 {
        const now = @min(block.timestamp, pool.get(Slot.finish));
        const supply = pool.get(Slot.supply);
        if (supply != 0) {
            const grown = (now - pool.get(Slot.updated)) * pool.get(Slot.rate) * world.ether / supply;
            try pool.add(Slot.per_token, grown);
        }
        try pool.set(Slot.updated, now);
        const per_token = pool.get(Slot.per_token);
        const paid = world.mapped(Slot.paid, word(user));
        const stake_of = pool.get(world.mapped(Slot.stakes, word(user)));
        const rewards = world.mapped(Slot.rewards, word(user));
        try pool.add(rewards, stake_of * (per_token - pool.get(paid)) / world.ether);
        try pool.set(paid, per_token);
        return rewards;
    }

    fn stake(self: *Staking, b: *Batch, pool: *world.Contract, user: u32, amount: u256) !void {
        const data = try calldata.call(b.arena, "stake(uint256)", &.{amount});
        try b.send("stake", user, pool.address, .{ .gas = 300_000, .data = data });
        const address = b.world.users[user].address;
        _ = try accrue(pool, b.block, address);
        try pool.add(Slot.supply, amount);
        try pool.add(world.mapped(Slot.stakes, word(address)), amount);
        try self.stake_token.moveFrom(pool.address, address, pool.address, amount);
    }

    fn withdraw(self: *Staking, b: *Batch, pool: *world.Contract, user: u32, amount: u256) !void {
        const data = try calldata.call(b.arena, "withdraw(uint256)", &.{amount});
        try b.send("unstake", user, pool.address, .{ .gas = 300_000, .data = data });
        const address = b.world.users[user].address;
        _ = try accrue(pool, b.block, address);
        try pool.sub(Slot.supply, amount);
        try pool.sub(world.mapped(Slot.stakes, word(address)), amount);
        try self.stake_token.move(pool.address, address, amount);
    }

    fn claim(self: *Staking, b: *Batch, pool: *world.Contract, user: u32) !void {
        const data = try calldata.call(b.arena, "getReward()", &.{});
        try b.send("claim reward", user, pool.address, .{ .gas = 300_000, .data = data });
        const address = b.world.users[user].address;
        const slot = try accrue(pool, b.block, address);
        const reward = pool.get(slot);
        if (reward == 0) return;
        try pool.set(slot, 0);
        try self.reward_token.move(pool.address, address, reward);
    }
};
