//! Speculative block state. Each history is sorted by transaction index, with
//! at most one incarnation of each writer visible. Readers never see their own writes.
const std = @import("std");
const Account = @import("../storage/database_interface_account.zig").Account;

pub const Slot = struct { addr: [20]u8, slot: u256 };
const Range = struct { addr: [20]u8, tx_idx: u32 };

const Kind = enum { account, storage, code, cleared, reward, storage_keys, designator };
pub const Key = union(Kind) {
    account: [20]u8,
    storage: Slot,
    code: [32]u8,
    cleared: [20]u8,
    reward: u32,
    storage_keys: Range,
    designator: [32]u8,
};

pub const Value = union(Kind) {
    account: ?Account,
    storage: u256,
    code: []const u8,
    cleared: void,
    reward: u256,
    storage_keys: []const u256,
    designator: [20]u8,
};

pub const Version = struct { tx_idx: u32, incarnation: u32 };
pub const Read = union(enum) {
    base,
    estimate: Version,
    value: struct { version: Version, value: Value },
};

/// Ordered transaction-local writes and the most recent write to each key.
/// A checkpoint is a length in this log. Rewind restores the index without allocating.
pub const WriteSet = struct {
    const Write = struct { key: Key, value: Value, previous: ?usize };
    latest: std.AutoHashMapUnmanaged(Key, usize) = .empty,
    writes: std.ArrayList(Write) = .empty,

    pub fn deinit(self: *WriteSet, allocator: std.mem.Allocator) void {
        self.latest.deinit(allocator);
        self.writes.deinit(allocator);
    }
    pub fn write(self: *WriteSet, allocator: std.mem.Allocator, key: Key, value: Value) !void {
        try self.writes.ensureUnusedCapacity(allocator, 1);
        const entry = try self.latest.getOrPut(allocator, key);
        const previous = if (entry.found_existing) entry.value_ptr.* else null;
        entry.value_ptr.* = self.writes.items.len;
        self.writes.appendAssumeCapacity(.{ .key = key, .value = value, .previous = previous });
    }

    pub fn local(self: *const WriteSet, key: Key) ?Value {
        const i = self.latest.get(key) orelse return null;
        return self.writes.items[i].value;
    }

    pub fn revert(self: *WriteSet, len: usize) void {
        while (self.writes.items.len > len) {
            const w = self.writes.pop().?;
            if (w.previous) |i| {
                self.latest.getPtr(w.key).?.* = i;
            } else {
                _ = self.latest.remove(w.key);
            }
        }
    }

    pub fn indexSlots(self: *WriteSet, allocator: std.mem.Allocator, arena: std.mem.Allocator, tx_idx: u32) !void {
        var ranges: std.AutoHashMapUnmanaged([20]u8, std.ArrayList(u256)) = .empty;
        defer {
            var lists = ranges.valueIterator();
            while (lists.next()) |list| list.deinit(allocator);
            ranges.deinit(allocator);
        }
        var keys = self.latest.keyIterator();
        while (keys.next()) |key| {
            if (key.* != .storage) continue;
            const group = try ranges.getOrPut(allocator, key.storage.addr);
            if (!group.found_existing) group.value_ptr.* = .empty;
            try group.value_ptr.append(allocator, key.storage.slot);
        }
        var groups = ranges.iterator();
        while (groups.next()) |g| {
            const slots = try arena.dupe(u256, g.value_ptr.items);
            const key: Key = .{ .storage_keys = .{ .addr = g.key_ptr.*, .tx_idx = tx_idx } };
            try self.write(allocator, key, .{ .storage_keys = slots });
        }
    }

    pub fn publish(self: *const WriteSet, memory: *MVMemory, version: Version) !void {
        var writes = self.latest.iterator();
        while (writes.next()) |it| {
            const key = it.key_ptr.*;
            var value = self.writes.items[it.value_ptr.*].value;
            if (key == .storage) {
                if (self.latest.get(.{ .cleared = key.storage.addr })) |clear| {
                    if (clear > it.value_ptr.*) value = .{ .storage = 0 };
                }
            }
            try memory.put(key, version, value);
        }
    }
};

const Entry = struct {
    version: Version,
    // null is an estimate. Account tombstones are represented by Value.account = null.
    value: ?Value,

    fn precedes(index: u32, entry: Entry) bool {
        return entry.version.tx_idx < index;
    }
};

