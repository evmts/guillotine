//! PORT-4338 experiment: an open C ABI over `WorldChainHost`.
//!
//! `guillotine_worldchain_bridge.zig` runs workload number N of a list that is fixed when
//! the library is compiled. This file runs a scenario the caller supplies: any pre-state,
//! any L1 attributes, any sequence of transactions. It returns every fact a verifier can
//! observe after each transaction: status, gas, return data, logs, all accounts and all
//! storage. `prepare.py` compiles it into the same shared library as the original bridge,
//! so both comparators drive the same engine code.

const std = @import("std");
const chains = @import("chains");
const evm = @import("evm");
const voltaire = @import("voltaire");

const allocator = std.heap.smp_allocator;
const wc = chains.worldchain;
const host_mod = chains.hosts.worldchain;
const executor = evm.layer2.executor;
const Address = voltaire.Address;
const Database = evm.Database;
const EvmProfile = chains.EvmProfile;
const Word = [32]u8;

pub const Slot = extern struct { slot: Word, value: Word };

pub const Acct = extern struct {
    addr: [20]u8,
    nonce: u64,
    balance: Word,
    code_ptr: ?[*]const u8,
    code_len: usize,
    slots_ptr: ?[*]const Slot,
    slots_len: usize,
};

pub const Access = extern struct {
    addr: [20]u8,
    keys_ptr: ?[*]const Word,
    keys_len: usize,
};

pub const Tx = extern struct {
    /// EIP-2718 type: 0, 1, 2 or 0x7E.
    kind: u8,
    is_create: u8,
    sender: [20]u8,
    to: [20]u8,
    gas_limit: u64,
    nonce: u64,
    max_fee: u64,
    max_priority_fee: u64,
    value: Word,
    mint: Word,
    input_ptr: ?[*]const u8,
    input_len: usize,
    envelope_ptr: ?[*]const u8,
    envelope_len: usize,
    access_ptr: ?[*]const Access,
    access_len: usize,
};

pub const Scenario = extern struct {
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    accts_ptr: ?[*]const Acct,
    accts_len: usize,
    txs_ptr: ?[*]const Tx,
    txs_len: usize,
};

fn slice(comptime T: type, ptr: ?[*]const T, len: usize) []const T {
    const p = ptr orelse return &.{};
    return p[0..len];
}

fn int(word: Word) u256 {
    return std.mem.readInt(u256, &word, .big);
}

const Sink = struct {
    list: std.ArrayList(u8) = .empty,

    fn bytes(self: *Sink, b: []const u8) !void {
        try self.list.appendSlice(allocator, b);
    }
    fn num(self: *Sink, comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try self.bytes(&b);
    }
    fn blob(self: *Sink, b: []const u8) !void {
        try self.num(u32, @intCast(b.len));
        try self.bytes(b);
    }
};

fn dumpState(sink: *Sink, db: *Database) !void {
    const count_at = sink.list.items.len;
    try sink.num(u32, 0);
    var n: u32 = 0;
    var accounts = db.accounts.iterator();
    while (accounts.next()) |entry| {
        const account = entry.value_ptr.*;
        try sink.bytes(entry.key_ptr);
        try sink.num(u64, account.nonce);
        try sink.num(u256, account.balance);
        const none = std.mem.allEqual(u8, &account.code_hash, 0);
        try sink.bytes(if (none) &voltaire.EMPTY_CODE_HASH else &account.code_hash);
        n += 1;
    }
    std.mem.writeInt(u32, sink.list.items[count_at..][0..4], n, .big);
    const slots_at = sink.list.items.len;
    try sink.num(u32, 0);
    n = 0;
    var slots = db.storage.iterator();
    while (slots.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        try sink.bytes(&entry.key_ptr.address);
        try sink.num(u256, entry.key_ptr.key);
        try sink.num(u256, entry.value_ptr.*);
        n += 1;
    }
    std.mem.writeInt(u32, sink.list.items[slots_at..][0..4], n, .big);
}

fn seed(db: *Database, sc: *const Scenario) !void {
    for (slice(Acct, sc.accts_ptr, sc.accts_len)) |acct| {
        const code = slice(u8, acct.code_ptr, acct.code_len);
        const hash = if (code.len == 0) voltaire.EMPTY_CODE_HASH else try db.set_code(code);
        try db.set_account(acct.addr, .{
            .balance = int(acct.balance),
            .nonce = acct.nonce,
            .code_hash = hash,
            .storage_root = @splat(0),
        });
        for (slice(Slot, acct.slots_ptr, acct.slots_len)) |s| try db.set_storage(acct.addr, int(s.slot), int(s.value));
    }
}

/// Decode the scenario's transactions into `arena`.
fn decode(arena: std.mem.Allocator, sc: *const Scenario) ![]host_mod.Transaction {
    const raw = slice(Tx, sc.txs_ptr, sc.txs_len);
    const txs = try arena.alloc(host_mod.Transaction, raw.len);
    for (raw, txs) |r, *tx| {
        const access = slice(Access, r.access_ptr, r.access_len);
        const list = try arena.alloc(executor.AccessListEntry, access.len);
        for (access, list) |a, *entry| {
            const keys = try arena.alloc(u256, a.keys_len);
            for (slice(Word, a.keys_ptr, a.keys_len), keys) |k, *key| key.* = int(k);
            entry.* = .{ .address = .{ .bytes = a.addr }, .storage_keys = keys };
        }
        tx.* = .{
            .sender = .{ .bytes = r.sender },
            .envelope = slice(u8, r.envelope_ptr, r.envelope_len),
            .gas_limit = r.gas_limit,
            .fee = if (r.kind == 2)
                .{ .dynamic = .{ .max_fee_per_gas = r.max_fee, .max_priority_fee_per_gas = r.max_priority_fee } }
            else
                .{ .legacy = r.max_fee },
            .base_fee = sc.base_fee,
            .value = int(r.value),
            .nonce = r.nonce,
            .to = if (r.is_create != 0) null else .{ .bytes = r.to },
            .is_call = r.is_create == 0,
            .input = slice(u8, r.input_ptr, r.input_len),
            .access_list = list,
        };
        if (r.kind == 0x7E) {
            tx.fee = .{ .legacy = 0 };
            tx.deposit = host_mod.DepositParts.deposit(@as([32]u8, @splat(0x11)), @intCast(int(r.mint)), false);
        }
    }
    return txs;
}

