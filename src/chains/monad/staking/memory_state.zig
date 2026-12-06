//! Hash-map backed `State` for unit tests of the staking state machine.
//!
//! Mirrors the semantics of upstream `State` (`category/execution/ethereum/state3/state.cpp`)
//! that matter to the staking contract: zero-valued storage reads as zero, and
//! `add_to_balance` / `subtract_from_balance` fail on overflow / underflow
//! (`MONAD_ASSERT_THROW(..., "balance overflow" | "balance underflow")`).

const std = @import("std");
const state_mod = @import("state.zig");

pub const Address = state_mod.Address;
pub const State = state_mod.State;

/// One recorded log. Both slices are owned by the `MemoryState` allocator.
pub const Log = struct {
    topics: []u256,
    data: []u8,
};

pub const MemoryState = struct {
    allocator: std.mem.Allocator,
    storage: std.AutoHashMapUnmanaged(u256, u256) = .empty,
    balances: std.AutoHashMapUnmanaged([20]u8, u256) = .empty,
    logs: std.ArrayList(Log) = .empty,

    pub fn init(allocator: std.mem.Allocator) MemoryState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryState) void {
        self.clearLogs();
        self.logs.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.balances.deinit(self.allocator);
    }

    /// Frees every recorded log and empties the list.
    pub fn clearLogs(self: *MemoryState) void {
        for (self.logs.items) |log| {
            self.allocator.free(log.topics);
            self.allocator.free(log.data);
        }
        self.logs.items.len = 0;
    }

    pub fn state(self: *MemoryState) State {
        return .{ .ctx = self, .vtable = &vtable };
    }

    pub fn get(self: *const MemoryState, slot: u256) u256 {
        return self.storage.get(slot) orelse 0;
    }

    pub fn put(self: *MemoryState, slot: u256, value: u256) !void {
        if (value == 0) {
            _ = self.storage.remove(slot);
            return;
        }
        try self.storage.put(self.allocator, slot, value);
    }

    pub fn balanceOf(self: *const MemoryState, address: Address) u256 {
        return self.balances.get(address.bytes) orelse 0;
    }

    pub fn setBalance(self: *MemoryState, address: Address, amount: u256) !void {
        try self.balances.put(self.allocator, address.bytes, amount);
    }

    const vtable = State.VTable{
        .sload = sload,
        .sstore = sstore,
        .balance = balance,
        .add_balance = addBalance,
        .sub_balance = subBalance,
        .emit_log = emitLog,
    };

    fn cast(ctx: *anyopaque) *MemoryState {
        return @ptrCast(@alignCast(ctx));
    }

    fn sload(ctx: *anyopaque, slot: u256) anyerror!u256 {
        return cast(ctx).get(slot);
    }

    fn sstore(ctx: *anyopaque, slot: u256, value: u256) anyerror!void {
        return cast(ctx).put(slot, value);
    }

    fn balance(ctx: *anyopaque, address: Address) anyerror!u256 {
        return cast(ctx).balanceOf(address);
    }

    fn addBalance(ctx: *anyopaque, address: Address, amount: u256) anyerror!void {
        const self = cast(ctx);
        const old = self.balanceOf(address);
        const sum = @addWithOverflow(old, amount);
        if (sum[1] != 0) return error.BalanceOverflow;
        try self.setBalance(address, sum[0]);
    }

    fn subBalance(ctx: *anyopaque, address: Address, amount: u256) anyerror!void {
        const self = cast(ctx);
        const old = self.balanceOf(address);
        if (amount > old) return error.BalanceUnderflow;
        try self.setBalance(address, old - amount);
    }

    fn emitLog(ctx: *anyopaque, topics: []const u256, data: []const u8) anyerror!void {
        const self = cast(ctx);
        const owned_topics = try self.allocator.dupe(u256, topics);
        errdefer self.allocator.free(owned_topics);
        const owned_data = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(owned_data);
        try self.logs.append(self.allocator, .{ .topics = owned_topics, .data = owned_data });
    }
};

test "Monad staking: MemoryState storage, balances and logs" {
    var mem = MemoryState.init(std.testing.allocator);
    defer mem.deinit();
    const s = mem.state();
    try s.sstore(7, 9);
    try std.testing.expectEqual(@as(u256, 9), try s.sload(7));
    try s.sstore(7, 0);
    try std.testing.expectEqual(@as(usize, 0), mem.storage.count());
    const a = Address.fromU256(0xabc);
    try s.addBalance(a, 5);
    try std.testing.expectError(error.BalanceUnderflow, s.subBalance(a, 6));
    try s.subBalance(a, 5);
    try std.testing.expectEqual(@as(u256, 0), try s.balance(a));
    try s.addBalance(a, std.math.maxInt(u256));
    try std.testing.expectError(error.BalanceOverflow, s.addBalance(a, 1));
    try s.emitLog(&.{ 1, 2 }, "xy");
    try std.testing.expectEqual(@as(usize, 1), mem.logs.items.len);
    try std.testing.expectEqualSlices(u8, "xy", mem.logs.items[0].data);
}
