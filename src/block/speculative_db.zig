//! One Block-STM incarnation. Writes belong to this transaction until publication.
//! Reads survive CALL rollback because even reverted code can affect gas and control flow.
const std = @import("std");
const mv = @import("mv_memory.zig");
const store = @import("../storage/database.zig");
const Account = store.Account;
const Database = store.Database;
const Addr = [20]u8;
const Hash = [32]u8;
const Allocator = std.mem.Allocator;
const Slot = mv.Slot;
const slot_hash = @import("../storage/slot_hash.zig");
const code_pad = @import("../storage/code_pad.zig");
const SlotKey = @import("../storage/slot_store.zig").SlotKey;
const read_set = @import("read_set.zig");
const settle = @import("settle.zig");
const publication = @import("publication.zig");

pub const SpeculativeDb = struct {
    const Self = @This();
    pub const Error = Database.Error;
    /// Every slice `get_code` returns is followed by `code_pad.len` zero bytes:
    /// base code is stored that way, and `set_code` and `MVMemory` copy with the
    /// pad. Tier 0 then runs the code in place instead of copying it per frame.
    pub const code_has_stop_sentinel = true;
    const Snapshot = struct { id: u64, writes: usize, transient: usize, start: usize, reward: u256 };
    const Transient = struct { key: Slot, value: u256, prev: ?usize };
    /// One read: the version and value seen, and `hashKey` of its key.
    pub const Observed = struct { origin: ?mv.Version, value: ?mv.Value, hash: u64 };

    allocator: Allocator,
    memory: *mv.MVMemory,
    base: *const Database,
    tx_idx: u32,
    coinbase: Addr,
    arena: std.heap.ArenaAllocator,
    failure: ?anyerror = null,
    dependency: ?u32 = null,
    /// Word holding this transaction's alarm bit. A lower publication of a key
    /// this incarnation may have read sets the bit while it still executes.
    alarm: ?*std.atomic.Value(u64) = null,
    incarnation: u32 = 0,
    read_coinbase_balance: bool = false,
    /// Lowest tx_idx from which this incarnation summed coinbase rewards via the
    /// sparse `reward_writers` bitset (`maxInt` when no reward scan occurred).
    coinbase_reward_since: u32 = std.math.maxInt(u32),
    coinbase_reward: u256 = 0,
    /// Sum of the earlier tips at this incarnation's first beneficiary read.
    /// Later reads repeat it: a tip published in between then stays out of the
    /// read set, where validation finds it, instead of hiding the older balance.
    coinbase_tips: ?u256 = null,
    designators: std.AutoHashMapUnmanaged(Hash, Addr) = .empty,
    reads: mv.KeyMap(Observed) = .empty,
    overlay: mv.WriteSet = .{},
    transient: std.ArrayList(Transient) = .empty,
    transient_index: std.AutoHashMapUnmanaged(Slot, usize) = .empty,
    transient_start: usize = 0,
    snapshots: std.ArrayList(Snapshot) = .empty,
    next_id: u64 = 1,
    views: std.ArrayList(usize) = .empty,
    scanned_accounts: bool = false,
    wipe_addr: Addr = @splat(0),
    wipe_seen: ?Observed = null,
    root_accounts: std.AutoHashMapUnmanaged(Addr, void) = .empty,
    /// Freeze the first range observed per address until this incarnation ends.
    scanned_storage_addrs: std.AutoHashMapUnmanaged(Addr, ?*const mv.StorageWriter) = .empty,

    pub fn start(allocator: Allocator, memory: *mv.MVMemory, base: *const Database, tx_idx: u32, coinbase: Addr) Self {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .memory = memory,
            .base = base,
            .tx_idx = tx_idx,
            .coinbase = coinbase,
        };
    }

    /// Begin another incarnation in place. Tables and arenas keep their capacity.
    pub fn reset(self: *Self, memory: *mv.MVMemory, base: *const Database, tx_idx: u32, coinbase: Addr) void {
        self.root_accounts.clearRetainingCapacity();
        self.scanned_storage_addrs.clearRetainingCapacity();
        self.designators.clearRetainingCapacity();
        self.reads.clearRetainingCapacity();
        self.overlay.clear();
        self.transient.clearRetainingCapacity();
        self.transient_index.clearRetainingCapacity();
        self.snapshots.clearRetainingCapacity();
        self.views.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.memory = memory;
        self.base = base;
        self.tx_idx = tx_idx;
        self.coinbase = coinbase;
        self.failure = null;
        self.dependency = null;
        self.alarm = null;
        self.incarnation = 0;
        self.read_coinbase_balance = false;
        self.coinbase_reward_since = std.math.maxInt(u32);
        self.coinbase_reward = 0;
        self.coinbase_tips = null;
        self.transient_start = 0;
        self.next_id = 1;
        self.scanned_accounts = false;
        self.wipe_seen = null;
    }

    pub fn deinit(self: *Self) void {
        self.root_accounts.deinit(self.allocator);
        self.scanned_storage_addrs.deinit(self.allocator);
        self.designators.deinit(self.allocator);
        self.reads.deinit(self.allocator);
        self.overlay.deinit(self.allocator);
        self.transient.deinit(self.allocator);
        self.transient_index.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.views.deinit(self.allocator);
        self.arena.deinit();
    }

    pub fn note(self: *Self, err: anyerror) void {
        if (self.failure == null) self.failure = err;
    }

    /// Stop an incarnation whose earlier reads a lower publication replaced:
    /// `error.Stale` restarts it now, `error.Dependency` parks it on the writer.
    fn heed(self: *Self) Error!void {
        const word = self.alarm orelse return;
        const bit = @as(u64, 1) << @intCast(self.tx_idx % 64);
        if (word.load(.monotonic) & bit == 0) return;
        _ = word.fetchAnd(~bit, .seq_cst);
        switch (read_set.validate(self) catch |err| {
            self.note(err);
            return error.DatabaseCorrupted;
        }) {
            .valid => return,
            .invalid => self.note(error.Stale),
            .pending => |writer| {
                self.dependency = writer;
                self.note(error.Dependency);
            },
        }
        return error.DatabaseCorrupted;
    }

    pub fn observe(self: *Self, key: mv.Key) Error!Observed {
        return self.observeHashed(key, mv.hashKey(key));
    }

    fn observeHashed(self: *Self, key: mv.Key, hash: u64) Error!Observed {
        // A failed incarnation is discarded: unwind instead of reading on.
        if (self.failure != null) return error.DatabaseCorrupted;
        const context = mv.Hashed{ .hash_value = hash };
        if (self.reads.getAdapted(key, context)) |seen| return seen;
        try self.heed();
        // Join the reader index first: a publication that this read misses
        // then finds this transaction and has it validated again.
        self.memory.note(hash, self.tx_idx);
        const seen: Observed = switch (self.memory.readHashed(key, hash, self.tx_idx)) {
            .base => .{ .origin = null, .value = null, .hash = hash },
            .value => |v| .{ .origin = v.version, .value = v.value, .hash = hash },
            .estimate => |v| {
                self.dependency = v.tx_idx;
                // AuthorizationProcessor requires the concrete Database error set.
                // The scheduler checks failure first and parks this incarnation.
                self.note(error.Dependency);
                return error.DatabaseCorrupted;
            },
        };
        errdefer self.note(error.OutOfMemory);
        const slot = try self.reads.getOrPutAdapted(self.allocator, key, context);
        slot.key_ptr.* = key;
        slot.value_ptr.* = seen;
        return seen;
    }

    pub fn write(self: *Self, key: mv.Key, value: mv.Value) Error!void {
        return self.writeHashed(key, mv.hashKey(key), value);
    }

    fn writeHashed(self: *Self, key: mv.Key, hash: u64, value: mv.Value) Error!void {
        errdefer self.note(error.OutOfMemory);
        try self.overlay.write(self.allocator, key, hash, value);
    }

    pub fn baseAccount(self: *const Self, addr: Addr) ?Account {
        return self.base.find_account(addr);
    }

    pub fn get_account(self: *Self, addr: Addr) Error!?Account {
        const key: mv.Key = .{ .account = addr };
        const hash = mv.hashKey(key);
        const beneficiary = std.mem.eql(u8, &self.coinbase, &addr);
        if (beneficiary) self.read_coinbase_balance = true;
        const own = self.overlay.local(key, hash);
        var account: ?Account = null;
        var rewards = self.coinbase_reward;
        if (own) |v| {
            account = v.account;
        } else {
            const seen = try self.observeHashed(key, hash);
            account = if (seen.value) |v| v.account else self.baseAccount(addr);
            if (beneficiary) {
                const tips = self.coinbase_tips orelse try self.sumTips(if (seen.origin) |v| v.tx_idx else 0);
                self.coinbase_tips = tips;
                rewards = std.math.add(u256, rewards, tips) catch {
                    self.note(error.DatabaseCorrupted);
                    return error.DatabaseCorrupted;
                };
            }
        }
        if (beneficiary and rewards != 0) {
            var cb = account orelse Account.zero();
            cb.balance = std.math.add(u256, cb.balance, rewards) catch {
                self.note(error.DatabaseCorrupted);
                return error.DatabaseCorrupted;
            };
            return cb;
        }
        return account;
    }

    /// Observe and add the tips of transactions `from_tx` up to this one.
    fn sumTips(self: *Self, from_tx: u32) Error!u256 {
        var tips: u256 = 0;
        if (from_tx >= self.tx_idx) return tips;
        if (self.tx_idx / 64 >= self.memory.stride) {
            var i: u32 = from_tx;
            while (i < self.tx_idx) : (i += 1) tips = try self.addTip(tips, i);
            return tips;
        }
        self.coinbase_reward_since = @min(self.coinbase_reward_since, from_tx);
        self.memory.note(mv.reward_scan, self.tx_idx);
        var word_idx: usize = from_tx / 64;
        const end_word: usize = (self.tx_idx - 1) / 64;
        while (word_idx <= end_word) : (word_idx += 1) {
            var bits = self.memory.reward_writers[word_idx].load(.seq_cst);
            if (word_idx == from_tx / 64) {
                bits &= (~@as(u64, 0)) << @intCast(from_tx % 64);
            }
            if (word_idx == end_word and (self.tx_idx % 64) != 0) {
                bits &= (@as(u64, 1) << @intCast(self.tx_idx % 64)) - 1;
            }
            while (bits != 0) {
                const bit: u6 = @intCast(@ctz(bits));
                bits &= bits - 1;
                tips = try self.addTip(tips, @intCast(word_idx * 64 + bit));
            }
        }
        return tips;
    }

    fn addTip(self: *Self, tips: u256, writer: u32) Error!u256 {
        const seen = (try self.observe(.{ .reward = writer })).value orelse return tips;
        return std.math.add(u256, tips, seen.reward) catch {
            self.note(error.DatabaseCorrupted);
            return error.DatabaseCorrupted;
        };
    }

    /// True when the beneficiary holds a nonce, code or balance before this
    /// transaction's tip, so EIP-161 cannot prune it. Reads no earlier tip.
    pub fn beneficiaryNonEmpty(self: *Self) Error!bool {
        if (self.coinbase_reward != 0) return true;
        const key: mv.Key = .{ .account = self.coinbase };
        const hash = mv.hashKey(key);
        const account = if (self.overlay.local(key, hash)) |v| v.account else account: {
            const seen = try self.observeHashed(key, hash);
            break :account if (seen.value) |v| v.account else self.baseAccount(self.coinbase);
        };
        return if (account) |known| !known.is_empty() else false;
    }

    pub fn deferReward(self: *Self, amount: u256) Error!void {
        self.coinbase_reward = std.math.add(u256, self.coinbase_reward, amount) catch {
            self.note(error.DatabaseCorrupted);
            return error.DatabaseCorrupted;
        };
    }

    pub fn account_exists(self: *Self, addr: Addr) bool {
        return (self.get_account(addr) catch |err| {
            self.note(err);
            return false;
        }) != null;
    }

    pub fn set_account(self: *Self, addr: Addr, value: Account) Error!void {
        var account = value;
        if (Account.is_code_hash_present(account.code_hash)) {
            var target = self.designators.get(account.code_hash) orelse
                self.base.delegation_targets.get(account.code_hash);
            if (target == null and !self.base.code_storage.contains(account.code_hash)) {
                if ((try self.observe(.{ .designator = account.code_hash })).value) |v| target = v.designator;
            }
            if (target) |delegate| {
                account.code_hash = @splat(0);
                account.delegated_address = .{ .bytes = delegate };
            } else account.delegated_address = null;
        }
        try self.write(.{ .account = addr }, .{ .account = account });
        if (std.mem.eql(u8, &addr, &self.coinbase)) self.coinbase_reward = 0;
    }

    pub fn delete_account(self: *Self, addr: Addr) Error!void {
        try self.clear_account_storage(addr);
        try self.write(.{ .account = addr }, .{ .account = null });
        if (std.mem.eql(u8, &addr, &self.coinbase)) self.coinbase_reward = 0;
    }

    pub fn clear_account_storage(self: *Self, addr: Addr) Error!void {
        try self.write(.{ .cleared = addr }, .{ .cleared = {} });
    }

    pub fn get_storage(self: *Self, addr: Addr, slot: u256) Error!u256 {
        return self.read_storage_hashed(addr, slot, slot_hash.hash(addr, slot));
    }

    /// `get_storage` for a caller that already has the slot's `slot_hash`, which
    /// is also `mv.hashKey` of the slot's key. Unlike `Database`, the read can
    /// fail: it stops an incarnation that a lower transaction invalidated.
    pub fn read_storage_hashed(self: *Self, addr: Addr, slot: u256, hash: u64) Error!u256 {
        const key: mv.Key = .{ .storage = .{ .addr = addr, .slot = slot } };
        const cleared = self.overlay.wipe(addr);
        if (self.overlay.index(key, hash)) |i| {
            return if (cleared != null and i < cleared.?) 0 else self.overlay.writes.items[i].value.storage;
        }
        if (cleared != null) return 0;
        const wipe = try self.observeWipe(addr);
        const seen = try self.observeHashed(key, hash);
        if (wipe.origin) |v| {
            if (seen.origin == null or seen.origin.?.tx_idx < v.tx_idx) return 0;
        }
        return if (seen.value) |v| v.storage else self.baseStorageHashed(addr, slot, hash);
    }

    /// The storage wipe visible to this transaction. Consecutive slot reads of
    /// one contract reuse the observation instead of hashing the key again.
    fn observeWipe(self: *Self, addr: Addr) Error!Observed {
        if (self.wipe_seen) |seen| {
            if (std.mem.eql(u8, &self.wipe_addr, &addr)) return seen;
        }
        const seen = try self.observe(.{ .cleared = addr });
        self.wipe_addr = addr;
        self.wipe_seen = seen;
        return seen;
    }

    pub fn baseStorage(self: *const Self, addr: Addr, slot: u256) u256 {
        return self.baseStorageHashed(addr, slot, slot_hash.hash(addr, slot));
    }

    fn baseStorageHashed(self: *const Self, addr: Addr, slot: u256, hash: u64) u256 {
        const basekey: SlotKey = .{ .address = addr, .key = slot };
        if (self.base.overlay_active) {
            if (self.base.overlay_storage.getHashed(basekey, hash)) |v| return v;
        }
        return self.base.storage.getHashed(basekey, hash) orelse 0;
    }

    pub fn set_storage(self: *Self, addr: Addr, slot: u256, value: u256) Error!void {
        return self.set_storage_hashed(addr, slot, slot_hash.hash(addr, slot), value);
    }

    /// `set_storage` for a caller that already has the slot's `slot_hash`.
    pub fn set_storage_hashed(self: *Self, addr: Addr, slot: u256, hash: u64, value: u256) Error!void {
        try self.writeHashed(.{ .storage = .{ .addr = addr, .slot = slot } }, hash, .{ .storage = value });
    }

    pub fn has_storage(self: *Self, addr: Addr) Error!bool {
        return settle.hasStorage(self, addr);
    }

    fn lookupCode(self: *Self, hash: Hash) Error!?[]const u8 {
        const key: mv.Key = .{ .code = hash };
        const digest = mv.hashKey(key);
        if (self.overlay.local(key, digest)) |v| return v.code;
        if ((try self.observeHashed(key, digest)).value) |v| return v.code;
        if (self.base.overlay_active) {
            if (self.base.overlay_code.get(hash)) |code| return code;
        }
        return self.base.code_storage.get(hash);
    }

    pub fn get_code(self: *Self, hash: Hash) Error![]const u8 {
        return (try self.lookupCode(hash)) orelse error.CodeNotFound;
    }

    pub fn set_code(self: *Self, code: []const u8) Error!Hash {
        var hash: Hash = undefined;
        std.crypto.hash.sha3.Keccak256.hash(code, &hash, .{});
        if (code.len == 23 and std.mem.startsWith(u8, code, &.{ 0xef, 0x01, 0x00 })) {
            errdefer self.note(error.OutOfMemory);
            try self.designators.put(self.allocator, hash, code[3..23].*);
        }
        if ((try self.lookupCode(hash)) == null) {
            errdefer self.note(error.OutOfMemory);
            const copy = try code_pad.dupe(self.arena.allocator(), code);
            try self.write(.{ .code = hash }, .{ .code = copy });
        }
        return hash;
    }

    pub fn set_transient_storage(self: *Self, addr: Addr, slot: u256, value: u256) Error!void {
        errdefer self.note(error.OutOfMemory);
        const key: Slot = .{ .addr = addr, .slot = slot };
        try self.transient.ensureUnusedCapacity(self.allocator, 1);
        const gop = try self.transient_index.getOrPut(self.allocator, key);
        const prev: ?usize = if (gop.found_existing) gop.value_ptr.* else null;
        const idx = self.transient.items.len;
        self.transient.appendAssumeCapacity(.{ .key = key, .value = value, .prev = prev });
        gop.value_ptr.* = idx;
    }
    pub fn get_transient_storage(self: *Self, addr: Addr, slot: u256) Error!u256 {
        const idx = self.transient_index.get(.{ .addr = addr, .slot = slot }) orelse return 0;
        if (idx < self.transient_start) return 0;
        return self.transient.items[idx].value;
    }
    pub fn clear_transient_storage(self: *Self) void {
        const depth = if (self.views.getLastOrNull()) |view| view + 1 else 0;
        for (self.snapshots.items[@min(depth, self.snapshot_depth())..]) |*snap| {
            snap.start = self.transient.items.len;
            snap.transient = self.transient.items.len;
        }
        self.transient_start = self.transient.items.len;
    }

    pub fn snapshot_depth(self: *const Self) usize {
        return self.snapshots.items.len;
    }
    pub fn create_snapshot(self: *Self) Error!u64 {
        const id = self.next_id;
        const next = std.math.add(u64, id, 1) catch return error.InvalidSnapshot;
        errdefer self.note(error.OutOfMemory);
        try self.snapshots.append(self.allocator, .{
            .id = id,
            .writes = self.overlay.writes.items.len,
            .transient = self.transient.items.len,
            .start = self.transient_start,
            .reward = self.coinbase_reward,
        });
        self.next_id = next;
        return id;
    }
    fn snapshotIndex(self: *const Self, id: u64) Error!usize {
        for (self.snapshots.items, 0..) |snap, i| if (snap.id == id) return i;
        return error.SnapshotNotFound;
    }
    pub fn revert_to_depth(self: *Self, depth: usize) void {
        if (depth >= self.snapshot_depth()) return;
        const snap = self.snapshots.items[depth];
        self.overlay.revert(snap.writes);
        while (self.transient.items.len > snap.transient) {
            const item = self.transient.pop().?;
            if (item.prev) |prev_idx| {
                self.transient_index.getPtr(item.key).?.* = prev_idx;
            } else {
                _ = self.transient_index.remove(item.key);
            }
        }
        self.transient_start = snap.start;
        self.coinbase_reward = snap.reward;
        self.snapshots.shrinkRetainingCapacity(depth);
        while (self.views.items.len > 0 and self.views.items[self.views.items.len - 1] >= depth) {
            _ = self.views.pop();
        }
    }
    pub fn commit_to_depth(self: *Self, depth: usize) void {
        if (depth < self.snapshot_depth()) {
            self.snapshots.shrinkRetainingCapacity(depth);
            while (self.views.items.len > 0 and self.views.items[self.views.items.len - 1] >= depth) {
                _ = self.views.pop();
            }
        }
    }
    pub fn revert_to_snapshot(self: *Self, id: u64) Error!void {
        self.revert_to_depth(try self.snapshotIndex(id));
    }
    pub fn commit_snapshot(self: *Self, id: u64) Error!void {
        const idx = try self.snapshotIndex(id);
        _ = self.snapshots.orderedRemove(idx);
        var write_idx: usize = 0;
        for (self.views.items) |depth| {
            if (depth == idx) continue;
            self.views.items[write_idx] = if (depth > idx) depth - 1 else depth;
            write_idx += 1;
        }
        self.views.shrinkRetainingCapacity(write_idx);
    }
    pub const commit_to_snapshot = commit_snapshot;

    pub fn begin_ephemeral_view(self: *Self) Error!void {
        errdefer self.note(error.OutOfMemory);
        try self.views.ensureUnusedCapacity(self.allocator, 1);
        const depth = self.snapshot_depth();
        _ = try self.create_snapshot();
        self.views.appendAssumeCapacity(depth);
    }
    pub fn discard_ephemeral_view(self: *Self) void {
        if (self.views.pop()) |depth| self.revert_to_depth(depth);
    }
    pub fn ephemeral_view_depth(self: *const Self) usize {
        return self.views.items.len;
    }
    pub fn begin_transaction(self: *Self) Error!u32 {
        const id = std.math.cast(u32, self.next_id) orelse return error.InvalidSnapshot;
        _ = try self.create_snapshot();
        return id;
    }
    pub fn commit_transaction(self: *Self, id: u32) Error!void {
        try self.commit_snapshot(id);
    }
    pub fn rollback_transaction(self: *Self, id: u32) Error!void {
        try self.revert_to_snapshot(id);
    }

    pub fn get_balance(self: *Self, addr: Addr) Error!u256 {
        return ((try self.get_account(addr)) orelse return 0).balance;
    }
    pub fn set_balance(self: *Self, addr: Addr, v: u256) Error!void {
        var acc = (try self.get_account(addr)) orelse Account.zero();
        acc.balance = v;
        try self.set_account(addr, acc);
    }
    pub fn get_nonce(self: *Self, addr: Addr) Error!u64 {
        return ((try self.get_account(addr)) orelse return 0).nonce;
    }
    pub fn set_nonce(self: *Self, addr: Addr, v: u64) Error!void {
        var acc = (try self.get_account(addr)) orelse Account.zero();
        acc.nonce = v;
        try self.set_account(addr, acc);
    }
    pub fn get_code_hash(self: *Self, addr: Addr) Error!Hash {
        return ((try self.get_account(addr)) orelse return @splat(0)).code_hash;
    }
    pub fn is_empty(self: *Self, addr: Addr) Error!bool {
        return ((try self.get_account(addr)) orelse return true).is_empty();
    }
    pub fn get_code_by_address(self: *Self, addr: Addr) Error![]const u8 {
        var acc = (try self.get_account(addr)) orelse return error.AccountNotFound;
        if (acc.get_effective_code_address()) |delegate| {
            acc = (try self.get_account(delegate.bytes)) orelse return &.{};
        }
        return if (Account.is_code_hash_present(acc.code_hash)) self.get_code(acc.code_hash) else &.{};
    }
    pub fn set_delegation(self: *Self, addr: Addr, target: Addr) Error!void {
        var acc = (try self.get_account(addr)) orelse Account.zero();
        if (Account.is_code_hash_present(acc.code_hash)) return error.InvalidAddress;
        acc.set_delegation(.{ .bytes = target });
        try self.set_account(addr, acc);
    }
    pub fn clear_delegation(self: *Self, addr: Addr) Error!void {
        var acc = (try self.get_account(addr)) orelse return;
        acc.clear_delegation();
        try self.set_account(addr, acc);
    }
    pub fn has_delegation(self: *Self, addr: Addr) Error!bool {
        return ((try self.get_account(addr)) orelse return false).has_delegation();
    }

    pub fn get_state_root(self: *Self) Error!Hash {
        return settle.stateRoot(self);
    }

    pub const commit_changes = get_state_root;

    pub fn version(self: *const Self) mv.Version {
        return .{ .tx_idx = self.tx_idx, .incarnation = self.incarnation };
    }

    /// Replace the previous incarnation's publication with this one. `affected`
    /// receives every transaction that read a key either incarnation published.
    pub fn publish(self: *Self, idx: u32, incarnation: u32, previous: ?*const Self, affected: []u64) !void {
        return publication.publish(self, idx, incarnation, previous, affected);
    }
    /// Drop the writes of an incarnation that ended in a host error. Its reads
    /// stay, so validation decides whether serial execution fails the same way.
    pub fn abandon(self: *Self) void {
        publication.abandon(self);
    }
    /// Turn this incarnation's published values into estimates.
    pub fn markEstimate(self: *const Self) void {
        publication.markEstimate(self);
    }

    pub const Verdict = read_set.Verdict;
    pub fn validate(self: *Self) !Verdict {
        return read_set.validate(self);
    }

    pub fn commitTransient(self: *const Self, base: *Database) !void {
        return settle.commitTransient(self, base);
    }
    pub fn collectNewTargets(
        self: *const Self,
        allocator: Allocator,
        base: *const Database,
        targets: *std.ArrayList(Hash),
    ) !void {
        return settle.collectNewTargets(self, allocator, base, targets);
    }
    pub fn commit(self: *const Self, base: *Database) !void {
        return settle.commit(self, base);
    }
    pub fn apply(self: *const Self, base: *Database) !void {
        return settle.apply(self, base);
    }
};