fn Session(comptime profile: EvmProfile) type {
    return struct {
        const Self = @This();
        const Host = chains.WorldChainHost(.mainnet, .JOVIAN, profile);

        arena: std.heap.ArenaAllocator,
        db: Database,
        host: Host,
        txs: []host_mod.Transaction,

        fn create(sc: *const Scenario) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.arena = .init(allocator);
            errdefer self.arena.deinit();
            self.txs = try decode(self.arena.allocator(), sc);
            self.db = Database.init(allocator);
            errdefer self.db.deinit();
            try seed(&self.db, sc);
            self.host = try Host.init(allocator, &self.db, .{
                .chain_id = 480,
                .number = sc.number,
                .timestamp = sc.timestamp,
                .gas_limit = sc.gas_limit,
                .coinbase = wc.system_contracts.SEQUENCER_FEE_VAULT,
                .base_fee = sc.base_fee,
            });
            return self;
        }

        fn destroy(self: *Self) void {
            self.host.deinit();
            self.db.deinit();
            self.arena.deinit();
            allocator.destroy(self);
        }

        fn observe(self: *Self, sink: *Sink) !void {
            for (self.txs) |tx| {
                if (self.host.execute(tx)) |ok| {
                    var receipt = ok;
                    defer receipt.deinit(allocator);
                    try sink.num(u8, @backingInt(receipt.outcome));
                    try sink.num(u64, receipt.gas_used);
                    try sink.blob(receipt.output);
                    const logs = if (receipt.success) self.host.vm.logs.items.len else 0;
                    try sink.num(u32, @intCast(logs));
                    for (0..logs) |i| {
                        const log = self.host.vm.logAt(i);
                        try sink.bytes(&log.address.bytes);
                        try sink.num(u8, @intCast(log.topics.len));
                        for (log.topics) |topic| try sink.num(u256, topic);
                        try sink.blob(log.data);
                    }
                } else |err| {
                    try sink.num(u8, 3);
                    try sink.num(u64, 0);
                    try sink.blob(@errorName(err));
                    try sink.num(u32, 0);
                }
                try dumpState(sink, &self.db);
            }
        }

        /// Execute the whole block once from the pre-state; returns elapsed nanoseconds.
        fn sample(self: *Self) !u64 {
            const snap = try self.db.create_snapshot();
            const t0 = now();
            var gas: u64 = 0;
            for (self.txs) |tx| {
                if (self.host.execute(tx)) |ok| {
                    var receipt = ok;
                    gas +%= receipt.gas_used;
                    receipt.deinit(allocator);
                } else |err| gas +%= @intFromError(err);
            }
            const dt = now() - t0;
            std.mem.doNotOptimizeAway(gas);
            try self.db.revert_to_snapshot(snap);
            return dt;
        }
    };
}

fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Run the scenario on `profile_id` and return a buffer (free with `gx_free`), or null.
export fn gx_observe(profile_id: usize, sc: *const Scenario, out_len: *usize) ?[*]u8 {
    inline for (EvmProfile.ALL, 0..) |profile, id| {
        if (id == profile_id) {
            const session = Session(profile).create(sc) catch return null;
            defer session.destroy();
            var sink = Sink{};
            session.observe(&sink) catch {
                sink.list.deinit(allocator);
                return null;
            };
            const owned = sink.list.toOwnedSlice(allocator) catch {
                sink.list.deinit(allocator);
                return null;
            };
            out_len.* = owned.len;
            return owned.ptr;
        }
    }
    return null;
}

export fn gx_free(ptr: [*]u8, len: usize) void {
    allocator.free(ptr[0..len]);
}

/// Open a persistent timing session. The caller keeps the scenario memory alive.
export fn gx_open(profile_id: usize, sc: *const Scenario) ?*anyopaque {
    inline for (EvmProfile.ALL, 0..) |profile, id| {
        if (id == profile_id) return Session(profile).create(sc) catch null;
    }
    return null;
}

/// One timed pass over the block. Returns nanoseconds, or maxInt(u64) on error.
export fn gx_sample(profile_id: usize, handle: *anyopaque) u64 {
    inline for (EvmProfile.ALL, 0..) |profile, id| {
        if (id == profile_id) {
            const session: *Session(profile) = @ptrCast(@alignCast(handle));
            return session.sample() catch std.math.maxInt(u64);
        }
    }
    return std.math.maxInt(u64);
}

export fn gx_close(profile_id: usize, handle: *anyopaque) void {
    inline for (EvmProfile.ALL, 0..) |profile, id| {
        if (id == profile_id) {
            const session: *Session(profile) = @ptrCast(@alignCast(handle));
            session.destroy();
        }
    }
}
