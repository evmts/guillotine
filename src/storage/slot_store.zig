//! Storage slots of one database layer, with an intrusive per-address index.
//!
//! Entries live in chunked dense blocks (`Entry = { value, key, next }`):
//! chunk 0 grows geometrically (`16 -> 64 -> ... -> 32,768`), and every
//! subsequent chunk holds `32,768` entries (`3.0 MiB`, huge-page eligible and
//! unmapped on `deinit`). Once chunk 0 reaches `32,768`, existing `*u256`
//! entry pointers never move again even when the hash index rehashes.
//!
//! The open-addressed hash index packs a 7-bit fingerprint and a 25-bit entry
//! index into a single `u32` bucket (`4 MiB` at 1M capacity, fitting in L3):
//! `0` is empty, `1` is a tombstone, and occupied buckets carry `fp7 in 1..127`
//! in bits `25..31`. `index` holds a single 8-byte `{ head, non_zero }` header
//! per address with zero per-account heap allocations.
//!
//! Overwriting a slot the store already holds is the hot SSTORE path. It probes
//! the index once, never allocates and cannot fail; `index` is touched only
//! when the write flips the slot between zero and non-zero.
//!
//! `restore` undoes a `put`. It never allocates and cannot fail, provided
//! writes are undone newest first: a key leaves the store only when the `put`
//! that introduced it is undone, and capacity never shrinks, so re-inserting a
//! key reuses the freed entry slot and tombstone bucket that already exist.

const std = @import("std");
const invariant = @import("../internal/invariant.zig");
const slot_hash = @import("slot_hash.zig");
const slot_key = @import("slot_key.zig");

/// Key of one storage slot: the owning address and the slot number, packed
/// into 52 bytes (`slot_key.zig`).
pub const SlotKey = slot_key.SlotKey;

/// Hash-map context for tables keyed by `SlotKey`. Uses the shared slot hash.
pub const SlotKeyContext = struct {
    pub fn hash(_: @This(), key: SlotKey) u64 {
        return key.hash();
    }
    pub fn eql(_: @This(), a: SlotKey, b: SlotKey) bool {
        return a.eql(b);
    }
};

/// Adapted context for a `SlotKey` lookup whose hash the caller already has.
pub const PrehashedSlot = slot_hash.Prehashed(SlotKey.eql);

