//! Compares a post-state with what the generator knows without executing any bytecode.
const std = @import("std");
const types = @import("../types.zig");
const world = @import("world.zig");

pub const What = enum { account_missing, nonce, balance, code, slot, slot_count, ether_total, receipt_class };

/// The first difference between the post-state and the model.
pub const Mismatch = struct {
    what: What,
    address: types.Address = @splat(0),
    /// Slot key, or the index of the transaction for `receipt_class`.
    key: u256 = 0,
    want: u256 = 0,
    got: u256 = 0,

    pub fn format(self: Mismatch, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{t} of 0x{x} key 0x{x}: want 0x{x}, got 0x{x}", .{
            self.what, &self.address, self.key, self.want, self.got,
        });
    }
};

/// Receipt classes that differ from what the generator announced.
pub fn classes(expect: []const types.Class, receipts: []const types.Receipt) ?Mismatch {
    if (expect.len != receipts.len) {
        const first = @min(expect.len, receipts.len);
        return .{ .what = .receipt_class, .key = first, .want = expect.len, .got = receipts.len };
    }
    for (expect, receipts, 0..) |want, receipt, i| {
        if (receipt.status.class() != want) {
            return .{ .what = .receipt_class, .key = i, .want = @backingInt(want), .got = @backingInt(receipt.status) };
        }
    }
    return null;
}

/// Ether that a batch burns: base fee times gas, for every transaction that was included.
pub fn burned(block: types.Block, receipts: []const types.Receipt) u256 {
    var gas: u256 = 0;
    for (receipts) |receipt| gas += receipt.gas_used;
    return gas * block.base_fee;
}

pub fn etherTotal(accounts: []const types.Account) u256 {
    var sum: u256 = 0;
    for (accounts) |account| sum += account.balance;
    return sum;
}

/// Checks the nonce of every user and every contract of the model. `accounts` is the dump of an
/// engine: sorted storage without zero slots.
pub fn state(gpa: std.mem.Allocator, w: *const world.World, accounts: []const types.Account) !?Mismatch {
    var index: std.array_hash_map.Auto(types.Address, u32) = .empty;
    defer index.deinit(gpa);
    try index.ensureTotalCapacity(gpa, accounts.len);
    for (accounts, 0..) |account, i| index.putAssumeCapacity(account.address, @intCast(i));
    for (w.users) |user| {
        const at = index.get(user.address) orelse return .{ .what = .account_missing, .address = user.address };
        const got = accounts[at].nonce;
        if (got != user.nonce) return .{ .what = .nonce, .address = user.address, .want = user.nonce, .got = got };
    }
    for (w.contracts.values()) |contract| {
        const at = index.get(contract.address) orelse {
            return .{ .what = .account_missing, .address = contract.address };
        };
        if (compare(contract, accounts[at])) |found| return found;
    }
    return null;
}

fn compare(contract: *const world.Contract, account: types.Account) ?Mismatch {
    const address = contract.address;
    if (account.nonce != contract.nonce) {
        return .{ .what = .nonce, .address = address, .want = contract.nonce, .got = account.nonce };
    }
    if (account.balance != contract.balance) {
        return .{ .what = .balance, .address = address, .want = contract.balance, .got = account.balance };
    }
    if (!std.mem.eql(u8, account.code, contract.code)) {
        return .{ .what = .code, .address = address, .want = contract.code.len, .got = account.code.len };
    }
    if (!contract.modeled) return null;
    var live: usize = 0;
    for (contract.storage.values()) |value| live += @intFromBool(value != 0);
    for (account.storage) |slot| {
        const want = contract.get(slot.key);
        if (want != slot.value) {
            return .{ .what = .slot, .address = address, .key = slot.key, .want = want, .got = slot.value };
        }
    }
    if (live != account.storage.len) {
        return .{ .what = .slot_count, .address = address, .want = live, .got = account.storage.len };
    }
    return null;
}