const History = std.ArrayList(Entry);
const Shard = struct {
    mutex: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
    histories: std.AutoHashMapUnmanaged(Key, History) = .empty,
    // Readers may still be executing code from an invalidated version. Give
    // bytecode and slot enumeration snapshots stable addresses until block end.
    payloads: std.heap.ArenaAllocator,

    fn lock(self: *Shard) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn deinit(self: *Shard, allocator: std.mem.Allocator) void {
        var histories = self.histories.valueIterator();
        while (histories.next()) |history| history.deinit(allocator);
        self.histories.deinit(allocator);
        self.payloads.deinit();
    }

    fn persist(self: *Shard, value: Value) !Value {
        const allocator = self.payloads.allocator();
        return switch (value) {
            .code => |bytes| .{ .code = try allocator.dupe(u8, bytes) },
            .storage_keys => |keys| .{ .storage_keys = try allocator.dupe(u256, keys) },
            else => value,
        };
    }
};

pub const MVMemory = struct {
    allocator: std.mem.Allocator,
    shards: [64]Shard,

    /// The allocator must support concurrent calls from independent shards.
    pub fn init(allocator: std.mem.Allocator) MVMemory {
        return .{ .allocator = allocator, .shards = @splat(.{ .payloads = .init(allocator) }) };
    }

    /// Join all readers and writers before deinitialization.
    pub fn deinit(self: *MVMemory) void {
        for (&self.shards) |*part| part.deinit(self.allocator);
    }

    fn shard(self: *MVMemory, key: Key) *Shard {
        const hash = (std.hash_map.AutoContext(Key){}).hash(key);
        return &self.shards[hash % self.shards.len];
    }

    pub fn read(self: *MVMemory, key: Key, reader: u32) Read {
        const part = self.shard(key);
        part.lock();
        defer part.mutex.unlock();
        const history = part.histories.get(key) orelse return .base;
        const pos = std.sort.partitionPoint(Entry, history.items, reader, Entry.precedes);
        if (pos == 0) return .base;
        const entry = history.items[pos - 1];
        const value = entry.value orelse return .{ .estimate = entry.version };
        return .{ .value = .{ .version = entry.version, .value = value } };
    }

    /// Candidate addresses for state-root materialization. Their account values
    /// must still be read at the caller's transaction index. Keep keys even
    /// when their current history has been withdrawn so no borrowed state expires.
    pub fn collectAccounts(self: *MVMemory, allocator: std.mem.Allocator, addresses: *std.ArrayList([20]u8)) !void {
        for (&self.shards) |*part| {
            part.lock();
            defer part.mutex.unlock();
            var keys = part.histories.keyIterator();
            while (keys.next()) |key| {
                if (key.* == .account) try addresses.append(allocator, key.account);
            }
        }
    }

    /// Detect account phantoms after a state-root read enumerated the visible view.
    pub fn accountsUnchanged(
        self: *MVMemory,
        allocator: std.mem.Allocator,
        reader: u32,
        known: *const std.AutoHashMapUnmanaged([20]u8, void),
    ) !bool {
        var addresses: std.ArrayList([20]u8) = .empty;
        defer addresses.deinit(allocator);
        try self.collectAccounts(allocator, &addresses);
        for (addresses.items) |addr| {
            if (!known.contains(addr) and self.read(.{ .account = addr }, reader) != .base) return false;
        }
        return true;
    }

    pub fn matches(self: *MVMemory, key: Key, reader: u32, origin: ?Version) bool {
        return switch (self.read(key, reader)) {
            .base => origin == null,
            .estimate => false,
            .value => |item| std.meta.eql(origin orelse return false, item.version),
        };
    }

    pub fn put(self: *MVMemory, key: Key, version: Version, value: Value) !void {
        if (std.meta.activeTag(key) != std.meta.activeTag(value)) return error.InvalidVersionValue;
        const part = self.shard(key);
        part.lock();
        defer part.mutex.unlock();
        const result = try part.histories.getOrPut(self.allocator, key);
        if (!result.found_existing) result.value_ptr.* = .empty;
        errdefer if (!result.found_existing) {
            result.value_ptr.deinit(self.allocator);
            _ = part.histories.remove(key);
        };
        const history = result.value_ptr;
        const pos = std.sort.partitionPoint(Entry, history.items, version.tx_idx, Entry.precedes);
        const replace = pos < history.items.len and history.items[pos].version.tx_idx == version.tx_idx;
        if (replace) {
            const previous = history.items[pos].version.incarnation;
            if (previous > version.incarnation) return error.StaleIncarnation;
            // A read-set identifies a value by (index, incarnation). Publishing
            // a different value under the same identity would defeat validation.
            if (previous == version.incarnation) return error.DuplicatePublication;
        }
        if (!replace) {
            if (history.capacity == 0) {
                try history.ensureTotalCapacityPrecise(self.allocator, 1);
            } else try history.ensureUnusedCapacity(self.allocator, 1);
        }
        const entry = Entry{ .version = version, .value = try part.persist(value) };
        if (replace) history.items[pos] = entry else history.insertAssumeCapacity(pos, entry);
    }

    pub fn estimate(self: *MVMemory, key: Key, version: Version) void {
        self.invalidate(key, version, false);
    }

    pub fn remove(self: *MVMemory, key: Key, version: Version) void {
        self.invalidate(key, version, true);
    }

    fn invalidate(self: *MVMemory, key: Key, version: Version, discard: bool) void {
        const part = self.shard(key);
        part.lock();
        defer part.mutex.unlock();
        const history = part.histories.getPtr(key) orelse return;
        const pos = std.sort.partitionPoint(Entry, history.items, version.tx_idx, Entry.precedes);
        if (pos == history.items.len or !std.meta.eql(history.items[pos].version, version)) return;
        if (discard) {
            _ = history.orderedRemove(pos);
        } else history.items[pos].value = null;
    }
};