test "SpeculativeDb reset clears state while retaining capacity" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(4);

    const cb: Addr = @splat(0xc0);
    const addr: Addr = @splat(0x11);
    var db = SpeculativeDb.start(allocator, &memory, &base, 0, cb);
    defer db.deinit();

    try db.set_storage(addr, 7, 99);
    try db.set_transient_storage(addr, 3, 55);
    try db.deferReward(123);
    _ = try db.create_snapshot();
    try db.begin_ephemeral_view();
    try std.testing.expectEqual(@as(usize, 1), db.ephemeral_view_depth());

    db.reset(&memory, &base, 2, cb);
    try std.testing.expectEqual(@as(u32, 2), db.tx_idx);
    try std.testing.expectEqual(@as(u256, 0), db.coinbase_reward);
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try std.testing.expectEqual(@as(usize, 0), db.ephemeral_view_depth());
    try std.testing.expectEqual(@as(?anyerror, null), db.failure);
    try std.testing.expectEqual(@as(?u32, null), db.dependency);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 7));
    try std.testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 3));
}

test "SpeculativeDb heed alarm triggers stale abort only on real conflict" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(4);

    const addr: Addr = @splat(0x22);
    var alarm: std.atomic.Value(u64) = .init(0);
    var tx1 = SpeculativeDb.start(allocator, &memory, &base, 1, @splat(0));
    defer tx1.deinit();
    tx1.alarm = &alarm;

    try std.testing.expectEqual(@as(u256, 0), try tx1.get_storage(addr, 1));

    // False-positive alarm bit: read set is still valid, so reads proceed.
    alarm.store(@as(u64, 1) << 1, .seq_cst);
    try std.testing.expectEqual(@as(u256, 0), try tx1.get_storage(addr, 2));
    try std.testing.expectEqual(@as(?anyerror, null), tx1.failure);

    // Lower tx 0 publishes a conflicting write to slot 1 and raises alarm bit 1.
    var tx0 = SpeculativeDb.start(allocator, &memory, &base, 0, @splat(0));
    defer tx0.deinit();
    try tx0.set_storage(addr, 1, 777);
    var affected: [1]u64 = .{0};
    try tx0.publish(0, 0, null, &affected);
    alarm.store(@as(u64, 1) << 1, .seq_cst);

    try std.testing.expectError(error.DatabaseCorrupted, tx1.get_storage(addr, 3));
    try std.testing.expectEqual(@as(?anyerror, error.Stale), tx1.failure);
}

