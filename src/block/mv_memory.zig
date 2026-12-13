//! Speculative block state. Each history is sorted by transaction index, with
//! at most one incarnation of each writer visible. Readers never see their own writes.
const std = @import("std");
const invariant = @import("../internal/invariant.zig");
const Account = @import("../storage/database_interface_account.zig").Account;
const slot_hash = @import("../storage/slot_hash.zig");
const code_pad = @import("../storage/code_pad.zig");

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
    const Write = struct {
        key: Key,
        value: Value,
        previous: ?usize,
        /// Only first writes to distinct slots are linked for enumeration.
        previous_slot: ?usize = null,
        /// `hashKey(key)`, computed once by the writer.
        hash: u64,
        /// A later write to the same key replaced this one.
        stale: bool = false,
        /// A quiet write stores the value its transaction read. It is installed
        /// but never published, so it cannot invalidate a reader.
        quiet: bool = false,
    };
    const Slots = struct { head: ?usize = null, count: usize = 0 };
    slots: std.AutoHashMapUnmanaged([20]u8, Slots) = .empty,
    latest: KeyMap(usize) = .empty,
    writes: std.ArrayList(Write) = .empty,
    /// Live `.cleared` writes. Zero lets slot reads skip the wipe lookup.
    wipes: usize = 0,

    pub fn deinit(self: *WriteSet, allocator: std.mem.Allocator) void {
        self.slots.deinit(allocator);
        self.latest.deinit(allocator);
        self.writes.deinit(allocator);
    }

    pub fn write(self: *WriteSet, allocator: std.mem.Allocator, key: Key, hash: u64, value: Value) !void {
        try self.writes.ensureUnusedCapacity(allocator, 1);
        const entry = try self.latest.getOrPutAdapted(allocator, key, Hashed{ .hash_value = hash });
        var previous: ?usize = null;
        var previous_slot: ?usize = null;
        if (entry.found_existing) {
            previous = entry.value_ptr.*;
            self.writes.items[entry.value_ptr.*].stale = true;
        } else {
            entry.key_ptr.* = key;
            errdefer _ = self.latest.removeAdapted(key, Hashed{ .hash_value = hash });
            if (key == .storage) {
                const group = try self.slots.getOrPut(allocator, key.storage.addr);
                if (!group.found_existing) group.value_ptr.* = .{};
                previous_slot = group.value_ptr.head;
                group.value_ptr.head = self.writes.items.len;
                group.value_ptr.count += 1;
            }
        }
        entry.value_ptr.* = self.writes.items.len;
        if (key == .cleared) self.wipes += 1;
        self.writes.appendAssumeCapacity(.{ .key = key, .value = value, .previous = previous, .previous_slot = previous_slot, .hash = hash });
    }

    pub fn clear(self: *WriteSet) void {
        self.slots.clearRetainingCapacity();
        self.latest.clearRetainingCapacity();
        self.writes.clearRetainingCapacity();
        self.wipes = 0;
    }

    /// Whether write `index` is the last one to its key and is published.
    pub fn exposed(self: *const WriteSet, position: usize) bool {
        const w = self.writes.items[position];
        return !w.stale and !w.quiet;
    }

    /// Whether publication exposes this key to later transactions.
    pub fn publishes(self: *const WriteSet, key: Key, hash: u64) bool {
        const i = self.index(key, hash) orelse return false;
        return !self.writes.items[i].quiet;
    }

    /// Position of the last write to `key`.
    pub fn index(self: *const WriteSet, key: Key, hash: u64) ?usize {
        return self.latest.getAdapted(key, Hashed{ .hash_value = hash });
    }

    pub fn local(self: *const WriteSet, key: Key, hash: u64) ?Value {
        const i = self.index(key, hash) orelse return null;
        return self.writes.items[i].value;
    }

    /// Position of the last storage wipe of `addr`.
    pub fn wipe(self: *const WriteSet, addr: [20]u8) ?usize {
        if (self.wipes == 0) return null;
        const key: Key = .{ .cleared = addr };
        return self.index(key, hashKey(key));
    }

    pub fn revert(self: *WriteSet, len: usize) void {
        invariant.assert(len <= self.writes.items.len, "WriteSet.revert: target len > writes.len");
        while (self.writes.items.len > len) {
            const w = self.writes.pop().?;
            if (w.key == .cleared) {
                invariant.assert(self.wipes > 0, "WriteSet.revert: wipes counter underflow");
                self.wipes -= 1;
            }
            const context = Hashed{ .hash_value = w.hash };
            if (w.previous) |i| {
                self.writes.items[i].stale = false;
                self.latest.getPtrAdapted(w.key, context).?.* = i;
            } else {
                if (w.key == .storage) {
                    const group = self.slots.getPtr(w.key.storage.addr).?;
                    group.head = w.previous_slot;
                    group.count -= 1;
                    if (group.count == 0) _ = self.slots.remove(w.key.storage.addr);
                }
                _ = self.latest.removeAdapted(w.key, context);
            }
        }
        invariant.assert(self.writes.items.len == len, "WriteSet.revert: writes.len != target");
    }

    pub const SlotIterator = struct {
        set: *const WriteSet,
        position: ?usize,

        pub fn next(it: *SlotIterator) ?u256 {
            const w = &it.set.writes.items[it.position orelse return null];
            it.position = w.previous_slot;
            return w.key.storage.slot;
        }
    };

    pub fn slotIterator(self: *const WriteSet, addr: [20]u8) SlotIterator {
        return .{ .set = self, .position = if (self.slots.get(addr)) |group| group.head else null };
    }

    /// Reuse the local index to publish one list per written address.
    pub fn indexSlots(self: *WriteSet, allocator: std.mem.Allocator, arena: std.mem.Allocator, tx_idx: u32) !void {
        var groups = self.slots.iterator();
        while (groups.next()) |group| {
            const addr = group.key_ptr.*;
            const keys = try arena.alloc(u256, group.value_ptr.count);
            var it = self.slotIterator(addr);
            for (keys) |*slot| slot.* = it.next().?;
            const key: Key = .{ .storage_keys = .{ .addr = addr, .tx_idx = tx_idx } };
            try self.write(allocator, key, hashKey(key), .{ .storage_keys = keys });
        }
    }

    /// Publish every exposed write and collect the readers of its key.
    pub fn publish(self: *const WriteSet, memory: *MVMemory, version: Version, affected: []u64) !void {
        for (self.writes.items, 0..) |w, i| {
            if (w.stale or w.quiet) continue;
            var value = w.value;
            if (w.key == .storage) {
                if (self.wipe(w.key.storage.addr)) |wiped| {
                    if (wiped > i) value = .{ .storage = 0 };
                }
            }
            try memory.putHashed(w.key, w.hash, version, value);
            memory.affects(w.key, w.hash, affected);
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

/// Table context for a key whose hash the caller already computed.
pub const Hashed = struct {
    hash_value: u64,

    pub fn hash(self: Hashed, _: Key) u64 {
        return self.hash_value;
    }
    pub fn eql(_: Hashed, a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }
};

/// Reader-index hash of a transaction that enumerated every account. Each
/// published account key reports the readers of this hash as affected.
pub const account_scan: u64 = 0x5ca9_acc0_0975_a11e;
/// Reader-index hash of a transaction that scanned coinbase reward writers.
pub const reward_scan: u64 = 0x5ca9_0e0a_0d00_0001;
/// A range reader joins this address's column before sampling its writer list.
pub fn storageScanHash(addr: [20]u8) u64 {
    return std.hash.Wyhash.hash(0x5ca9_5700_a6e5_0002, &addr);
}

/// One immutable node per (address, transaction) history, retained through
/// withdrawals. Incarnations and estimates live in the history itself.
pub const StorageWriter = struct {
    tx_idx: u32,
    previous: ?*const StorageWriter,
};

/// Hash of `key` in every table keyed by `Key`. A storage key hashes to the
/// `slot_hash` of its slot, so SLOAD and SSTORE hash `(address, slot)` once for
/// the access list, the journal, this memory and the base slot store.
pub fn hashKey(key: Key) u64 {
    return switch (key) {
        .storage => |slot| slot_hash.hash(slot.addr, slot.slot),
        else => (std.hash_map.AutoContext(Key){}).hash(key),
    };
}

/// Table context that hashes with `hashKey`, so `Hashed` lookups agree with it.
pub const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u64 {
        return hashKey(key);
    }
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }
};

