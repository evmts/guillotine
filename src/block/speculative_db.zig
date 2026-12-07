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
const bal_schedule = @import("bal_schedule.zig");
const publication = @import("publication.zig");

pub const SpeculativeDb = struct {
    const Self = @This();
    pub const Error = Database.Error;
    /// Every slice `get_code` returns is followed by `code_pad.len` zero bytes:
    /// base code is stored that way, and `set_code` and `MVMemory` copy with the
    /// pad. Tier 0 then runs the code in place instead of copying it per frame.
    pub const code_has_stop_sentinel = true;
    const Snapshot = struct { id: u64, writes: usize, transient: usize, start: usize, reward: u256 };
    const Transient = struct { key: Slot, value: u256 };
    /// One read: the version and value seen, and `hashKey` of its key.
    pub const Observed = struct { origin: ?mv.Version, value: ?mv.Value, hash: u64 };

    allocator: Allocator,
    memory: *mv.MVMemory,
    base: *const Database,
    tx_idx: u32,
    coinbase: Addr,
    arena: std.heap.ArenaAllocator,
    bal: ?bal_schedule.Transaction = null,
    failure: ?anyerror = null,
    dependency: ?u32 = null,
    /// Word holding this transaction's alarm bit. A lower publication of a key
    /// this incarnation may have read sets the bit while it still executes.
    alarm: ?*std.atomic.Value(u64) = null,
    incarnation: u32 = 0,
    read_coinbase_balance: bool = false,
    coinbase_reward: u256 = 0,
    designators: std.AutoHashMapUnmanaged(Hash, Addr) = .empty,
    reads: mv.KeyMap(Observed) = .empty,
    overlay: mv.WriteSet = .{},
    transient: std.ArrayList(Transient) = .empty,
    transient_start: usize = 0,
    snapshots: std.ArrayList(Snapshot) = .empty,
    next_id: u64 = 1,
    views: std.ArrayList(usize) = .empty,
    scanned_accounts: bool = false,
    wipe_addr: Addr = @splat(0),
    wipe_seen: ?Observed = null,
    root_accounts: std.AutoHashMapUnmanaged(Addr, void) = .empty,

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
        self.designators.clearRetainingCapacity();
        self.reads.clearRetainingCapacity();
        self.overlay.clear();
        self.transient.clearRetainingCapacity();
        self.snapshots.clearRetainingCapacity();
        self.views.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.memory = memory;
        self.base = base;
        self.tx_idx = tx_idx;
        self.coinbase = coinbase;
        self.bal = null;
        self.failure = null;
        self.dependency = null;
        self.alarm = null;
        self.incarnation = 0;
        self.read_coinbase_balance = false;
        self.coinbase_reward = 0;
        self.transient_start = 0;
        self.next_id = 1;
        self.scanned_accounts = false;
        self.wipe_seen = null;
    }

    pub fn deinit(self: *Self) void {
        self.root_accounts.deinit(self.allocator);
        self.designators.deinit(self.allocator);
        self.reads.deinit(self.allocator);
        self.overlay.deinit(self.allocator);
        self.transient.deinit(self.allocator);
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
        try self.checkBal(key, false);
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
        try self.checkBal(key, true);
        try self.overlay.write(self.allocator, key, hash, value);
    }

    fn checkBal(self: *Self, key: mv.Key, writing: bool) Error!void {
        const declared = self.bal orelse return;
        if (bal_schedule.allows(declared, key, writing)) return;
        self.note(error.BalViolation);
        return error.DatabaseCorrupted;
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
                var i: u32 = if (seen.origin) |v| v.tx_idx else 0;
                while (i < self.tx_idx) : (i += 1) {
                    if ((try self.observe(.{ .reward = i })).value) |v|
                        rewards = std.math.add(u256, rewards, v.reward) catch {
                            self.note(error.DatabaseCorrupted);
                            return error.DatabaseCorrupted;
                        };
                }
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
        try self.transient.append(self.allocator, .{ .key = .{ .addr = addr, .slot = slot }, .value = value });
    }
    pub fn get_transient_storage(self: *Self, addr: Addr, slot: u256) Error!u256 {
        var i = self.transient.items.len;
        while (i > self.transient_start) {
            i -= 1;
            const item = self.transient.items[i];
            if (item.key.slot == slot and std.mem.eql(u8, &item.key.addr, &addr)) return item.value;
        }
        return 0;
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
        self.transient.shrinkRetainingCapacity(snap.transient);
        self.transient_start = snap.start;
        self.coinbase_reward = snap.reward;
        self.snapshots.shrinkRetainingCapacity(depth);
    }
    pub fn commit_to_depth(self: *Self, depth: usize) void {
        if (depth < self.snapshot_depth()) self.snapshots.shrinkRetainingCapacity(depth);
    }
    pub fn revert_to_snapshot(self: *Self, id: u64) Error!void {
        self.revert_to_depth(try self.snapshotIndex(id));
    }
    pub fn commit_snapshot(self: *Self, id: u64) Error!void {
        _ = self.snapshots.orderedRemove(try self.snapshotIndex(id));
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