test "SpeculativeDb beneficiaryNonEmpty reflects balance, nonce, and deferred reward" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);

    const cb: Addr = @splat(0xcb);
    var db = SpeculativeDb.start(allocator, &memory, &base, 0, cb);
    defer db.deinit();

    try std.testing.expect(!try db.beneficiaryNonEmpty());
    try db.deferReward(1);
    try std.testing.expect(try db.beneficiaryNonEmpty());

    db.reset(&memory, &base, 0, cb);
    try db.set_nonce(cb, 1);
    try std.testing.expect(try db.beneficiaryNonEmpty());
}

test "SpeculativeDb clear_account_storage and delete_account hide prior writes and base storage" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    const addr: Addr = @splat(0x33);
    try base.set_balance(addr, 500);
    try base.set_storage(addr, 10, 111);
    try base.set_storage(addr, 20, 222);

    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);

    var db = SpeculativeDb.start(allocator, &memory, &base, 0, @splat(0));
    defer db.deinit();

    try std.testing.expectEqual(@as(u256, 111), try db.get_storage(addr, 10));
    try db.set_storage(addr, 30, 333);
    try db.clear_account_storage(addr);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 10));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 20));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 30));

    // A write after clear_account_storage is visible again.
    try db.set_storage(addr, 10, 444);
    try std.testing.expectEqual(@as(u256, 444), try db.get_storage(addr, 10));

    // delete_account removes both account and storage.
    try db.delete_account(addr);
    try std.testing.expect(!db.account_exists(addr));
    try std.testing.expectEqual(@as(u256, 0), try db.get_balance(addr));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 10));
}