pub const SlotStore = struct {
    const chunk_shift: u5 = 15;
    const chunk_size: u32 = 1 << chunk_shift;
    const chunk_mask: u32 = chunk_size - 1;
    const inline_chunks: usize = 32; // Covers 1,048,576 entries with zero indirection.
    const initial_chunk0_cap: u32 = 16;
    const initial_table_cap: u32 = 16;
    const fp_shift: u5 = 25;
    const idx_mask: u32 = (@as(u32, 1) << fp_shift) - 1;
    const fp_mask: u32 = ~idx_mask;
    const max_entries: u32 = idx_mask; // 33,554,431 entries (~3.0 GiB)
    const none: u32 = std.math.maxInt(u32);
    const bucket_empty: u32 = 0;
    const bucket_tombstone: u32 = 1;

    const Entry = struct {
        value: u256,
        key: SlotKey,
        next: u32,
    };

    const AccountSlots = struct {
        head: u32 = none,
        non_zero: u32 = 0,
    };

    const AddressContext = struct {
        pub fn hash(_: @This(), address: [20]u8) u64 {
            return std.hash_map.hashString(&address);
        }
        pub fn eql(_: @This(), a: [20]u8, b: [20]u8) bool {
            return slot_key.bytesEqual(20, &a, &b);
        }
    };

    const Index = std.HashMap([20]u8, AccountSlots, AddressContext, std.hash_map.default_max_load_percentage);

    table: ?[*]u32 = null,
    table_cap: u32 = 0,
    available: u32 = 0,
    chunk_ptrs: [inline_chunks][*]Entry = undefined,
    overflow_chunks: std.ArrayList([*]Entry) = .empty,
    chunk_count: u32 = 0,
    chunk0_cap: u32 = 0,
    entries_len: u32 = 0,
    entry_count: u32 = 0,
    free_head: u32 = none,
    index: Index,
    allocator: std.mem.Allocator,
    /// True once a key has entered the store since it was created or last
    /// cleared. A store that is not dirty holds nothing and has no tombstones,
    /// so clearing it would only rewrite untouched metadata.
    dirty: bool = false,
    /// 1-entry cache for the most recently indexed contract address.
    last_index_addr: [20]u8 = @splat(0),
    last_index_account: ?*AccountSlots = null,
    last_index_cap: usize = 0,

    pub const EntryView = struct {
        key_ptr: *const SlotKey,
        value_ptr: *u256,
    };

    pub const Iterator = struct {
        store: *const SlotStore,
        pos: u32 = 0,

        pub fn next(self: *Iterator) ?EntryView {
            const cap = self.store.table_cap;
            if (cap == 0) return null;
            const buckets = self.store.table.?;
            while (self.pos < cap) {
                const b = buckets[self.pos];
                self.pos += 1;
                if (b >= (@as(u32, 1) << fp_shift)) {
                    const entry = self.store.entryPtr(b & idx_mask);
                    return .{ .key_ptr = &entry.key, .value_ptr = &entry.value };
                }
            }
            return null;
        }
    };

    pub const AccountSlot = struct {
        key: u256,
        value: u256,
    };

    pub const AccountIterator = struct {
        store: *const SlotStore,
        cur: u32,

        pub fn next(self: *AccountIterator) ?AccountSlot {
            if (self.cur == none) return null;
            const entry = self.store.entryPtr(self.cur);
            self.cur = entry.next;
            return .{ .key = entry.key.key, .value = entry.value };
        }
    };

    pub const PutResult = struct {
        previous: ?u256,
        ptr: *u256,
        reallocated: bool,
    };

    pub fn init(allocator: std.mem.Allocator) SlotStore {
        return .{ .index = Index.init(allocator), .allocator = allocator };
    }

    pub fn deinit(self: *SlotStore) void {
        if (self.chunk_count > 0) {
            self.allocator.free(self.chunk_ptrs[0][0..self.chunk0_cap]);
            const inline_used = @min(@as(usize, self.chunk_count), inline_chunks);
            for (1..inline_used) |ci| {
                self.allocator.free(self.chunk_ptrs[ci][0..chunk_size]);
            }
            for (self.overflow_chunks.items) |chunk| {
                self.allocator.free(chunk[0..chunk_size]);
            }
        }
        self.overflow_chunks.deinit(self.allocator);
        if (self.table) |ptr| self.allocator.free(ptr[0..self.table_cap]);
        self.index.deinit();
    }

    inline fn fpTag(hash: u64) u32 {
        const top7: u32 = @truncate(hash >> 57);
        const nz: u32 = if (top7 == 0) 1 else top7;
        return nz << fp_shift;
    }

    inline fn maxLoad(cap: u32) u32 {
        return @intCast((@as(u64, cap) * 4) / 5);
    }

    inline fn chunkAt(self: *const SlotStore, ci: usize) [*]Entry {
        if (ci < inline_chunks) {
            @branchHint(.likely);
            return self.chunk_ptrs[ci];
        }
        return self.overflow_chunks.items[ci - inline_chunks];
    }

    inline fn entryPtr(self: *const SlotStore, idx: u32) *Entry {
        return &self.chunkAt(idx >> chunk_shift)[idx & chunk_mask];
    }

    inline fn entryCapacity(self: *const SlotStore) u32 {
        if (self.chunk_count == 0) return 0;
        return self.chunk0_cap + (self.chunk_count - 1) * chunk_size;
    }

    inline fn findBucket(self: *const SlotStore, key: SlotKey, hash: u64) ?u32 {
        const cap = self.table_cap;
        if (cap == 0) return null;
        const mask = cap - 1;
        const tag = fpTag(hash);
        const buckets = self.table.?;
        var pos: u32 = @truncate(hash & mask);
        var steps: u32 = 0;
        while (steps < cap) : (steps += 1) {
            const b = buckets[pos];
            if (b == bucket_empty) return null;
            if ((b & fp_mask) == tag) {
                const entry = self.entryPtr(b & idx_mask);
                if (entry.key.eql(key)) return pos;
            }
            pos = (pos + 1) & mask;
        }
        return null;
    }

    fn insertBucket(self: *SlotStore, hash: u64, entry_idx: u32) void {
        const cap = self.table_cap;
        if (cap == 0) return;
        const mask = cap - 1;
        const buckets = self.table.?;
        const packed_bucket = fpTag(hash) | entry_idx;
        var pos: u32 = @truncate(hash & mask);
        var steps: u32 = 0;
        while (steps < cap) : (steps += 1) {
            const b = buckets[pos];
            if (b <= bucket_tombstone) {
                if (b == bucket_empty and self.available > 0) self.available -= 1;
                buckets[pos] = packed_bucket;
                return;
            }
            pos = (pos + 1) & mask;
        }
    }

    fn rehash(self: *SlotStore, new_cap: u32) std.mem.Allocator.Error!void {
        const new_buckets = try self.allocator.alloc(u32, new_cap);
        @memset(new_buckets, bucket_empty);

        if (self.table) |old_ptr| {
            const old_cap = self.table_cap;
            const mask = new_cap - 1;
            for (old_ptr[0..old_cap]) |b| {
                if (b <= bucket_tombstone) continue;
                const idx = b & idx_mask;
                const hash = self.entryPtr(idx).key.hash();
                var pos: u32 = @truncate(hash & mask);
                while (new_buckets[pos] != bucket_empty) pos = (pos + 1) & mask;
                new_buckets[pos] = b;
            }
            self.allocator.free(old_ptr[0..old_cap]);
        }
        self.table = new_buckets.ptr;
        self.table_cap = new_cap;
        self.available = maxLoad(new_cap) - self.entry_count;
    }

    fn ensureTableCapacity(self: *SlotStore) std.mem.Allocator.Error!void {
        if (self.available > 0) return;
        const new_cap: u32 = if (self.table_cap == 0)
            initial_table_cap
        else if (@as(u64, self.entry_count) * 100 < @as(u64, self.table_cap) * 40)
            self.table_cap
        else
            std.math.mul(u32, self.table_cap, 2) catch return error.OutOfMemory;
        try self.rehash(new_cap);
    }

    fn ensureEntryCapacity(self: *SlotStore) std.mem.Allocator.Error!bool {
        if (self.free_head != none or self.entries_len < self.entryCapacity()) return false;
        if (self.chunk_count == 0) {
            const buf = try self.allocator.alloc(Entry, initial_chunk0_cap);
            self.chunk_ptrs[0] = buf.ptr;
            self.chunk_count = 1;
            self.chunk0_cap = initial_chunk0_cap;
            return false;
        }
        if (self.chunk0_cap < chunk_size) {
            const new_cap = @min(self.chunk0_cap * 4, chunk_size);
            const old_slice = self.chunk_ptrs[0][0..self.chunk0_cap];
            const new_buf = try self.allocator.alloc(Entry, new_cap);
            @memcpy(new_buf[0..self.entries_len], old_slice[0..self.entries_len]);
            self.allocator.free(old_slice);
            self.chunk_ptrs[0] = new_buf.ptr;
            self.chunk0_cap = new_cap;
            return true;
        }
        if (self.entries_len >= max_entries - chunk_size) return error.OutOfMemory;
        if (self.chunk_count >= inline_chunks) {
            try self.overflow_chunks.ensureUnusedCapacity(self.allocator, 1);
            const buf = try self.allocator.alloc(Entry, chunk_size);
            self.overflow_chunks.appendAssumeCapacity(buf.ptr);
        } else {
            const buf = try self.allocator.alloc(Entry, chunk_size);
            self.chunk_ptrs[self.chunk_count] = buf.ptr;
        }
        self.chunk_count += 1;
        return false;
    }

    inline fn allocEntryIndex(self: *SlotStore) ?u32 {
        if (self.free_head != none) {
            const idx = self.free_head;
            self.free_head = self.entryPtr(idx).next;
            return idx;
        }
        if (self.entries_len >= self.entryCapacity() or self.entries_len >= max_entries) return null;
        const idx = self.entries_len;
        self.entries_len += 1;
        return idx;
    }

    /// Deep copy. The copy shares nothing with `self`.
    pub fn clone(self: *const SlotStore) std.mem.Allocator.Error!SlotStore {
        var copy = SlotStore.init(self.allocator);
        errdefer copy.deinit();
        copy.index = try self.index.clone();
        if (self.table) |ptr| {
            const dup = try self.allocator.dupe(u32, ptr[0..self.table_cap]);
            copy.table = dup.ptr;
            copy.table_cap = self.table_cap;
            copy.available = self.available;
        }
        if (self.chunk_count > 0) {
            const c0 = try self.allocator.alloc(Entry, self.chunk0_cap);
            const valid0 = @min(self.entries_len, self.chunk0_cap);
            @memcpy(c0[0..valid0], self.chunk_ptrs[0][0..valid0]);
            copy.chunk_ptrs[0] = c0.ptr;
            copy.chunk0_cap = self.chunk0_cap;
            copy.chunk_count = 1;
            if (self.chunk_count > inline_chunks) {
                try copy.overflow_chunks.ensureTotalCapacity(self.allocator, self.chunk_count - inline_chunks);
            }
            for (1..self.chunk_count) |ci| {
                const buf = try self.allocator.alloc(Entry, chunk_size);
                const start = ci * chunk_size;
                const valid = if (self.entries_len > start) @min(self.entries_len - start, chunk_size) else 0;
                @memcpy(buf[0..valid], self.chunkAt(ci)[0..valid]);
                if (ci < inline_chunks) {
                    copy.chunk_ptrs[ci] = buf.ptr;
                } else {
                    copy.overflow_chunks.appendAssumeCapacity(buf.ptr);
                }
                copy.chunk_count += 1;
            }
        }
        copy.entries_len = self.entries_len;
        copy.entry_count = self.entry_count;
        copy.free_head = self.free_head;
        copy.dirty = self.dirty;
        invariant.assert(copy.entry_count == self.entry_count, "SlotStore.clone: slot count mismatch");
        invariant.assert(copy.index.count() == self.index.count(), "SlotStore.clone: index count mismatch");
        return copy;
    }

    /// Drop every slot while retaining allocated chunks and table capacity.
    /// A store that no key has entered since the last clear is left untouched in O(1).
    pub fn clearRetainingCapacity(self: *SlotStore) void {
        if (!self.dirty and self.entry_count == 0 and self.index.count() == 0) return;
        if (self.table) |ptr| {
            @memset(ptr[0..self.table_cap], bucket_empty);
            self.available = maxLoad(self.table_cap);
        }
        self.entries_len = 0;
        self.entry_count = 0;
        self.free_head = none;
        self.last_index_account = null;
        self.index.clearRetainingCapacity();
        self.dirty = false;
        invariant.assert(self.entry_count == 0 and self.index.count() == 0, "SlotStore.clear: maps not empty");
    }

    /// The value held for `key`, or null when the store has no entry for it.
    pub fn get(self: *const SlotStore, key: SlotKey) ?u256 {
        return self.getHashed(key, key.hash());
    }

    /// `get` for a caller that already has `key.hash()`.
    pub fn getHashed(self: *const SlotStore, key: SlotKey, hash: u64) ?u256 {
        const pos = self.findBucket(key, hash) orelse return null;
        return self.entryPtr(self.table.?[pos] & idx_mask).value;
    }

    /// Mutable pointer to an existing slot entry when present in this store.
    pub inline fn getPtrHashed(self: *SlotStore, key: SlotKey, hash: u64) ?*u256 {
        const pos = self.findBucket(key, hash) orelse return null;
        return &self.entryPtr(self.table.?[pos] & idx_mask).value;
    }

    /// True when the store has an entry for `key`, zero-valued or not.
    pub fn contains(self: *const SlotStore, key: SlotKey) bool {
        return self.findBucket(key, key.hash()) != null;
    }

    /// Number of slots held, zero-valued ones included.
    pub fn count(self: *const SlotStore) usize {
        return self.entry_count;
    }

    /// Iterates every slot held, in no particular order.
    pub fn iterator(self: *const SlotStore) Iterator {
        return .{ .store = self };
    }

    inline fn findAccountIndexConst(self: *const SlotStore, address: [20]u8) ?*const AccountSlots {
        if (self.last_index_account) |acct| {
            if (self.last_index_cap == self.index.capacity() and slot_key.bytesEqual(20, &self.last_index_addr, &address)) {
                return acct;
            }
        }
        return self.index.getPtr(address);
    }

    inline fn findAccountIndex(self: *SlotStore, address: [20]u8) ?*AccountSlots {
        if (self.last_index_account) |acct| {
            if (self.last_index_cap == self.index.capacity() and slot_key.bytesEqual(20, &self.last_index_addr, &address)) {
                return acct;
            }
        }
        const acct = self.index.getPtr(address) orelse return null;
        self.last_index_addr = address;
        self.last_index_account = acct;
        self.last_index_cap = self.index.capacity();
        return acct;
    }

    /// Iterates every `(key, value)` held for `address`, zero-valued ones included.
    /// Overwriting existing slots during iteration leaves the chain untouched.
    pub fn accountIterator(self: *const SlotStore, address: [20]u8) AccountIterator {
        const account = self.findAccountIndexConst(address) orelse return .{ .store = self, .cur = none };
        return .{ .store = self, .cur = account.head };
    }

    /// Number of slots held for `address`, zero-valued ones included.
    pub fn keyCount(self: *const SlotStore, address: [20]u8) usize {
        var total: usize = 0;
        var it = self.accountIterator(address);
        while (it.next() != null) total += 1;
        return total;
    }

    /// Number of slots held for `address` whose value is not zero.
    pub fn nonZeroCount(self: *const SlotStore, address: [20]u8) usize {
        const account = self.findAccountIndexConst(address) orelse return 0;
        invariant.assert(account.non_zero == 0 or account.head != none, "SlotStore.nonZeroCount: non_zero > 0 with empty list");
        invariant.assert(account.non_zero <= self.entry_count, "SlotStore.nonZeroCount: non_zero > entry_count");
        return account.non_zero;
    }

    /// Store `value` under `key` and return what the store held before (null:
    /// no entry). On error the store is unchanged.
    pub fn put(self: *SlotStore, key: SlotKey, value: u256) std.mem.Allocator.Error!?u256 {
        return self.putHashed(key, key.hash(), value);
    }

    inline fn getOrPutAccountIndex(self: *SlotStore, address: [20]u8) std.mem.Allocator.Error!*AccountSlots {
        if (self.last_index_account) |acct| {
            if (self.last_index_cap == self.index.capacity() and slot_key.bytesEqual(20, &self.last_index_addr, &address)) {
                return acct;
            }
        }
        const entry = try self.index.getOrPut(address);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        self.last_index_addr = address;
        self.last_index_account = entry.value_ptr;
        self.last_index_cap = self.index.capacity();
        return entry.value_ptr;
    }

    pub fn putHashedWithPtr(self: *SlotStore, key: SlotKey, hash: u64, value: u256) std.mem.Allocator.Error!PutResult {
        if (self.findBucket(key, hash)) |pos| {
            const held = &self.entryPtr(self.table.?[pos] & idx_mask).value;
            const previous = held.*;
            held.* = value;
            if ((previous == 0) != (value == 0)) {
                @branchHint(.cold);
                @call(.never_inline, adjustNonZero, .{ self, key.address, previous, value });
            }
            return .{ .previous = previous, .ptr = held, .reallocated = false };
        }
        return @call(.never_inline, putNewHashedWithPtr, .{ self, key, hash, value });
    }

    /// Insert a slot the caller already proved absent from this store (`read_storage_entry_hashed`
    /// returned `slot_ptr == null`), avoiding a redundant lookup probe before `getOrPutAdapted`.
    pub fn putAbsentHashedWithPtr(self: *SlotStore, key: SlotKey, hash: u64, value: u256) std.mem.Allocator.Error!PutResult {
        return putNewHashedWithPtr(self, key, hash, value);
    }

    fn putNewHashedWithPtr(self: *SlotStore, key: SlotKey, hash: u64, value: u256) std.mem.Allocator.Error!PutResult {
        @branchHint(.cold);
        try self.ensureTableCapacity();
        const account = try self.getOrPutAccountIndex(key.address);
        const reallocated = try self.ensureEntryCapacity();

        self.dirty = true;
        const idx = self.allocEntryIndex() orelse return error.OutOfMemory;
        const entry = self.entryPtr(idx);
        entry.* = .{ .value = value, .key = key, .next = account.head };
        account.head = idx;
        if (value != 0) account.non_zero += 1;
        self.insertBucket(hash, idx);
        self.entry_count += 1;
        return .{ .previous = null, .ptr = &entry.value, .reallocated = reallocated };
    }

    pub fn putHashed(self: *SlotStore, key: SlotKey, hash: u64, value: u256) std.mem.Allocator.Error!?u256 {
        if (self.findBucket(key, hash)) |pos| {
            const held = &self.entryPtr(self.table.?[pos] & idx_mask).value;
            const previous = held.*;
            held.* = value;
            if ((previous == 0) != (value == 0)) {
                @branchHint(.cold);
                @call(.never_inline, adjustNonZero, .{ self, key.address, previous, value });
            }
            return previous;
        }
        const res = try @call(.never_inline, putNewHashedWithPtr, .{ self, key, hash, value });
        return res.previous;
    }

    /// Keep the per-address non-zero count exact for a held slot that changed
    /// from `before` to `after`. Reads the index only when zero-ness changed.
    fn adjustNonZero(self: *SlotStore, address: [20]u8, before: u256, after: u256) void {
        if ((before == 0) == (after == 0)) return;
        const account = self.findAccountIndex(address) orelse return;
        if (after != 0) {
            account.non_zero += 1;
        } else {
            account.non_zero -= 1;
        }
    }

    fn unlinkAccountEntry(self: *SlotStore, account: *AccountSlots, target_idx: u32) void {
        if (account.head == target_idx) {
            account.head = self.entryPtr(target_idx).next;
            return;
        }
        var prev_idx = account.head;
        while (prev_idx != none) {
            const prev = self.entryPtr(prev_idx);
            if (prev.next == target_idx) {
                prev.next = self.entryPtr(target_idx).next;
                return;
            }
            prev_idx = prev.next;
        }
    }

    /// Undo a `put` of `key` that returned `previous`. See the module comment
    /// for why this cannot fail.
    pub fn restore(self: *SlotStore, key: SlotKey, previous: ?u256) void {
        self.restoreHashed(key, key.hash(), previous);
    }

    /// Like `restore`, using a precomputed `slot_hash` from the undo log to avoid
    /// re-hashing 52-byte slot keys during rollbacks.
    pub fn restoreHashed(self: *SlotStore, key: SlotKey, hash: u64, previous: ?u256) void {
        const value = previous orelse {
            const pos = self.findBucket(key, hash) orelse return;
            const account = self.findAccountIndex(key.address) orelse return;
            const idx = self.table.?[pos] & idx_mask;
            const entry = self.entryPtr(idx);
            self.table.?[pos] = bucket_tombstone;
            self.entry_count -= 1;
            if (entry.value != 0) account.non_zero -= 1;
            self.unlinkAccountEntry(account, idx);
            entry.next = self.free_head;
            self.free_head = idx;
            return;
        };
        if (self.findBucket(key, hash)) |pos| {
            const current = &self.entryPtr(self.table.?[pos] & idx_mask).value;
            const before = current.*;
            current.* = value;
            if ((before == 0) != (value == 0)) {
                const account = self.findAccountIndex(key.address) orelse return;
                if (value != 0) account.non_zero += 1 else account.non_zero -= 1;
            }
            return;
        }
        const account = self.findAccountIndex(key.address) orelse return;
        const idx = self.allocEntryIndex() orelse return;
        const entry = self.entryPtr(idx);
        entry.* = .{ .value = value, .key = key, .next = account.head };
        account.head = idx;
        self.insertBucket(hash, idx);
        self.entry_count += 1;
        if (value != 0) account.non_zero += 1;
    }
};

