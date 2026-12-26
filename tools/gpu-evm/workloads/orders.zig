//! OrderBook.sol: storage-heavy trading. The model repeats the contract on the modeled storage.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const code = @import("code.zig");
const calldata = @import("calldata.zig");
const Batch = @import("batch.zig").Batch;
const World = world.World;
const word = world.word;

const bid_price = 99;
const ask_price = 101;

const Order = struct { market: u32, bid: bool, index: u64, owner: u32 };

/// Half of the transactions place an order, 40 % take from the other side of the book and 10 %
/// cancel. Traders of one market meet at one price level per side, so all transactions of a market
/// conflict. The default is one market for every four transactions of a batch; `conflict` percent
/// of the transactions go to market 0.
pub const Orders = struct {
    book: *world.Contract,
    markets: u32,
    open: std.ArrayList(Order) = .empty,

    pub fn init(w: *World) !*Orders {
        const self = try w.arena.create(Orders);
        self.* = .{
            .book = try w.deploy(world.named("OrderBook", 0), try tokens.shared(w, code.local(.OrderBook))),
            .markets = if (w.options.pools == 0) @max(w.options.txs / 4, 1) else w.options.pools,
        };
        for (w.users, 0..) |user, i| {
            const market = i % self.markets;
            try self.deposit(user.address, market);
            if (w.options.conflict > 0 and market != 0) try self.deposit(user.address, 0);
        }
        return self;
    }

    fn deposit(self: *Orders, trader: world.Address, market: u256) !void {
        try self.book.set(balanceSlot(trader, 2 * market), world.ether * 1_000_000);
        try self.book.set(balanceSlot(trader, 2 * market + 1), world.ether * 100_000_000);
    }

    fn balanceSlot(trader: world.Address, asset: u256) u256 {
        return world.mapped2(0, word(trader), asset);
    }

    pub fn emit(self: *Orders, b: *Batch) !void {
        const w = b.world;
        const pick = w.below(10);
        if (pick == 0 and try self.cancel(b)) return;
        const trader = w.turn();
        const market: u32 = if (w.chance(w.options.conflict)) 0 else trader % self.markets;
        const bid = w.chance(50);
        const amount = world.ether + w.below(1 << 62);
        if (pick >= 6 and try self.take(b, trader, market, bid, amount)) return;
        try self.place(b, trader, market, bid, amount);
    }

    fn levelKey(market: u256, bid: bool) u256 {
        return calldata.hash(3, .{ market, @intFromBool(bid), if (bid) bid_price else ask_price });
    }

    fn place(self: *Orders, b: *Batch, trader: u32, market: u32, bid: bool, amount: u256) !void {
        const price: u256 = if (bid) bid_price else ask_price;
        const words = [_]u256{ market, @intFromBool(bid), price, amount };
        const data = try calldata.call(b.arena, "place(uint256,bool,uint64,uint96)", &words);
        try b.send("place order", trader, self.book.address, .{ .gas = 200_000, .data = data });
        const owner = b.world.users[trader].address;
        const asset = 2 * @as(u256, market) + @intFromBool(bid);
        try self.book.sub(balanceSlot(owner, asset), if (bid) amount * price else amount);
        const key = levelKey(market, bid);
        const level = world.mapped(1, key);
        const index: u64 = @truncate(self.book.get(level) >> 64);
        try self.book.set(world.mapped(world.mapped(2, key), index), word(owner) | amount << 160);
        try self.book.add(level, 1 << 64 | amount << 128);
        try self.open.append(b.world.arena, .{ .market = market, .bid = bid, .index = index, .owner = trader });
    }

    /// False when there is nothing to take.
    fn take(self: *Orders, b: *Batch, trader: u32, market: u32, bid: bool, amount: u256) !bool {
        const key = levelKey(market, !bid);
        const level = world.mapped(1, key);
        const before = self.book.get(level);
        if (before >> 128 == 0) return false;
        const price: u256 = if (bid) ask_price else bid_price;
        const words = [_]u256{ market, @intFromBool(bid), price, amount };
        const data = try calldata.call(b.arena, "take(uint256,bool,uint64,uint96)", &words);
        try b.send("take order", trader, self.book.address, .{ .gas = 1_000_000, .data = data });
        const queue = world.mapped(2, key);
        const paid = 2 * @as(u256, market) + @intFromBool(bid);
        var head: u64 = @truncate(before);
        const tail: u64 = @truncate(before >> 64);
        var filled: u256 = 0;
        while (filled < amount and head < tail) {
            const slot = world.mapped(queue, head);
            const order = self.book.get(slot);
            const part = @min(amount - filled, order >> 160);
            if (part == order >> 160) {
                try self.book.set(slot, 0);
                head += 1;
            } else {
                try self.book.sub(slot, part << 160);
            }
            const maker = world.addressOf(order);
            if (part > 0) try self.book.add(balanceSlot(maker, paid), if (bid) part * price else part);
            filled += part;
        }
        try self.book.set(level, ((before >> 128) - filled) << 128 | @as(u256, tail) << 64 | head);
        const taker = b.world.users[trader].address;
        try self.book.sub(balanceSlot(taker, paid), if (bid) filled * price else filled);
        try self.book.add(balanceSlot(taker, paid ^ 1), if (bid) filled else filled * price);
        try self.book.add(world.mapped(3, market), filled);
        return true;
    }

    /// Cancels a random order that is still open. False when it finds none quickly.
    fn cancel(self: *Orders, b: *Batch) !bool {
        for (0..4) |_| {
            if (self.open.items.len == 0) return false;
            const order = self.open.swapRemove(@intCast(b.world.below(self.open.items.len)));
            const key = levelKey(order.market, order.bid);
            const slot = world.mapped(world.mapped(2, key), order.index);
            const amount = self.book.peek(slot) >> 160;
            if (amount == 0) continue;
            const price: u256 = if (order.bid) bid_price else ask_price;
            const words = [_]u256{ order.market, @intFromBool(order.bid), price, order.index };
            const data = try calldata.call(b.arena, "cancel(uint256,bool,uint64,uint256)", &words);
            try b.send("cancel order", order.owner, self.book.address, .{ .gas = 100_000, .data = data });
            const owner = b.world.users[order.owner].address;
            try self.book.set(slot, word(owner));
            try self.book.sub(world.mapped(1, key), amount << 128);
            const asset = 2 * @as(u256, order.market) + @intFromBool(order.bid);
            try self.book.add(balanceSlot(owner, asset), if (order.bid) amount * price else amount);
            return true;
        }
        return false;
    }
};