test "SpeculativeDb delegation lifecycle and code-bearing rejection" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);

    const eoa: Addr = @splat(0x44);
    const target: Addr = @splat(0x55);
    const contract: Addr = @splat(0x66);
    var db = SpeculativeDb.start(allocator, &memory, &base, 0, @splat(0));
    defer db.deinit();

    try std.testing.expect(!try db.has_delegation(eoa));
    try db.set_delegation(eoa, target);
    try std.testing.expect(try db.has_delegation(eoa));
    try db.clear_delegation(eoa);
    try std.testing.expect(!try db.has_delegation(eoa));

    // Account with code cannot be delegated.
    var acc = Account.zero();
    acc.code_hash = try db.set_code(&.{ 0x60, 0x00, 0x00 });
    try db.set_account(contract, acc);
    try std.testing.expectError(error.InvalidAddress, db.set_delegation(contract, target));
}

test "SpeculativeDb nested snapshots, commit, revert, and transaction helpers" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);

    const addr: Addr = @splat(0x77);
    var db = SpeculativeDb.start(allocator, &memory, &base, 0, @splat(0));
    defer db.deinit();

    const tx_id = try db.begin_transaction();
    try db.set_storage(addr, 1, 10);
    const inner = try db.create_snapshot();
    try db.set_storage(addr, 1, 20);
    try db.set_transient_storage(addr, 1, 99);
    try db.revert_to_snapshot(inner);

    try std.testing.expectEqual(@as(u256, 10), try db.get_storage(addr, 1));
    try std.testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 1));
    try std.testing.expectError(error.SnapshotNotFound, db.revert_to_snapshot(inner));

    try db.rollback_transaction(tx_id);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 1));
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "SpeculativeDb code carries the zero pad from every source" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);
    try std.testing.expect(SpeculativeDb.code_has_stop_sentinel);

    // A truncated PUSH32 is the code Tier 0 reads past the end of.
    const stored = [_]u8{ 0x60, 0x01, 0x7F };
    const base_hash = try base.set_code(&stored);
    const local = [_]u8{ 0x5B, 0x7F, 0xAA };

    var writer = SpeculativeDb.start(allocator, &memory, &base, 0, @splat(0));
    defer writer.deinit();
    const local_hash = try writer.set_code(&local);
    const own = try writer.get_code(local_hash);
    try std.testing.expectEqualSlices(u8, &local, own);
    for (own.ptr[own.len .. own.len + code_pad.len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    const from_base = try writer.get_code(base_hash);
    try std.testing.expectEqualSlices(u8, &stored, from_base);
    for (from_base.ptr[from_base.len .. from_base.len + code_pad.len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    var affected: [1]u64 = .{0};
    try writer.publish(0, 0, null, &affected);
    var reader = SpeculativeDb.start(allocator, &memory, &base, 1, @splat(0));
    defer reader.deinit();
    const published = try reader.get_code(local_hash);
    try std.testing.expectEqualSlices(u8, &local, published);
    for (published.ptr[published.len .. published.len + code_pad.len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "SpeculativeDb hashed storage calls agree with the plain ones" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    const addr: Addr = @splat(0x5a);
    try base.set_storage(addr, 1, 111);
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(3);

    const slot: u256 = (@as(u256, 0xdead) << 200) | 9;
    const hash = slot_hash.hash(addr, slot);
    try std.testing.expectEqual(hash, mv.hashKey(.{ .storage = .{ .addr = addr, .slot = slot } }));

    var writer = SpeculativeDb.start(allocator, &memory, &base, 0, @splat(0));
    defer writer.deinit();
    try std.testing.expectEqual(@as(u256, 111), try writer.read_storage_hashed(addr, 1, slot_hash.hash(addr, 1)));
    try std.testing.expectEqual(@as(u256, 0), try writer.read_storage_hashed(addr, slot, hash));
    try writer.set_storage_hashed(addr, slot, hash, 42);
    try std.testing.expectEqual(@as(u256, 42), try writer.get_storage(addr, slot));
    try writer.set_storage(addr, slot, 43);
    try std.testing.expectEqual(@as(u256, 43), try writer.read_storage_hashed(addr, slot, hash));

    // A hashed read joins the read set: a lower publication invalidates it.
    var reader = SpeculativeDb.start(allocator, &memory, &base, 2, @splat(0));
    defer reader.deinit();
    try std.testing.expectEqual(@as(u256, 0), try reader.read_storage_hashed(addr, slot, hash));
    var affected: [1]u64 = .{0};
    try writer.publish(0, 0, null, &affected);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());

    var later = SpeculativeDb.start(allocator, &memory, &base, 1, @splat(0));
    defer later.deinit();
    try std.testing.expectEqual(@as(u256, 43), try later.read_storage_hashed(addr, slot, hash));

    // A failed incarnation fails its hashed reads instead of returning a value.
    later.note(error.Stale);
    try std.testing.expectError(error.DatabaseCorrupted, later.read_storage_hashed(addr, 77, slot_hash.hash(addr, 77)));
}

test "SpeculativeDb non-LIFO commit_snapshot preserves active ephemeral views and O(1) transient index" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(4);

    const addr: Addr = @splat(0x88);
    var db = SpeculativeDb.start(allocator, &memory, &base, 0, @splat(0));
    defer db.deinit();

    // Base state + transient value before outer snapshot.
    try db.set_storage(addr, 1, 100);
    try db.set_transient_storage(addr, 5, 50);

    // Outer snapshot (index 0), then ephemeral view (index 1).
    const outer = try db.create_snapshot();
    try db.set_storage(addr, 1, 200);
    try db.set_transient_storage(addr, 5, 60);

    try db.begin_ephemeral_view();
    try db.set_storage(addr, 1, 300);
    try db.set_transient_storage(addr, 5, 70);
    db.clear_transient_storage();
    try std.testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 5));
    try db.set_transient_storage(addr, 5, 80);
    try std.testing.expectEqual(@as(u256, 80), try db.get_transient_storage(addr, 5));

    // Committing outer snapshot below active ephemeral view must shift view depth from 1 to 0.
    try db.commit_snapshot(outer);
    try std.testing.expectEqual(@as(usize, 1), db.ephemeral_view_depth());
    try std.testing.expectEqual(@as(usize, 0), db.views.items[0]);

    // Discarding the ephemeral view must revert cleanly back to the pre-view state (200 / 60).
    db.discard_ephemeral_view();
    try std.testing.expectEqual(@as(usize, 0), db.ephemeral_view_depth());
    try std.testing.expectEqual(@as(u256, 200), try db.get_storage(addr, 1));
    try std.testing.expectEqual(@as(u256, 60), try db.get_transient_storage(addr, 5));
}

test "SpeculativeDb sparse reward_writers bitset invalidates higher coinbase reader on late reward" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(128);

    const cb: Addr = @splat(0xcb);
    var reader = SpeculativeDb.start(allocator, &memory, &base, 70, cb);
    defer reader.deinit();

    // No prior rewards published yet: sparse scan reads 0 reward keys and stays O(1).
    try std.testing.expectEqual(@as(u256, 0), try reader.get_balance(cb));
    try std.testing.expectEqual(@as(usize, 1), reader.reads.count());
    try std.testing.expectEqual(SpeculativeDb.Verdict.valid, try reader.validate());

    // Lower tx 65 later publishes a coinbase reward; affected mask includes tx 70 and validate detects it.
    var writer = SpeculativeDb.start(allocator, &memory, &base, 65, cb);
    defer writer.deinit();
    try writer.deferReward(500);
    var affected = [_]u64{ 0, 0 };
    try writer.publish(65, 0, null, &affected);
    try std.testing.expect((affected[70 / 64] & (@as(u64, 1) << @intCast(70 % 64))) != 0);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
}