const testing = std.testing;

test {
    _ = @import("slot_key.zig");
}

test "SlotStore put indexes keys per address" {
    var store = SlotStore.init(testing.allocator);
    defer store.deinit();
    const a = @as([20]u8, @splat(0xA1));
    const b = @as([20]u8, @splat(0xB2));

    try testing.expectEqual(@as(?u256, null), try store.put(.{ .address = a, .key = 1 }, 10));
    try testing.expectEqual(@as(?u256, null), try store.put(.{ .address = a, .key = 2 }, 0));
    try testing.expectEqual(@as(?u256, null), try store.put(.{ .address = b, .key = 1 }, 30));
    try testing.expectEqual(@as(?u256, 10), try store.put(.{ .address = a, .key = 1 }, 11));

    try testing.expectEqual(@as(usize, 3), store.count());
    try testing.expectEqual(@as(usize, 2), store.keyCount(a));
    try testing.expectEqual(@as(usize, 1), store.keyCount(b));
    try testing.expectEqual(@as(usize, 0), store.keyCount(@as([20]u8, @splat(0))));
    try testing.expectEqual(@as(?u256, 11), store.get(.{ .address = a, .key = 1 }));

    try testing.expectEqual(@as(?u256, 11), try store.put(.{ .address = a, .key = 1 }, 0));
    try testing.expectEqual(@as(usize, 2), store.keyCount(a));
    try testing.expect(store.contains(.{ .address = a, .key = 1 }));
}

