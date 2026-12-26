//! Ether transfers, ERC-20 transfers and calls, WETH deposits and withdrawals.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const calldata = @import("calldata.zig");
const Batch = @import("batch.zig").Batch;
const Address = world.Address;
const World = world.World;

/// Ether transfers between externally owned accounts. `conflict` percent of the transactions pay
/// one hot account, which never sends; the others pay accounts that appear once per batch, one in
/// ten of them new.
pub const Ether = struct {
    chain: u32,

    pub fn init(w: *World) !*Ether {
        const self = try w.arena.create(Ether);
        self.* = .{ .chain = @max(w.options.chain, 1) };
        return self;
    }

    /// Every sender sends eight transactions in a row.
    pub fn initChain(w: *World) !*Ether {
        const self = try init(w);
        if (w.options.chain == 0) self.chain = 8;
        return self;
    }

    pub fn emit(self: *Ether, b: *Batch) !void {
        const from = b.world.turn();
        for (0..@min(self.chain, b.room())) |_| try pay(b, "ether transfer", from, b.world.options.conflict);
    }

    pub fn pay(b: *Batch, label: []const u8, from: u32, conflict: u32) !void {
        const w = b.world;
        const to = if (w.chance(conflict)) w.users[0].address else recipient(w, 10);
        try b.send(label, from, to, .{ .value = 1 + w.below(10_000_000_000_000_000) });
    }
};

/// A user in turn, or an address without state for `fresh` percent of the calls.
pub fn recipient(w: *World, fresh: u32) Address {
    return if (w.chance(fresh)) w.fresh() else w.users[w.turn()].address;
}

/// Transfers of one ERC-20 token (Token.sol). `conflict` percent of the transactions pay one hot
/// holder; the others pay holders that appear once per batch, one in five of them new.
pub const Erc20 = struct {
    token: tokens.Token,

    pub fn init(w: *World) !*Erc20 {
        const self = try w.arena.create(Erc20);
        self.* = .{ .token = try tokens.token(w, 0, w.users[1].address) };
        try fund(w, self.token, world.ether * 1000);
        return self;
    }

    pub fn emit(self: *Erc20, b: *Batch) !void {
        const w = b.world;
        const from = w.turn();
        const to = if (w.chance(w.options.conflict)) w.users[0].address else recipient(w, 20);
        try transfer(b, "erc20 transfer", self.token, from, to, 1 + w.below(1 << 60));
    }
};

/// Gives every user the same balance.
pub fn fund(w: *World, token: tokens.Token, value: u256) !void {
    try token.contract.storage.ensureTotalCapacity(w.arena, 2 * w.users.len);
    for (w.users) |user| try token.mint(user.address, value);
}

pub fn transfer(b: *Batch, label: []const u8, token: tokens.Token, from: u32, to: Address, value: u256) !void {
    const data = try tokens.transferData(b.arena, to, value);
    try b.send(label, from, token.address(), .{ .gas = 100_000, .data = data });
    try token.move(b.world.users[from].address, to, value);
}

/// Everything holders do with one token: 70 % transfer, 14 % approve, 14 % transferFrom, 1 % mint
/// and 1 % burn. Mints and burns write the total supply and so depend on each other.
pub const Erc20Mix = struct {
    token: tokens.Token,

    pub fn init(w: *World) !*Erc20Mix {
        const self = try w.arena.create(Erc20Mix);
        self.* = .{ .token = try tokens.token(w, 0, w.users[1].address) };
        try fund(w, self.token, world.ether * 1000);
        // Every user lets the user after it spend tokens; every other allowance is limited.
        for (World.reserved..w.users.len) |i| {
            const next = w.users[w.after(@intCast(i))].address;
            const allowance = if (i % 2 == 0) tokens.max else world.ether * 100;
            try self.token.approve(w.users[i].address, next, allowance);
        }
        return self;
    }

    pub fn emit(self: *Erc20Mix, b: *Batch) !void {
        const w = b.world;
        const value = 1 + w.below(1 << 60);
        switch (w.below(100)) {
            0...69 => {
                const from = w.turn();
                try transfer(b, "erc20 transfer", self.token, from, recipient(w, 20), value);
            },
            70...83 => try self.approve(b, value),
            84...97 => try self.transferFrom(b, value),
            98 => try self.mint(b, value),
            else => try self.burn(b, value),
        }
    }

    fn approve(self: *Erc20Mix, b: *Batch, value: u256) !void {
        const holder = b.world.turn();
        const spender = world.named("spender", @intCast(b.world.below(16)));
        const data = try tokens.approveData(b.arena, spender, value);
        try b.send("erc20 approve", holder, self.token.address(), .{ .gas = 80_000, .data = data });
        try self.token.approve(b.world.users[holder].address, spender, value);
    }

    fn transferFrom(self: *Erc20Mix, b: *Batch, value: u256) !void {
        const w = b.world;
        const holder = w.turn();
        if (w.after(holder) == World.reserved) return self.approve(b, value);
        const spender = w.turn();
        const from = w.users[holder].address;
        const to = recipient(w, 20);
        const data = try tokens.transferFromData(b.arena, from, to, value);
        try b.send("erc20 transferFrom", spender, self.token.address(), .{ .gas = 120_000, .data = data });
        try self.token.moveFrom(w.users[spender].address, from, to, value);
    }

    fn mint(self: *Erc20Mix, b: *Batch, value: u256) !void {
        const to = recipient(b.world, 20);
        const data = try calldata.call(b.arena, "mint(address,uint256)", &.{ world.word(to), value });
        try b.send("erc20 mint", 1, self.token.address(), .{ .gas = 100_000, .data = data });
        try self.token.mint(to, value);
    }

    fn burn(self: *Erc20Mix, b: *Batch, value: u256) !void {
        const from = b.world.turn();
        const data = try calldata.call(b.arena, "burn(uint256)", &.{value});
        try b.send("erc20 burn", from, self.token.address(), .{ .gas = 80_000, .data = data });
        try self.token.burn(b.world.users[from].address, value);
    }
};

/// Mainnet WETH9: half deposits, half withdrawals. Both change the ether balance of the contract.
/// Deposits commute (rule 10 of DESIGN.md), withdrawals form one chain.
pub const Weth = struct {
    token: tokens.Token,

    pub fn init(w: *World) !*Weth {
        const self = try w.arena.create(Weth);
        self.* = .{ .token = try tokens.weth(w) };
        for (w.users) |user| try tokens.wrap(self.token, user.address, world.ether * 10);
        return self;
    }

    pub fn emit(self: *Weth, b: *Batch) !void {
        const value = 1 + b.world.below(10_000_000_000_000_000);
        const user = b.world.turn();
        if (b.world.chance(50)) try deposit(b, self.token, user, value) else try withdraw(b, self.token, user, value);
    }
};

pub fn deposit(b: *Batch, weth: tokens.Token, user: u32, value: u256) !void {
    const data = try calldata.call(b.arena, "deposit()", &.{});
    try b.send("weth deposit", user, weth.address(), .{ .gas = 60_000, .value = value, .data = data });
    try tokens.wrap(weth, b.world.users[user].address, value);
}

pub fn withdraw(b: *Batch, weth: tokens.Token, user: u32, value: u256) !void {
    const data = try calldata.call(b.arena, "withdraw(uint256)", &.{value});
    try b.send("weth withdraw", user, weth.address(), .{ .gas = 60_000, .data = data });
    try weth.burn(b.world.users[user].address, value);
    weth.contract.pay(value);
}
