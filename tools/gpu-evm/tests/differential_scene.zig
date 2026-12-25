//! Small worlds for directed tests: users that send, actor contracts that run a script from calldata,
//! and the transactions of one or more batches.
const std = @import("std");
const gpu = @import("gpu");
const types = gpu.types;
const fuzz = gpu.fuzz;

const Allocator = std.mem.Allocator;
pub const Command = fuzz.actor.Command;
pub const Address = types.Address;

/// What a user owns unless a test says otherwise.
pub const rich: u256 = 1 << 80;
pub const coinbase = address(0xc0, 1);
/// An account that nobody else uses and that does not exist.
pub const sink = address(0x5e, 1);
/// Holds an EIP-7702 delegation to `sink`.
pub const delegated = address(0xde, 1);

fn address(tag: u8, n: u16) Address {
    var out: Address = @splat(tag);
    std.mem.writeInt(u16, out[18..20], n, .big);
    return out;
}

pub fn user(n: u16) Address {
    return address(0xaa, n);
}

pub fn actor(n: u16) Address {
    return address(0xcc, n);
}

/// Collects accounts and transactions. Everything lives in the arena.
pub const Scene = struct {
    arena: Allocator,
    fork: types.Fork,
    block: types.Block = .{ .coinbase = coinbase, .base_fee = 7, .number = 100, .timestamp = 1000 },
    accounts: std.ArrayList(types.Account) = .empty,
    txs: std.ArrayList(types.Transaction) = .empty,
    batches: std.ArrayList([]const types.Transaction) = .empty,
    /// Gas of a contract call, and the prices of all transactions that follow.
    gas: u64 = 1_000_000,
    max_fee: u256 = 10,

    pub fn add(self: *Scene, account: types.Account) !void {
        try self.accounts.append(self.arena, account);
    }

    /// Users 0..count with the same balance.
    pub fn users(self: *Scene, count: u16, balance: u256) !void {
        for (0..count) |n| try self.add(.{ .address = user(@intCast(n)), .balance = balance });
    }

    pub fn contract(self: *Scene, n: u16, balance: u256, storage: []const types.Slot) !void {
        try self.add(.{
            .address = actor(n),
            .nonce = 1,
            .balance = balance,
            .code = try fuzz.actor.code(self.arena),
            .storage = try self.arena.dupe(types.Slot, storage),
        });
    }

    /// Nonce of the next transaction of `from`: the one of the account plus the transactions so far.
    fn nonce(self: *const Scene, from: Address) u64 {
        var n: u64 = 0;
        for (self.accounts.items) |*account| {
            if (std.mem.eql(u8, &account.address, &from)) n = account.nonce;
        }
        for (self.batches.items) |batch| n += sent(batch, from);
        return n + sent(self.txs.items, from);
    }

    fn sent(txs: []const types.Transaction, from: Address) u64 {
        var n: u64 = 0;
        for (txs) |*tx| n += @intFromBool(std.mem.eql(u8, &tx.from, &from));
        return n;
    }

    /// Adds a transaction with the next nonce of its sender.
    pub fn send(self: *Scene, tx: types.Transaction) !*types.Transaction {
        var copy = tx;
        copy.nonce = self.nonce(tx.from);
        copy.max_fee = self.max_fee;
        try self.txs.append(self.arena, copy);
        return &self.txs.items[self.txs.items.len - 1];
    }

    /// A plain payment.
    pub fn pay(self: *Scene, from: u16, to: Address, value: u256) !void {
        _ = try self.send(.{ .from = user(from), .to = to, .gas_limit = 21_000, .value = value });
    }

    /// A call of actor `to` that runs `script`.
    pub fn call(self: *Scene, from: u16, to: u16, value: u256, script: []const Command) !void {
        const data = try fuzz.actor.encode(self.arena, script);
        const gas = self.gas;
        _ = try self.send(.{ .from = user(from), .to = actor(to), .gas_limit = gas, .value = value, .data = data });
    }

    /// Copies commands whose slice would otherwise point to a temporary.
    pub fn list(self: *Scene, script: []const Command) ![]const Command {
        return self.arena.dupe(Command, script);
    }

    /// Ends the batch. The next transactions run on the state that it leaves.
    pub fn cut(self: *Scene) !void {
        try self.batches.append(self.arena, self.txs.items);
        self.txs = .empty;
    }

    pub fn plan(self: *Scene) !fuzz.case.Plan {
        if (self.txs.items.len > 0) try self.cut();
        return .{
            .fork = self.fork,
            .block = self.block,
            .accounts = self.accounts.items,
            .batches = self.batches.items,
        };
    }
};

/// What the engine must report about the only batch of a case.
pub const Want = enum {
    any,
    /// One round without a conflict.
    parallel,
    /// The first round finds a conflict.
    conflict,
    /// The batch is refused although every transaction before the refused one runs.
    refused,
};

pub const Case = struct {
    name: []const u8,
    want: Want = .any,
    build: *const fn (*Scene) anyerror!void,
};
