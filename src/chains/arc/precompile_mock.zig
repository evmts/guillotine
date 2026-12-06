//! Allocation-free in-memory `State` for the Arc precompile unit tests.
//!
//! Holds a bounded number of accounts, storage slots and logs in fixed arrays and
//! tracks EIP-2929 warmth the way the journal does: the first load of an account
//! or slot reports cold and warms it.

const std = @import("std");
const primitives = @import("voltaire");
const precompile_state = @import("precompile_state.zig");

pub const Address = primitives.Address;
pub const State = precompile_state.State;

const MAX_ACCOUNTS = 32;
const MAX_SLOTS = 64;
const MAX_LOGS = 8;
const MAX_TOPICS = 4;

const AccountEntry = struct {
    address: Address,
    balance: u256 = 0,
    nonce: u64 = 0,
    has_code: bool = false,
    warm: bool = false,
    selfdestructed: bool = false,
};

const SlotEntry = struct {
    address: Address,
    slot: u256,
    value: u256 = 0,
    original: u256 = 0,
    warm: bool = false,
};

pub const LogEntry = struct {
    address: Address,
    topics: [MAX_TOPICS]u256 = @splat(0),
    topic_count: usize = 0,
    data: [64]u8 = @splat(0),
    data_len: usize = 0,
};

pub const World = struct {
    accounts: [MAX_ACCOUNTS]AccountEntry = undefined,
    account_count: usize = 0,
    slots: [MAX_SLOTS]SlotEntry = undefined,
    slot_count: usize = 0,
    logs: [MAX_LOGS]LogEntry = undefined,
    log_count: usize = 0,

    fn account(self: *World, address: Address) error{MockWorldFull}!*AccountEntry {
        for (self.accounts[0..self.account_count]) |*entry| {
            if (entry.address.equals(address)) return entry;
        }
        if (self.account_count == MAX_ACCOUNTS) return error.MockWorldFull;
        self.accounts[self.account_count] = .{ .address = address };
        self.account_count += 1;
        return &self.accounts[self.account_count - 1];
    }

    fn slotEntry(self: *World, address: Address, key: u256) error{MockWorldFull}!*SlotEntry {
        for (self.slots[0..self.slot_count]) |*entry| {
            if (entry.address.equals(address) and entry.slot == key) return entry;
        }
        if (self.slot_count == MAX_SLOTS) return error.MockWorldFull;
        self.slots[self.slot_count] = .{ .address = address, .slot = key };
        self.slot_count += 1;
        return &self.slots[self.slot_count - 1];
    }

    /// Seed a balance without warming the account.
    pub fn setBalance(self: *World, address: Address, value: u256) void {
        const entry = self.account(address) catch return;
        entry.balance = value;
    }

    pub fn setNonce(self: *World, address: Address, nonce: u64) void {
        const entry = self.account(address) catch return;
        entry.nonce = nonce;
    }

    pub fn markSelfdestructed(self: *World, address: Address) void {
        const entry = self.account(address) catch return;
        entry.selfdestructed = true;
    }

    pub fn balance(self: *World, address: Address) u256 {
        const entry = self.account(address) catch return 0;
        return entry.balance;
    }

    /// Seed a committed storage value (original == present) without warming the slot.
    pub fn setSlot(self: *World, address: Address, key: u256, value: u256) void {
        const entry = self.slotEntry(address, key) catch return;
        entry.value = value;
        entry.original = value;
    }

    pub fn slot(self: *World, address: Address, key: u256) u256 {
        const entry = self.slotEntry(address, key) catch return 0;
        return entry.value;
    }

    /// Start a new transaction: everything cold again, present values committed.
    pub fn nextTransaction(self: *World) void {
        for (self.accounts[0..self.account_count]) |*entry| entry.warm = false;
        for (self.slots[0..self.slot_count]) |*entry| {
            entry.warm = false;
            entry.original = entry.value;
        }
        self.log_count = 0;
    }

    pub fn lastLog(self: *const World) ?LogEntry {
        if (self.log_count == 0) return null;
        return self.logs[self.log_count - 1];
    }

    fn of(ctx: *anyopaque) *World {
        return @ptrCast(@alignCast(ctx));
    }

    fn sload(ctx: *anyopaque, address: Address, key: u256) anyerror!precompile_state.SlotRead {
        const entry = try of(ctx).slotEntry(address, key);
        const cold = !entry.warm;
        entry.warm = true;
        return .{ .value = entry.value, .original = entry.original, .is_cold = cold };
    }

    fn sstore(ctx: *anyopaque, address: Address, key: u256, value: u256) anyerror!void {
        const entry = try of(ctx).slotEntry(address, key);
        entry.value = value;
    }

    fn loadAccount(ctx: *anyopaque, address: Address) anyerror!precompile_state.AccountRead {
        const entry = try of(ctx).account(address);
        const cold = !entry.warm;
        entry.warm = true;
        return .{
            .balance = entry.balance,
            .nonce = entry.nonce,
            .has_code = entry.has_code,
            .is_cold = cold,
            .selfdestructed = entry.selfdestructed,
        };
    }

    fn setBalanceHook(ctx: *anyopaque, address: Address, value: u256) anyerror!void {
        const entry = try of(ctx).account(address);
        entry.balance = value;
    }

    fn emitLog(ctx: *anyopaque, address: Address, topics: []const u256, data: []const u8) anyerror!void {
        const self = of(ctx);
        if (self.log_count == MAX_LOGS or topics.len > MAX_TOPICS or data.len > 64) return error.MockWorldFull;
        var entry = LogEntry{ .address = address, .topic_count = topics.len, .data_len = data.len };
        @memcpy(entry.topics[0..topics.len], topics);
        @memcpy(entry.data[0..data.len], data);
        self.logs[self.log_count] = entry;
        self.log_count += 1;
    }

    const vtable = State.VTable{
        .sload = sload,
        .sstore = sstore,
        .load_account = loadAccount,
        .set_balance = setBalanceHook,
        .emit_log = emitLog,
    };

    pub fn state(self: *World) State {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

const testing = std.testing;

test "Arc mock world tracks warmth, originals and logs" {
    var world = World{};
    const who = Address.fromU256(7);
    world.setBalance(who, 5);
    world.setSlot(who, 1, 3);
    const s = world.state();

    try testing.expect((try s.vtable.load_account(s.ctx, who)).is_cold);
    try testing.expect(!(try s.vtable.load_account(s.ctx, who)).is_cold);
    try testing.expect((try s.vtable.sload(s.ctx, who, 1)).is_cold);
    try s.vtable.sstore(s.ctx, who, 1, 8);
    const read = try s.vtable.sload(s.ctx, who, 1);
    try testing.expectEqual(@as(u256, 8), read.value);
    try testing.expectEqual(@as(u256, 3), read.original);
    try testing.expect(!read.is_cold);

    try s.vtable.emit_log(s.ctx, who, &.{ 1, 2 }, &.{0xaa});
    try testing.expectEqual(@as(usize, 2), world.lastLog().?.topic_count);
    world.nextTransaction();
    try testing.expect(world.lastLog() == null);
    try testing.expectEqual(@as(u256, 8), (try s.vtable.sload(s.ctx, who, 1)).original);
    try s.vtable.set_balance(s.ctx, who, 9);
    try testing.expectEqual(@as(u256, 9), world.balance(who));
}
