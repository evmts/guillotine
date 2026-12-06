//! Map-backed `storage.State` for unit tests of the Tempo precompile modules.
//!
//! Tracks EIP-2929 warmth and transaction-original values so tests can assert
//! exact gas. Test-only: production hosts back `State` with the real EVM journal.

const std = @import("std");
const primitives = @import("voltaire");
const storage = @import("storage.zig");

const Address = primitives.Address;
const State = storage.State;
const SlotRead = storage.SlotRead;
const AccountRead = storage.AccountRead;

/// Map-backed `State` with EIP-2929 warmth and original-value tracking.
pub const MemState = struct {
    const Key = struct { address: Address, slot: u256 };
    pub const Log = struct { address: Address, topic0: u256, topics: usize, data_len: usize };

    allocator: std.mem.Allocator,
    slots: std.AutoHashMapUnmanaged(Key, u256) = .empty,
    originals: std.AutoHashMapUnmanaged(Key, u256) = .empty,
    code: std.AutoHashMapUnmanaged(Address, void) = .empty,
    warm_accounts: std.AutoHashMapUnmanaged(Address, void) = .empty,
    logs: std.ArrayList(Log) = .empty,

    pub fn init(allocator: std.mem.Allocator) MemState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemState) void {
        self.slots.deinit(self.allocator);
        self.originals.deinit(self.allocator);
        self.code.deinit(self.allocator);
        self.warm_accounts.deinit(self.allocator);
        self.logs.deinit(self.allocator);
    }

    pub fn state(self: *MemState) State {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Seed a slot without warming it.
    pub fn set(self: *MemState, address: Address, slot: u256, value: u256) !void {
        try self.slots.put(self.allocator, .{ .address = address, .slot = slot }, value);
    }

    pub fn get(self: *const MemState, address: Address, slot: u256) u256 {
        return self.slots.get(.{ .address = address, .slot = slot }) orelse 0;
    }

    pub fn setCode(self: *MemState, address: Address) !void {
        try self.code.put(self.allocator, address, {});
    }

    /// Start a new transaction: every slot and account is cold again.
    pub fn newTransaction(self: *MemState) void {
        self.originals.clearRetainingCapacity();
        self.warm_accounts.clearRetainingCapacity();
        self.logs.clearRetainingCapacity();
    }

    fn of(ctx: *anyopaque) *MemState {
        return @ptrCast(@alignCast(ctx));
    }

    fn sload(ctx: *anyopaque, address: Address, slot: u256) anyerror!SlotRead {
        const self = of(ctx);
        const key = Key{ .address = address, .slot = slot };
        const value = self.slots.get(key) orelse 0;
        const entry = try self.originals.getOrPut(self.allocator, key);
        if (!entry.found_existing) entry.value_ptr.* = value;
        return .{ .value = value, .original = entry.value_ptr.*, .is_cold = !entry.found_existing };
    }

    fn sstore(ctx: *anyopaque, address: Address, slot: u256, value: u256) anyerror!void {
        const self = of(ctx);
        try self.slots.put(self.allocator, .{ .address = address, .slot = slot }, value);
    }

    fn emitLog(ctx: *anyopaque, address: Address, topics: []const u256, data: []const u8) anyerror!void {
        const self = of(ctx);
        try self.logs.append(self.allocator, .{
            .address = address,
            .topic0 = if (topics.len > 0) topics[0] else 0,
            .topics = topics.len,
            .data_len = data.len,
        });
    }

    fn account(ctx: *anyopaque, address: Address) anyerror!AccountRead {
        const self = of(ctx);
        const entry = try self.warm_accounts.getOrPut(self.allocator, address);
        return .{ .has_code = self.code.contains(address), .is_cold = !entry.found_existing };
    }

    const vtable = State.VTable{ .sload = sload, .sstore = sstore, .emit_log = emitLog, .account = account };
};

test "MemState reports cold then warm and keeps originals" {
    var mem = MemState.init(std.testing.allocator);
    defer mem.deinit();
    const a = Address.fromU256(1);
    try mem.set(a, 1, 7);
    const st = mem.state();
    const first = try st.vtable.sload(st.ctx, a, 1);
    try std.testing.expect(first.is_cold);
    try st.vtable.sstore(st.ctx, a, 1, 9);
    const second = try st.vtable.sload(st.ctx, a, 1);
    try std.testing.expect(!second.is_cold);
    try std.testing.expectEqual(@as(u256, 7), second.original);
    try std.testing.expectEqual(@as(u256, 9), mem.get(a, 1));
    mem.newTransaction();
    try std.testing.expect((try st.vtable.sload(st.ctx, a, 1)).is_cold);
}
