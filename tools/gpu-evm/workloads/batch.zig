//! One batch of transactions under construction.
const std = @import("std");
const types = @import("../types.zig");
const world = @import("world.zig");
const Trace = @import("shape.zig").Trace;

/// Receipt class that a transaction must have, and the counts that describe a batch.
pub const Class = types.Class;

pub const Send = struct {
    value: u256 = 0,
    data: []const u8 = &.{},
    gas: u64 = 21_000,
    expect: Class = .success,
    access_list: []const types.Access = &.{},
    /// Added to the nonce; anything but zero makes the transaction invalid.
    nonce_error: u64 = 0,
};

pub const Batch = struct {
    /// Owns calldata and access lists of the batch.
    arena: std.mem.Allocator,
    world: *world.World,
    block: types.Block,
    txs: std.ArrayList(types.Transaction) = .empty,
    expect: std.ArrayList(Class) = .empty,
    labels: std.ArrayList([]const u8) = .empty,
    /// What the transactions touch, when the generator was asked for it.
    trace: Trace = .{},

    pub fn len(self: *const Batch) usize {
        return self.txs.items.len;
    }

    /// Transactions that still fit in the batch.
    pub fn room(self: *const Batch) usize {
        return self.world.options.txs -| self.txs.items.len;
    }

    /// Appends a transaction of `user`. `to` is null for a contract creation.
    pub fn send(self: *Batch, label: []const u8, user: u32, to: ?types.Address, args: Send) !void {
        const sender = &self.world.users[user];
        const random = self.world.prng.random();
        const base: u256 = self.block.base_fee;
        const tip: u256 = random.intRangeAtMost(u64, 10_000_000, 2_000_000_000);
        const legacy = random.uintLessThan(u32, 100) < 15 and args.access_list.len == 0;
        try self.txs.append(self.arena, .{
            .kind = if (legacy) .legacy else .dynamic_fee,
            .from = sender.address,
            .to = to,
            .nonce = sender.nonce + args.nonce_error,
            .gas_limit = args.gas,
            .max_fee = if (legacy) base + tip else 2 * base + tip,
            .priority_fee = if (legacy) 0 else tip,
            .value = args.value,
            .data = args.data,
            .access_list = args.access_list,
        });
        try self.expect.append(self.arena, args.expect);
        try self.labels.append(self.arena, label);
        if (args.expect != .invalid) sender.nonce += 1;
    }
};