test "Block-STM version origins, estimates and removal under out-of-order publication" {
    var memory = MVMemory.init(std.testing.allocator);
    defer memory.deinit();
    const key = Key{ .storage = .{ .addr = @splat(2), .slot = 3 } };
    const early = Version{ .tx_idx = 1, .incarnation = 0 };
    const late = Version{ .tx_idx = 3, .incarnation = 0 };
    const retry = Version{ .tx_idx = 3, .incarnation = 1 };
    try memory.put(key, late, .{ .storage = 17 });
    try memory.put(key, early, .{ .storage = 13 });
    try std.testing.expect(memory.matches(key, 1, null));
    try std.testing.expect(memory.matches(key, 3, early));
    try std.testing.expectEqual(@as(u256, 17), memory.read(key, 4).value.value.storage);
    try std.testing.expectError(error.DuplicatePublication, memory.put(key, late, .{ .storage = 18 }));
    memory.estimate(key, late);
    try std.testing.expectEqual(late, memory.read(key, 4).estimate);
    try std.testing.expect(!memory.matches(key, 4, late));
    try memory.put(key, retry, .{ .storage = 19 });
    memory.remove(key, late);
    try std.testing.expect(memory.matches(key, 4, retry));
    try std.testing.expectError(error.StaleIncarnation, memory.put(key, late, .{ .storage = 2 }));
    memory.remove(key, retry);
    try std.testing.expect(memory.matches(key, 4, early));
}

test "Block-STM published slices survive overlay mutation, replacement and withdrawal" {
    var memory = MVMemory.init(std.testing.allocator);
    defer memory.deinit();
    const key = Key{ .code = @splat(7) };
    const first = Version{ .tx_idx = 0, .incarnation = 0 };
    const second = Version{ .tx_idx = 0, .incarnation = 1 };
    var bytes = [_]u8{ 0x60, 0x01 };
    try memory.put(key, first, .{ .code = &bytes });
    const borrowed = memory.read(key, 1).value.value.code;
    bytes[1] = 0xff;
    try memory.put(key, second, .{ .code = &bytes });
    memory.remove(key, second);
    try std.testing.expectEqualSlices(u8, &.{ 0x60, 0x01 }, borrowed);
    const range = Key{ .storage_keys = .{ .addr = @splat(7), .tx_idx = 0 } };
    var slots = [_]u256{1};
    try memory.put(range, first, .{ .storage_keys = &slots });
    slots[0] = 2;
    try std.testing.expectEqual(@as(u256, 1), memory.read(range, 1).value.value.storage_keys[0]);
}

test "Block-STM publication survives allocation failure at every allocation point" {
    const Scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var memory = MVMemory.init(allocator);
            defer memory.deinit();
            const key = Key{ .code = @splat(6) };
            const first = Version{ .tx_idx = 1, .incarnation = 0 };
            const second = Version{ .tx_idx = 2, .incarnation = 0 };
            try memory.put(key, first, .{ .code = "first" });
            memory.put(key, second, .{ .code = "second" }) catch |err| {
                try std.testing.expect(memory.matches(key, 3, first));
                return err;
            };
            try std.testing.expect(memory.matches(key, 3, second));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scenario.run, .{});
}
