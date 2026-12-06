//! Typed storage cells over the staking account's slots.
//!
//! Mirrors `category/execution/ethereum/core/contract/storage_variable.hpp` and
//! `storage_array.hpp`. A value of `N` slots is `memcpy`'d into `N` consecutive
//! 32-byte big-endian slots starting at key `k` (slot `i` lives at `k + i`) and
//! zero-padded at the tail, so the first byte of a packed struct is the MOST
//! significant byte of slot 0. `store` always rewrites all `N` slots; `clear` zeroes
//! them; `load_checked` reports whether any slot is nonzero. Key arithmetic wraps
//! modulo 2^256 like upstream `uint256_t`.

const std = @import("std");
const state_mod = @import("state.zig");
const errors = @import("errors.zig");

pub const State = state_mod.State;
pub const Address = state_mod.Address;

/// Reads `n` consecutive slots into their big-endian byte image.
pub fn read(state: State, key: u256, comptime n: usize) anyerror![n * 32]u8 {
    var out: [n * 32]u8 = undefined;
    for (0..n) |i| {
        const slot = try state.sload(key +% i);
        std.mem.writeInt(u256, out[i * 32 ..][0..32], slot, .big);
    }
    return out;
}

/// Writes the byte image of `n` slots (`StorageVariable::store_`).
pub fn write(state: State, key: u256, comptime n: usize, bytes: *const [n * 32]u8) anyerror!void {
    for (0..n) |i| {
        const slot = std.mem.readInt(u256, bytes[i * 32 ..][0..32], .big);
        try state.sstore(key +% i, slot);
    }
}

/// Zeroes `n` slots (`StorageVariable::clear`).
pub fn clear(state: State, key: u256, comptime n: usize) anyerror!void {
    for (0..n) |i| try state.sstore(key +% i, 0);
}

pub fn isNonzero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return true;
    }
    return false;
}

/// `StorageVariable<u256_be>`: one full slot.
pub const Word = struct {
    state: State,
    key: u256,

    pub fn load(self: Word) anyerror!u256 {
        return self.state.sload(self.key);
    }

    pub fn store(self: Word, value: u256) anyerror!void {
        return self.state.sstore(self.key, value);
    }

    pub fn clear(self: Word) anyerror!void {
        return self.state.sstore(self.key, 0);
    }
};

/// `StorageVariable<u64_be>`: the 8 most significant bytes of one slot.
pub const U64 = struct {
    state: State,
    key: u256,

    pub fn load(self: U64) anyerror!u64 {
        const slot = try self.state.sload(self.key);
        return @truncate(slot >> 192);
    }

    /// `load_checked().has_value()`: any byte of the slot is nonzero.
    pub fn loadChecked(self: U64) anyerror!?u64 {
        const slot = try self.state.sload(self.key);
        if (slot == 0) return null;
        return @as(u64, @truncate(slot >> 192));
    }

    pub fn store(self: U64, value: u64) anyerror!void {
        return self.state.sstore(self.key, @as(u256, value) << 192);
    }
};

/// `StorageVariable<bool>`: the most significant byte of one slot.
pub const Bool = struct {
    state: State,
    key: u256,

    /// `load()`: reads only byte 0.
    pub fn load(self: Bool) anyerror!bool {
        const slot = try self.state.sload(self.key);
        return (slot >> 248) != 0;
    }

    /// `load_checked().has_value()`: any byte of the slot is nonzero.
    pub fn loadChecked(self: Bool) anyerror!bool {
        return (try self.state.sload(self.key)) != 0;
    }

    pub fn store(self: Bool, value: bool) anyerror!void {
        return self.state.sstore(self.key, @as(u256, @intFromBool(value)) << 248);
    }

    pub fn clear(self: Bool) anyerror!void {
        return self.state.sstore(self.key, 0);
    }
};