test "SpeculativeDb repeats its first coinbase balance and fails validation when a lower tip lands between reads" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(4);

    const cb: Addr = @splat(0xcb);
    try base.set_balance(cb, 100);
    var reader = SpeculativeDb.start(allocator, &memory, &base, 2, cb);
    defer reader.deinit();
    const before = try reader.get_balance(cb);

    // Tx 0 publishes its tip while tx 2 is still executing.
    var writer = SpeculativeDb.start(allocator, &memory, &base, 0, cb);
    defer writer.deinit();
    try writer.deferReward(5);
    var affected = [_]u64{0};
    try writer.publish(0, 0, null, &affected);

    // Serial execution sees 105 twice, so an incarnation that saw 100 must rerun.
    const after = try reader.get_balance(cb);
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
    try std.testing.expectEqual(@as(u256, 100), before);
    try std.testing.expectEqual(before, after);

    // A rolled-back beneficiary write and this transaction's own tip keep the prefix.
    const depth = reader.snapshot_depth();
    _ = try reader.create_snapshot();
    try reader.set_balance(cb, 1);
    try std.testing.expectEqual(@as(u256, 1), try reader.get_balance(cb));
    reader.revert_to_depth(depth);
    try reader.deferReward(7);
    try std.testing.expectEqual(@as(u256, 107), try reader.get_balance(cb));
    try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());

    // The next incarnation reads the published tip every time and is valid.
    reader.reset(&memory, &base, 2, cb);
    try std.testing.expectEqual(@as(u256, 105), try reader.get_balance(cb));
    try std.testing.expectEqual(@as(u256, 105), try reader.get_balance(cb));
    try std.testing.expectEqual(SpeculativeDb.Verdict.valid, try reader.validate());
}

