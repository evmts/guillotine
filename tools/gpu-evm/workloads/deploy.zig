//! Contract creation: creation transactions, CREATE, CREATE2 and minimal proxies.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const code = @import("code.zig");
const calldata = @import("calldata.zig");
const Batch = @import("batch.zig").Batch;
const Address = world.Address;
const World = world.World;
const word = world.word;

/// 40 % creation transactions for a small vault, 5 % for a complete ERC-20 token, 25 % CREATE2 and
/// 10 % three CREATEs through a factory, 20 % minimal proxies. A factory's nonce changes with each
/// deployment, so all deployments through one factory conflict. The default is one factory for
/// every four transactions of a batch; `conflict` percent of the transactions use factory 0.
pub const Creation = struct {
    factories: []*world.Contract,
    vault_init: []const u8,
    vault_code: []const u8,
    token_init: []const u8,
    template: Address,

    pub fn init(w: *World) !*Creation {
        const self = try w.arena.create(Creation);
        const wanted = if (w.options.pools == 0) @max(w.options.txs / 4, 1) else w.options.pools;
        self.* = .{
            .factories = try w.arena.alloc(*world.Contract, wanted),
            .vault_init = try tokens.shared(w, code.local(.@"Vault.init")),
            .vault_code = try tokens.shared(w, code.local(.Vault)),
            .token_init = try tokens.shared(w, code.local(.@"Token.init")),
            .template = world.named("Vault", 0),
        };
        _ = try w.deploy(self.template, self.vault_code);
        for (self.factories, 0..) |*factory, i| {
            factory.* = try w.deploy(world.named("Factory", i), try tokens.shared(w, code.local(.Factory)));
        }
        return self;
    }

    pub fn emit(self: *Creation, b: *Batch) !void {
        const w = b.world;
        const user = w.turn();
        const factory = self.factories[if (w.chance(w.options.conflict)) 0 else user % self.factories.len];
        switch (w.below(100)) {
            0...39 => try self.vault(b, user),
            40...44 => try self.token(b, user),
            45...69 => try self.deploy(b, factory, user),
            70...79 => try self.deployMany(b, factory, user, 3),
            else => try self.clone(b, factory, user),
        }
    }

    fn vault(self: *Creation, b: *Batch, user: u32) !void {
        const sender = b.world.users[user];
        const amount = 1 + b.world.below(1 << 60);
        const value = b.world.below(1 << 40);
        const data = try calldata.create(b.arena, self.vault_init, &.{ word(sender.address), amount });
        try b.send("create vault", user, null, .{ .gas = 300_000, .data = data, .value = value });
        const made = try self.record(b.world, world.created(sender.address, sender.nonce), sender.address, amount);
        made.balance = value;
    }

    fn token(self: *Creation, b: *Batch, user: u32) !void {
        const sender = b.world.users[user];
        try b.send("create token", user, null, .{ .gas = 900_000, .data = self.token_init });
        const address = world.created(sender.address, sender.nonce);
        _ = try b.world.deploy(address, try tokens.shared(b.world, code.local(.Token)));
    }

    fn deploy(self: *Creation, b: *Batch, factory: *world.Contract, user: u32) !void {
        const sender = b.world.users[user].address;
        const salt = b.world.prng.random().int(u256);
        const amount = 1 + b.world.below(1 << 60);
        const data = try calldata.call(b.arena, "deploy(bytes32,uint256)", &.{ salt, amount });
        try b.send("factory create2", user, factory.address, .{ .gas = 400_000, .data = data });
        const init_code = try calldata.create(b.arena, self.vault_init, &.{ word(sender), amount });
        const unique = world.keccakPair(word(sender), salt);
        const address = world.create2(factory.address, unique, world.keccak(init_code));
        _ = try self.record(b.world, address, sender, amount);
        try tally(factory, sender, 1);
    }

    fn deployMany(self: *Creation, b: *Batch, factory: *world.Contract, user: u32, n: u64) !void {
        const sender = b.world.users[user].address;
        const amount = 1 + b.world.below(1 << 60);
        const data = try calldata.call(b.arena, "deployMany(uint256,uint256)", &.{ n, amount });
        try b.send("factory create", user, factory.address, .{ .gas = 900_000, .data = data });
        for (0..n) |i| {
            const address = world.created(factory.address, factory.nonce + i);
            _ = try self.record(b.world, address, sender, amount + i);
        }
        try tally(factory, sender, n);
    }

    fn clone(self: *Creation, b: *Batch, factory: *world.Contract, user: u32) !void {
        const sender = b.world.users[user].address;
        const salt = b.world.prng.random().int(u256);
        const words = [_]u256{ word(self.template), salt };
        const data = try calldata.call(b.arena, "clone(address,bytes32)", &words);
        try b.send("factory clone", user, factory.address, .{ .gas = 200_000, .data = data });
        const proxy = try b.world.arena.create([45]u8);
        _ = try std.fmt.hexToBytes(proxy[0..10], "363d3d373d3d3d363d73");
        proxy[10..30].* = self.template;
        _ = try std.fmt.hexToBytes(proxy[30..45], "5af43d82803e903d91602b57fd5bf3");
        var init_code: [55]u8 = undefined;
        _ = try std.fmt.hexToBytes(init_code[0..10], "3d602d80600a3d3981f3");
        init_code[10..55].* = proxy.*;
        const unique = world.keccakPair(word(sender), salt);
        _ = try b.world.deploy(world.create2(factory.address, unique, world.keccak(&init_code)), proxy);
        try tally(factory, sender, 1);
    }

    fn record(self: *Creation, w: *World, address: Address, owner: Address, amount: u256) !*world.Contract {
        const made = try w.deploy(address, self.vault_code);
        try made.set(0, word(owner));
        try made.set(1, amount);
        return made;
    }

    fn tally(factory: *world.Contract, sender: Address, n: u64) !void {
        factory.createdMore(n);
        try factory.add(world.mapped(0, word(sender)), n);
    }
};