test "SlotStore restore undoes puts newest first and out of order" {
    var store = SlotStore.init(testing.allocator);
    defer store.deinit();
    const a = @as([20]u8, @splat(0xA1));
    const key = SlotKey{ .address = a, .key = 7 };

    const first = try store.put(key, 5);
    const second = try store.put(key, 0);
    const other = try store.put(.{ .address = a, .key = 8 }, 9);

    store.restore(.{ .address = a, .key = 8 }, other);
    try testing.expectEqual(@as(usize, 1), store.keyCount(a));
    try testing.expectEqual(@as(?u256, 0), store.get(key));

    store.restore(key, second);
    try testing.expectEqual(@as(?u256, 5), store.get(key));

    store.restore(key, first);
    try testing.expectEqual(@as(?u256, null), store.get(key));
    try testing.expectEqual(@as(usize, 0), store.keyCount(a));
    try testing.expectEqual(@as(usize, 0), store.count());

    _ = try store.put(.{ .address = a, .key = 1 }, 10);
    _ = try store.put(.{ .address = a, .key = 2 }, 20);
    _ = try store.put(.{ .address = a, .key = 3 }, 30);
    store.restore(.{ .address = a, .key = 1 }, null);
    try testing.expectEqual(@as(usize, 2), store.keyCount(a));
    try testing.expectEqual(@as(usize, 2), store.nonZeroCount(a));
    store.restore(.{ .address = a, .key = 1 }, 10);
    try testing.expectEqual(@as(usize, 3), store.keyCount(a));
    try testing.expectEqual(@as(?u256, 10), store.get(.{ .address = a, .key = 1 }));
}