test "SpeculativeDb late tips across sparse words agree with a serial prefix after reset" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(60024);
    const random = prng.random();
    var base = Database.init(allocator);
    defer base.deinit();
    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    const cb: Addr = @splat(0x42);
    for (0..128) |_| {
        const index = random.intRangeAtMost(u32, 2, 191);
        const late = random.intRangeAtMost(u32, 1, index - 1);
        const known: u256 = random.int(u64);
        const extra: u256 = random.int(u64) + @as(u256, 1);
        try memory.reset(index + 1);
        var affected: [3]u64 = @splat(0);
        var writer = SpeculativeDb.start(allocator, &memory, &base, 0, cb);
        defer writer.deinit();
        try writer.deferReward(known);
        try writer.publish(0, 0, null, affected[0..memory.stride]);
        var reader = SpeculativeDb.start(allocator, &memory, &base, index, cb);
        defer reader.deinit();
        try std.testing.expectEqual(known, try reader.get_balance(cb));
        writer.reset(&memory, &base, late, cb);
        try writer.deferReward(extra);
        try writer.publish(late, 0, null, affected[0..memory.stride]);
        try std.testing.expectEqual(known, try reader.get_balance(cb));
        try std.testing.expectEqual(SpeculativeDb.Verdict.invalid, try reader.validate());
        reader.reset(&memory, &base, index, cb);
        try std.testing.expectEqual(known + extra, try reader.get_balance(cb));
        try std.testing.expectEqual(SpeculativeDb.Verdict.valid, try reader.validate());
    }
}
