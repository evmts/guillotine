//! Disperse.sol: one transaction that pays many receivers in ether or in a token.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const code = @import("code.zig");
const calldata = @import("calldata.zig");
const payments = @import("payments.zig");
const Batch = @import("batch.zig").Batch;
const World = world.World;
const word = world.word;

/// Half of the payouts are in ether and half in a token, each to `work` (20) receivers, one in
/// three of them new. The contract's own balance rises and falls back inside each transaction, so
/// payouts of different senders do not conflict.
pub const Payouts = struct {
    contract: *world.Contract,
    token: tokens.Token,
    receivers: u32,

    pub fn init(w: *World) !*Payouts {
        const self = try w.arena.create(Payouts);
        self.* = .{
            .contract = try w.deploy(world.named("Disperse", 0), try tokens.shared(w, code.local(.Disperse))),
            .token = try tokens.token(w, 4, w.users[1].address),
            .receivers = if (w.options.work == 0) 20 else w.options.work,
        };
        try payments.fund(w, self.token, world.ether * 1_000_000);
        for (w.users) |user| try self.token.approve(user.address, self.contract.address, tokens.max);
        return self;
    }

    pub fn emit(self: *Payouts, b: *Batch) !void {
        const user = b.world.turn();
        const n = self.receivers;
        const gas = 100_000 + 50_000 * @as(u64, n);
        if (b.world.chance(50)) {
            const words = try b.arena.alloc(u256, 5 + 2 * n);
            words[0..3].* = .{ word(self.token.address()), 0x60, 0x80 + 32 * n };
            _ = lists(b.world, words[3..], n);
            const data = try calldata.call(b.arena, "disperseToken(address,address[],uint256[])", words);
            try b.send("token payout", user, self.contract.address, .{ .gas = gas, .data = data });
            for (words[4..][0..n], words[5 + n ..][0..n]) |to, value| {
                try self.token.move(b.world.users[user].address, world.addressOf(to), value);
            }
        } else {
            const words = try b.arena.alloc(u256, 4 + 2 * n);
            words[0..2].* = .{ 0x40, 0x60 + 32 * n };
            const total = lists(b.world, words[2..], n);
            const data = try calldata.call(b.arena, "disperseEther(address[],uint256[])", words);
            const args: @import("batch.zig").Send = .{ .gas = gas, .data = data, .value = total };
            try b.send("ether payout", user, self.contract.address, args);
        }
    }

    /// Fills in both arrays and returns the sum of the values.
    fn lists(w: *World, words: []u256, n: usize) u256 {
        words[0] = n;
        words[1 + n] = n;
        var total: u256 = 0;
        for (words[1..][0..n], words[2 + n ..][0..n]) |*to, *value| {
            to.* = word(payments.recipient(w, 33));
            value.* = 1 + w.below(1 << 40);
            total += value.*;
        }
        return total;
    }
};