/// A hash table keyed by `Key` under `hashKey`.
pub fn KeyMap(comptime V: type) type {
    return std.HashMapUnmanaged(Key, V, KeyContext, std.hash_map.default_max_load_percentage);
}

const History = std.ArrayList(Entry);
const Shard = struct {
    mutex: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
    histories: KeyMap(History) = .empty,
    writers: std.AutoHashMapUnmanaged([20]u8, *const StorageWriter) = .empty,
    // Histories, bytecode and slot enumerations live until the block ends, so a
    // reader still executing code from an invalidated version keeps a stable address.
    arena: std.heap.ArenaAllocator,

    fn lock(self: *Shard) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn persist(self: *Shard, value: Value) !Value {
        const allocator = self.arena.allocator();
        return switch (value) {
            .code => |bytes| .{ .code = try code_pad.dupe(allocator, bytes) },
            .storage_keys => |keys| .{ .storage_keys = try allocator.dupe(u256, keys) },
            else => value,
        };
    }
};

pub const MVMemory = struct {
    const shard_count = 256;
    const filter_bits = 1 << 17;
    /// Columns of the reader index. A column is a bit set of transactions.
    const reader_columns = 1 << 14;

    allocator: std.mem.Allocator,
    shards: [shard_count]Shard,
    /// One bit per key hash that any transaction published in this block. A clear
    /// bit proves the key has no history, so most reads never take a shard lock.
    filter: [filter_bits / 64]std.atomic.Value(u64) = @splat(.init(0)),
    /// Reader index: bit `tx` of column `hash % reader_columns` is set once
    /// transaction `tx` read a key with that hash. A publication unions the
    /// columns of its keys to find the transactions it may invalidate.
    readers: []std.atomic.Value(u64) = &.{},
    /// Per-block bitset of transactions that published a `.reward` key (`len >= stride`).
    reward_writers: []std.atomic.Value(u64) = &.{},
    /// Words per column. Zero disables the index.
    stride: usize = 0,

    /// The allocator must support concurrent calls from independent shards.
    pub fn init(allocator: std.mem.Allocator) MVMemory {
        return .{ .allocator = allocator, .shards = @splat(.{ .arena = .init(allocator) }) };
    }

    /// Join all readers and writers before deinitialization.
    pub fn deinit(self: *MVMemory) void {
        for (&self.shards) |*part| {
            part.writers.deinit(self.allocator);
            part.histories.deinit(self.allocator);
            part.arena.deinit();
        }
        self.allocator.free(self.readers);
        self.allocator.free(self.reward_writers);
    }

    /// Forget every history and keep the tables and arenas for the next block
    /// of `rows` transactions. Join all readers and writers first.
    pub fn reset(self: *MVMemory, rows: usize) !void {
        const padded = std.math.add(usize, rows, 63) catch return error.OutOfMemory;
        const stride = padded / 64;
        const needed = std.math.mul(usize, stride, reader_columns) catch return error.OutOfMemory;
        if (self.readers.len < needed) {
            const grown = try self.allocator.alloc(std.atomic.Value(u64), needed);
            self.allocator.free(self.readers);
            self.readers = grown;
        }
        if (self.reward_writers.len < stride) {
            const grown = try self.allocator.alloc(std.atomic.Value(u64), stride);
            self.allocator.free(self.reward_writers);
            self.reward_writers = grown;
        }
        self.stride = stride;
        @memset(self.readers[0..needed], .init(0));
        @memset(self.reward_writers[0..stride], .init(0));
        for (&self.shards) |*part| {
            if (part.writers.count() != 0) part.writers.clearRetainingCapacity();
            if (part.histories.count() != 0) part.histories.clearRetainingCapacity();
            if (part.arena.state.used_list != null) _ = part.arena.reset(.retain_capacity);
        }
        for (&self.filter) |*word| word.store(0, .monotonic);
    }

    /// Record `reader` before it reads a key with this hash.
    pub fn note(self: *MVMemory, hash: u64, reader: u32) void {
        if (reader / 64 >= self.stride) return;
        const word = &self.readers[(hash % reader_columns) * self.stride + reader / 64];
        const bit = @as(u64, 1) << @intCast(reader % 64);
        if (word.load(.monotonic) & bit == 0) _ = word.fetchOr(bit, .seq_cst);
    }

    /// Add to `mask` every transaction a change of `key` may invalidate.
    pub fn affects(self: *const MVMemory, key: Key, hash: u64, mask: []u64) void {
        self.readersOf(hash, mask);
        switch (key) {
            .account => self.readersOf(account_scan, mask),
            .reward => self.readersOf(reward_scan, mask),
            .storage_keys => |range| self.readersOf(storageScanHash(range.addr), mask),
            else => {},
        }
    }

    /// Add every transaction that may have read a key with this hash to `mask`.
    pub fn readersOf(self: *const MVMemory, hash: u64, mask: []u64) void {
        const column = self.readers[(hash % reader_columns) * self.stride ..][0..@min(self.stride, mask.len)];
        for (column, mask[0..column.len]) |*word, *out| out.* |= word.load(.seq_cst);
    }

    fn shard(self: *MVMemory, hash: u64) *Shard {
        return &self.shards[(hash >> 40) % shard_count];
    }

    // All range histories for an address share the lock protecting its head.
    fn historyShard(self: *MVMemory, key: Key, hash: u64) *Shard {
        return self.shard(if (key == .storage_keys) storageScanHash(key.storage_keys.addr) else hash);
    }

    pub fn storageWriters(self: *MVMemory, addr: [20]u8) ?*const StorageWriter {
        const part = self.shard(storageScanHash(addr));
        part.lock();
        defer part.mutex.unlock();
        return part.writers.get(addr);
    }

    fn published(self: *const MVMemory, hash: u64) bool {
        const bit = (hash >> 20) % filter_bits;
        return self.filter[bit / 64].load(.seq_cst) & (@as(u64, 1) << @intCast(bit % 64)) != 0;
    }

    pub fn read(self: *MVMemory, key: Key, reader: u32) Read {
        return self.readHashed(key, hashKey(key), reader);
    }

    pub fn readHashed(self: *MVMemory, key: Key, hash: u64, reader: u32) Read {
        if (!self.published(hash)) return .base;
        const part = self.historyShard(key, hash);
        part.lock();
        defer part.mutex.unlock();
        const history = part.histories.getAdapted(key, Hashed{ .hash_value = hash }) orelse return .base;
        const pos = std.sort.partitionPoint(Entry, history.items, reader, Entry.precedes);
        if (pos == 0) return .base;
        const entry = history.items[pos - 1];
        invariant.assert(entry.version.tx_idx < reader, "MVMemory.readHashed: reader saw own or future write");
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
        return self.putHashed(key, hashKey(key), version, value);
    }

    pub fn putHashed(self: *MVMemory, key: Key, hash: u64, version: Version, value: Value) !void {
        if (std.meta.activeTag(key) != std.meta.activeTag(value)) return error.InvalidVersionValue;
        const part = self.historyShard(key, hash);
        part.lock();
        defer part.mutex.unlock();
        const result = try part.histories.getOrPutAdapted(self.allocator, key, Hashed{ .hash_value = hash });
        if (!result.found_existing) {
            result.key_ptr.* = key;
            result.value_ptr.* = .empty;
        }
        errdefer if (!result.found_existing) {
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
        if (!replace) try history.ensureUnusedCapacity(part.arena.allocator(), 1);
        const entry = Entry{ .version = version, .value = try part.persist(value) };
        if (!result.found_existing and key == .storage_keys) {
            const node = try part.arena.allocator().create(StorageWriter);
            const head = try part.writers.getOrPut(self.allocator, key.storage_keys.addr);
            node.* = .{ .tx_idx = key.storage_keys.tx_idx, .previous = if (head.found_existing) head.value_ptr.* else null };
            head.value_ptr.* = node;
        }
        if (replace) history.items[pos] = entry else history.insertAssumeCapacity(pos, entry);
        invariant.assert(pos == 0 or history.items[pos - 1].version.tx_idx < version.tx_idx, "MVMemory.put: unsorted");
        // Readers that miss this bit read the state before this publication. The
        // scheduler validates them again once the writer has finished.
        // seq_cst pairs with note() and readersOf() to prevent store-buffering
        // between filter and readers on weak memory models.
        const bit = (hash >> 20) % filter_bits;
        _ = self.filter[bit / 64].fetchOr(@as(u64, 1) << @intCast(bit % 64), .seq_cst);
        switch (key) {
            .reward => |tx_idx| if (tx_idx / 64 < self.stride) {
                const word = &self.reward_writers[tx_idx / 64];
                const b = @as(u64, 1) << @intCast(tx_idx % 64);
                if (word.load(.acquire) & b == 0) _ = word.fetchOr(b, .seq_cst);
            },
            else => {},
        }
    }

    pub fn estimate(self: *MVMemory, key: Key, version: Version) void {
        self.invalidate(key, hashKey(key), version, false);
    }

    pub fn remove(self: *MVMemory, key: Key, version: Version) void {
        self.invalidate(key, hashKey(key), version, true);
    }

    /// Turn a published value into an estimate, or withdraw it when `discard`.
    pub fn invalidate(self: *MVMemory, key: Key, hash: u64, version: Version, discard: bool) void {
        const part = self.historyShard(key, hash);
        part.lock();
        defer part.mutex.unlock();
        const history = part.histories.getPtrAdapted(key, Hashed{ .hash_value = hash }) orelse return;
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
    memory.note(hashKey(key), 70);
    try memory.reset(100);
    try std.testing.expectEqual(Read.base, memory.read(key, 4));
    var mask: [2]u64 = @splat(0);
    memory.note(hashKey(key), 3);
    memory.note(hashKey(key), 70);
    memory.note(hashKey(key), 500);
    memory.readersOf(hashKey(key), &mask);
    try std.testing.expectEqualSlices(u64, &.{ 1 << 3, 1 << 6 }, &mask);
    try memory.put(key, early, .{ .storage = 23 });
    try std.testing.expectEqual(@as(u256, 23), memory.read(key, 4).value.value.storage);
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

test "Block-STM storage index remains consistent after allocation failure" {
    const Scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var memory = MVMemory.init(allocator);
            defer memory.deinit();
            var set: WriteSet = .{};
            defer set.deinit(allocator);
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const addr: [20]u8 = @splat(0x68);
            const slot: Key = .{ .storage = .{ .addr = addr, .slot = 7 } };
            set.write(allocator, slot, hashKey(slot), .{ .storage = 3 }) catch |err| {
                try std.testing.expectEqual(0, set.writes.items.len);
                try std.testing.expectEqual(0, set.latest.count());
                try std.testing.expectEqual(0, set.slots.count());
                return err;
            };
            try set.indexSlots(allocator, arena.allocator(), 1);
            const range: Key = .{ .storage_keys = .{ .addr = addr, .tx_idx = 1 } };
            set.publish(&memory, .{ .tx_idx = 1, .incarnation = 0 }, &.{}) catch |err| {
                try std.testing.expect(memory.storageWriters(addr) == null);
                try std.testing.expectEqual(Read.base, memory.read(range, 2));
                return err;
            };
            try std.testing.expectEqual(1, memory.storageWriters(addr).?.tx_idx);
            try std.testing.expectEqualSlices(u256, &.{7}, memory.read(range, 2).value.value.storage_keys);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scenario.run, .{});
}