test "SlotStore clone is independent and carries the index" {
    var store = SlotStore.init(testing.allocator);
    defer store.deinit();
    const a = @as([20]u8, @splat(0xA1));
    _ = try store.put(.{ .address = a, .key = 1 }, 10);

    var copy = try store.clone();
    defer copy.deinit();
    _ = try store.put(.{ .address = a, .key = 2 }, 20);
    _ = try store.put(.{ .address = a, .key = 1 }, 0);

    try testing.expectEqual(@as(usize, 1), copy.keyCount(a));
    try testing.expectEqual(@as(?u256, 10), copy.get(.{ .address = a, .key = 1 }));
    try testing.expectEqual(@as(usize, 2), store.keyCount(a));
    try testing.expectEqual(@as(?u256, 0), store.get(.{ .address = a, .key = 1 }));
}

test "SlotStore clearRetainingCapacity empties slots and index" {
    var store = SlotStore.init(testing.allocator);
    defer store.deinit();
    const a = @as([20]u8, @splat(0xA1));
    _ = try store.put(.{ .address = a, .key = 1 }, 10);

    store.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 0), store.count());
    try testing.expectEqual(@as(usize, 0), store.keyCount(a));

    _ = try store.put(.{ .address = a, .key = 3 }, 4);
    try testing.expectEqual(@as(usize, 1), store.keyCount(a));
    try testing.expectEqual(@as(?u256, 4), store.get(.{ .address = a, .key = 3 }));
}