/// `StorageArray<u64_be>`: length (`u64_be`) at `key`, element `i` at `key + 1 + i`.
pub const U64Array = struct {
    state: State,
    key: u256,

    fn lengthCell(self: U64Array) U64 {
        return .{ .state = self.state, .key = self.key };
    }

    pub fn length(self: U64Array) anyerror!u64 {
        return self.lengthCell().load();
    }

    pub fn empty(self: U64Array) anyerror!bool {
        return (try self.length()) == 0;
    }

    /// `get(index)`: the element cell; `start_index_ + index * SLOT_PER_ELEM`.
    pub fn get(self: U64Array, index: u64) U64 {
        return .{ .state = self.state, .key = (self.key +% 1) +% @as(u256, index) };
    }

    pub fn push(self: U64Array, value: u64) anyerror!void {
        const len = try self.length();
        try self.get(len).store(value);
        try self.lengthCell().store(len +% 1);
    }

    /// `pop()`. Upstream `MONAD_ASSERT(len > 0)` becomes `StakingInvariantViolated`.
    pub fn pop(self: U64Array) anyerror!u64 {
        const len = try self.length();
        if (len == 0) return errors.Invariant.StakingInvariantViolated;
        const cell = self.get(len - 1);
        const value = try cell.load();
        try self.state.sstore(cell.key, 0);
        try self.lengthCell().store(len - 1);
        return value;
    }
};

/// Big-endian u64 at `bytes[offset..offset+8]`.
pub fn getU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .big);
}

pub fn putU64(bytes: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[offset..][0..8], value, .big);
}

pub fn getU256(bytes: []const u8, offset: usize) u256 {
    return std.mem.readInt(u256, bytes[offset..][0..32], .big);
}

pub fn putU256(bytes: []u8, offset: usize, value: u256) void {
    std.mem.writeInt(u256, bytes[offset..][0..32], value, .big);
}

pub fn getAddress(bytes: []const u8, offset: usize) Address {
    return .{ .bytes = bytes[offset..][0..20].* };
}

pub fn putAddress(bytes: []u8, offset: usize, address: Address) void {
    bytes[offset..][0..20].* = address.bytes;
}

const testing = std.testing;
const MemoryState = @import("memory_state.zig").MemoryState;

test "Monad staking: storage cells use big-endian packed slot layout" {
    var mem = MemoryState.init(testing.allocator);
    defer mem.deinit();
    const s = mem.state();

    const epoch = U64{ .state = s, .key = 1 };
    try epoch.store(0x0102030405060708);
    try testing.expectEqual(@as(u256, 0x0102030405060708) << 192, mem.get(1));
    try testing.expectEqual(@as(u64, 0x0102030405060708), try epoch.load());

    const flag = Bool{ .state = s, .key = 2 };
    try flag.store(true);
    try testing.expectEqual(@as(u256, 1) << 248, mem.get(2));
    try testing.expect(try flag.load());
    try mem.put(2, 1);
    try testing.expect(!(try flag.load()));
    try testing.expect(try flag.loadChecked());

    const arr = U64Array{ .state = s, .key = @as(u256, 1) << 248 };
    try arr.push(7);
    try arr.push(9);
    try testing.expectEqual(@as(u256, 2) << 192, mem.get(@as(u256, 1) << 248));
    try testing.expectEqual(@as(u256, 9) << 192, mem.get((@as(u256, 1) << 248) + 2));
    try testing.expectEqual(@as(u64, 9), try arr.pop());
    try testing.expectEqual(@as(u256, 0), mem.get((@as(u256, 1) << 248) + 2));
    try testing.expectEqual(@as(u64, 7), try arr.pop());
    try testing.expectError(error.StakingInvariantViolated, arr.pop());

    var img: [64]u8 = @splat(0);
    img[0] = 0xaa;
    img[63] = 0xbb;
    try write(s, 100, 2, &img);
    try testing.expectEqual(@as(u256, 0xaa) << 248, mem.get(100));
    try testing.expectEqual(@as(u256, 0xbb), mem.get(101));
    try testing.expectEqualSlices(u8, &img, &(try read(s, 100, 2)));
}