test "SlotStore put leaves the store unchanged when allocation fails" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var store = SlotStore.init(failing.allocator());
    defer store.deinit();
    const a = @as([20]u8, @splat(0xA1));
    _ = try store.put(.{ .address = a, .key = 1 }, 10);

    var fail_index: usize = 0;
    while (fail_index < 8) : (fail_index += 1) {
        failing.fail_index = failing.alloc_index + fail_index;
        const key = SlotKey{ .address = @as([20]u8, @splat(@intCast(0x10 + fail_index))), .key = 99 };
        if (store.put(key, 1)) |_| break else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(?u256, null), store.get(key));
            try testing.expectEqual(@as(usize, 0), store.keyCount(key.address));
        }
    }
    try testing.expectEqual(@as(?u256, 10), store.get(.{ .address = a, .key = 1 }));
}

test "SlotStore counts non-zero slots per address through put and restore" {
    var store = SlotStore.init(testing.allocator);
    defer store.deinit();
    const a = @as([20]u8, @splat(0xA1));
    const b = @as([20]u8, @splat(0xB2));
    const key = SlotKey{ .address = a, .key = 7 };

    try testing.expectEqual(@as(usize, 0), store.nonZeroCount(a));
    const first = try store.put(key, 5);
    try testing.expectEqual(@as(usize, 1), store.nonZeroCount(a));
    const second = try store.put(key, 6);
    try testing.expectEqual(@as(usize, 1), store.nonZeroCount(a));
    const third = try store.put(key, 0);
    try testing.expectEqual(@as(usize, 0), store.nonZeroCount(a));
    const zero_key = try store.put(.{ .address = a, .key = 8 }, 0);
    try testing.expectEqual(@as(usize, 0), store.nonZeroCount(a));
    _ = try store.put(.{ .address = b, .key = 7 }, 1);
    try testing.expectEqual(@as(usize, 1), store.nonZeroCount(b));

    store.restore(.{ .address = a, .key = 8 }, zero_key);
    try testing.expectEqual(@as(usize, 0), store.nonZeroCount(a));
    store.restore(key, third);
    try testing.expectEqual(@as(usize, 1), store.nonZeroCount(a));
    store.restore(key, second);
    try testing.expectEqual(@as(usize, 1), store.nonZeroCount(a));
    store.restore(key, first);
    try testing.expectEqual(@as(usize, 0), store.nonZeroCount(a));
    try testing.expectEqual(@as(usize, 0), store.keyCount(a));
    try testing.expectEqual(@as(usize, 1), store.nonZeroCount(b));
}

test "SlotStore overwrite of a held key never allocates" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var store = SlotStore.init(failing.allocator());
    defer store.deinit();
    const key = SlotKey{ .address = @as([20]u8, @splat(0xA1)), .key = 3 };
    _ = try store.put(key, 1);

    failing.fail_index = failing.alloc_index;
    const allocations = failing.allocations;
    var value: u256 = 0;
    while (value < 64) : (value += 1) {
        try testing.expectEqual(@as(?u256, if (value == 0) 1 else value - 1), try store.put(key, value));
    }
    try testing.expectEqual(allocations, failing.allocations);
    try testing.expectEqual(@as(usize, 1), store.nonZeroCount(key.address));
    try testing.expectEqual(@as(usize, 1), store.keyCount(key.address));
}

test "SlotStore hashed lookups, multi-chunk pointer stability, and tombstone rehash" {
    var store = SlotStore.init(testing.allocator);
    defer store.deinit();
    const addr = @as([20]u8, @splat(0x33));

    for (0..33_000) |i| {
        const key = SlotKey{ .address = addr, .key = i };
        const res = try store.putHashedWithPtr(key, key.hash(), i + 1);
        if (i >= 32_768) try testing.expect(!res.reallocated);
    }
    const pinned_key = SlotKey{ .address = addr, .key = 42 };
    const pinned_ptr = store.getPtrHashed(pinned_key, pinned_key.hash()).?;
    for (33_000..53_000) |i| {
        const key = SlotKey{ .address = addr, .key = i };
        const res = try store.putHashedWithPtr(key, key.hash(), i + 1);
        try testing.expect(!res.reallocated);
    }
    try testing.expectEqual(pinned_ptr, store.getPtrHashed(pinned_key, pinned_key.hash()).?);
    try testing.expectEqual(@as(u256, 43), pinned_ptr.*);
    try testing.expectEqual(@as(usize, 53_000), store.count());
    try testing.expectEqual(@as(usize, 53_000), store.keyCount(addr));

    var seen: usize = 0;
    var it = store.iterator();
    while (it.next()) |e| {
        try testing.expectEqual(e.key_ptr.key + 1, e.value_ptr.*);
        seen += 1;
    }
    try testing.expectEqual(@as(usize, 53_000), seen);

    var churn = SlotStore.init(testing.allocator);
    defer churn.deinit();
    for (0..200) |i| {
        const k = SlotKey{ .address = addr, .key = i };
        _ = try churn.put(k, 1);
        churn.restore(k, null);
    }
    try testing.expectEqual(@as(usize, 0), churn.count());
    try testing.expect(churn.table_cap <= 32);
}
