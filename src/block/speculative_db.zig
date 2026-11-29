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

pub const SpeculativeDb = struct {
    const Self = @This();
    pub const Error = Database.Error;
    const Snapshot = struct { id: u64, writes: usize, transient: usize, start: usize, reward: u256 };
    const Transient = struct { key: Slot, value: u256 };
    const Observed = struct { origin: ?mv.Version, value: ?mv.Value };

    allocator: Allocator,
    memory: *mv.MVMemory,
    base: *const Database,
    tx_idx: u32,
    coinbase: Addr,
    arena: std.heap.ArenaAllocator,
    failure: ?anyerror = null,
    dependency: ?u32 = null,
    incarnation: u32 = 0,
    read_coinbase_balance: bool = false,
    coinbase_reward: u256 = 0,
    designators: std.AutoHashMapUnmanaged(Hash, Addr) = .empty,
    reads: std.AutoHashMapUnmanaged(mv.Key, Observed) = .empty,
    overlay: mv.WriteSet = .{},
    transient: std.ArrayList(Transient) = .empty,
    transient_start: usize = 0,
    snapshots: std.ArrayList(Snapshot) = .empty,
    next_id: u64 = 1,
    views: std.ArrayList(usize) = .empty,
    scanned_accounts: bool = false,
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

    fn note(self: *Self, err: anyerror) void {
        if (self.failure == null) self.failure = err;
    }

    fn observe(self: *Self, key: mv.Key) Error!Observed {
        if (self.reads.get(key)) |seen| return seen;
        const seen: Observed = switch (self.memory.read(key, self.tx_idx)) {
            .base => .{ .origin = null, .value = null },
            .value => |v| .{ .origin = v.version, .value = v.value },
            .estimate => |v| {
                self.dependency = v.tx_idx;
                // AuthorizationProcessor requires the concrete Database error set.
                // The scheduler checks failure first and parks this incarnation.
                self.note(error.Dependency);
                return error.DatabaseCorrupted;
            },
        };
        errdefer self.note(error.OutOfMemory);
        try self.reads.put(self.allocator, key, seen);
        return seen;
    }

    fn write(self: *Self, key: mv.Key, value: mv.Value) Error!void {
        errdefer self.note(error.OutOfMemory);
        try self.overlay.write(self.allocator, key, value);
    }

    fn baseAccount(self: *const Self, addr: Addr) ?Account {
        if (self.base.overlay_active) {
            if (self.base.overlay_accounts.get(addr)) |account| return account;
        }
        return self.base.accounts.get(addr);
    }

    pub fn get_account(self: *Self, addr: Addr) Error!?Account {
        const key: mv.Key = .{ .account = addr };
        const beneficiary = std.mem.eql(u8, &self.coinbase, &addr);
        if (beneficiary) self.read_coinbase_balance = true;
        const own = self.overlay.local(key);
        var account: ?Account = null;
        var rewards = self.coinbase_reward;
        if (own) |v| {
            account = v.account;
        } else {
            const seen = try self.observe(key);
            account = if (seen.value) |v| v.account else self.baseAccount(addr);
            if (beneficiary) {
                var i: u32 = if (seen.origin) |v| v.tx_idx else 0;
                while (i < self.tx_idx) : (i += 1) {
                    if ((try self.observe(.{ .reward = i })).value) |v|
                        rewards = std.math.add(u256, rewards, v.reward) catch return error.DatabaseCorrupted;
                }
            }
        }
        if (beneficiary and rewards != 0) {
            var cb = account orelse Account.zero();
            cb.balance = std.math.add(u256, cb.balance, rewards) catch return error.DatabaseCorrupted;
            return cb;
        }
        return account;
    }

    pub fn deferReward(self: *Self, amount: u256) Error!void {
        self.coinbase_reward = std.math.add(u256, self.coinbase_reward, amount) catch return error.DatabaseCorrupted;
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
        const key: mv.Key = .{ .storage = .{ .addr = addr, .slot = slot } };
        const clear: mv.Key = .{ .cleared = addr };
        const cleared = self.overlay.latest.get(clear);
        if (self.overlay.latest.get(key)) |i| {
            return if (cleared != null and i < cleared.?) 0 else self.overlay.writes.items[i].value.storage;
        }
        if (cleared != null) return 0;
        const wipe = try self.observe(clear);
        const seen = try self.observe(key);
        if (wipe.origin) |v| {
            if (seen.origin == null or seen.origin.?.tx_idx < v.tx_idx) return 0;
        }
        if (seen.value) |v| return v.storage;
        const basekey: @import("../storage/slot_store.zig").SlotKey = .{ .address = addr, .key = slot };
        if (self.base.overlay_active) {
            if (self.base.overlay_storage.get(basekey)) |v| return v;
        }
        return self.base.storage.get(basekey) orelse 0;
    }

    pub fn set_storage(self: *Self, addr: Addr, slot: u256, value: u256) Error!void {
        try self.write(.{ .storage = .{ .addr = addr, .slot = slot } }, .{ .storage = value });
    }

    fn collectSlots(self: *Self, allocator: Allocator, addr: Addr, slots: *std.ArrayList(u256)) Error!void {
        try slots.appendSlice(allocator, self.base.storage.keysOf(addr));
        if (self.base.overlay_active) try slots.appendSlice(allocator, self.base.overlay_storage.keysOf(addr));
        var i: u32 = 0;
        while (i < self.tx_idx) : (i += 1) {
            const key: mv.Key = .{ .storage_keys = .{ .addr = addr, .tx_idx = i } };
            if ((try self.observe(key)).value) |v| try slots.appendSlice(allocator, v.storage_keys);
        }
        for (self.overlay.writes.items) |w| {
            if (w.key == .storage and std.mem.eql(u8, &w.key.storage.addr, &addr))
                try slots.append(allocator, w.key.storage.slot);
        }
    }

    pub fn has_storage(self: *Self, addr: Addr) Error!bool {
        if (try self.get_account(addr)) |account| {
            if (!std.mem.eql(u8, &account.storage_root, &@as(Hash, @splat(0))) and
                !std.mem.eql(u8, &account.storage_root, &@import("voltaire").EMPTY_TRIE_ROOT)) return true;
        }
        var slots: std.ArrayList(u256) = .empty;
        defer slots.deinit(self.allocator);
        try self.collectSlots(self.allocator, addr, &slots);
        for (slots.items) |slot| if (try self.get_storage(addr, slot) != 0) return true;
        return false;
    }

    fn lookupCode(self: *Self, hash: Hash) Error!?[]const u8 {
        const key: mv.Key = .{ .code = hash };
        if (self.overlay.local(key)) |v| return v.code;
        if ((try self.observe(key)).value) |v| return v.code;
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
            const copy = try self.arena.allocator().dupe(u8, code);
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
        try self.views.ensureUnusedCapacity(self.allocator, 1);
        const depth = self.snapshot_depth();
        _ = try self.create_snapshot();
        self.views.appendAssumeCapacity(depth);
        self.clear_transient_storage();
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
        // Materialize the visible view only for hosts explicitly requesting a trie root.
        var state = Database.init(self.allocator);
        defer state.deinit();
        var accounts: std.ArrayList(Addr) = .empty;
        defer accounts.deinit(self.allocator);
        try self.memory.collectAccounts(self.allocator, &accounts);
        var base = self.base.accounts.keyIterator();
        while (base.next()) |addr| try accounts.append(self.allocator, addr.*);
        if (self.base.overlay_active) {
            var overlay = self.base.overlay_accounts.keyIterator();
            while (overlay.next()) |addr| try accounts.append(self.allocator, addr.*);
        }
        for (self.overlay.writes.items) |w| if (w.key == .account) {
            try accounts.append(self.allocator, w.key.account);
        };
        try accounts.append(self.allocator, self.coinbase);
        var slots: std.ArrayList(u256) = .empty;
        defer slots.deinit(self.allocator);
        for (accounts.items) |addr| {
            if (!self.scanned_accounts) try self.root_accounts.put(self.allocator, addr, {});
            if (state.account_exists(addr)) continue;
            const account = (try self.get_account(addr)) orelse continue;
            try state.set_account(addr, account);
            slots.clearRetainingCapacity();
            try self.collectSlots(self.allocator, addr, &slots);
            for (slots.items) |slot| try state.set_storage(addr, slot, try self.get_storage(addr, slot));
        }
        self.scanned_accounts = true;
        return state.get_state_root();
    }

    pub const commit_changes = get_state_root;

    fn version(self: *const Self) mv.Version {
        return .{ .tx_idx = self.tx_idx, .incarnation = self.incarnation };
    }

    // Derive address range metadata once, after the last snapshot has closed.
    fn prepare(self: *Self) !void {
        var designators = self.designators.iterator();
        while (designators.next()) |d| try self.write(.{ .designator = d.key_ptr.* }, .{ .designator = d.value_ptr.* });
        try self.overlay.indexSlots(self.allocator, self.arena.allocator(), self.tx_idx);
        if (self.coinbase_reward != 0) try self.write(.{ .reward = self.tx_idx }, .{ .reward = self.coinbase_reward });
    }

    pub fn publish(self: *Self, idx: u32, incarnation: u32, previous: ?*const Self) !void {
        if (idx != self.tx_idx) return error.InvalidTransactionIndex;
        self.incarnation = incarnation;
        try self.prepare();
        try self.overlay.publish(self.memory, self.version());
        if (previous) |prior| {
            var keys = prior.overlay.latest.keyIterator();
            while (keys.next()) |key| if (!self.overlay.latest.contains(key.*)) self.memory.remove(key.*, prior.version());
        }
    }

    pub fn markEstimate(self: *const Self) void {
        var keys = self.overlay.latest.keyIterator();
        while (keys.next()) |key| self.memory.estimate(key.*, self.version());
    }
    pub fn validate(self: *Self) !bool {
        if (self.scanned_accounts and
            !try self.memory.accountsUnchanged(self.allocator, self.tx_idx, &self.root_accounts)) return false;
        var reads = self.reads.iterator();
        while (reads.next()) |r| if (!self.memory.matches(r.key_ptr.*, self.tx_idx, r.value_ptr.origin)) return false;
        return true;
    }

    /// A transaction begins with empty transient storage. Preserve the last
    /// transaction's surviving slots for hosts that inspect the database directly.
    pub fn commitTransient(self: *const Self, base: *Database) !void {
        const entries = self.transient.items[self.transient_start..];
        const count = std.math.cast(u32, entries.len) orelse return error.OutOfMemory;
        const map = if (base.overlay_active) &base.overlay_transient else &base.transient_storage;
        try map.ensureTotalCapacity(count);
        if (base.snapshot_depth() != 0) {
            try base.undo_log.tags.ensureUnusedCapacity(base.allocator, count);
            try base.undo_log.slots.ensureUnusedCapacity(base.allocator, count);
        }
        base.clear_transient_storage();
        for (entries) |entry| try base.set_transient_storage(entry.key.addr, entry.key.slot, entry.value);
    }

    /// Database snapshots preserve known designators even on CALL rollback.
    /// A failed host commit must also restore this auxiliary content index.
    pub fn collectNewTargets(self: *const Self, allocator: Allocator, base: *const Database, targets: *std.ArrayList(Hash)) !void {
        var hashes = self.designators.keyIterator();
        while (hashes.next()) |hash| {
            if (!base.delegation_targets.contains(hash.*)) try targets.append(allocator, hash.*);
        }
    }

    pub fn commit(self: *const Self, base: *Database) !void {
        var targets: std.ArrayList(Hash) = .empty;
        defer targets.deinit(self.allocator);
        try self.collectNewTargets(self.allocator, base, &targets);
        errdefer for (targets.items) |hash| {
            _ = base.delegation_targets.remove(hash);
        };
        const depth = base.snapshot_depth();
        _ = try base.create_snapshot();
        errdefer base.revert_to_depth(depth);
        for (self.overlay.writes.items) |w| switch (w.key) {
            .account => |addr| if (w.value.account) |acc| {
                try base.set_account(addr, acc);
            } else {
                try base.delete_account(addr);
            },
            .storage => |slot| try base.set_storage(slot.addr, slot.slot, w.value.storage),
            .code => {
                _ = try base.set_code(w.value.code);
            },
            .cleared => |addr| try base.clear_account_storage(addr),
            .designator => |hash| try base.delegation_targets.put(hash, w.value.designator),
            else => {},
        };
        if (self.coinbase_reward != 0) {
            const balance = try std.math.add(u256, try base.get_balance(self.coinbase), self.coinbase_reward);
            try base.set_balance(self.coinbase, balance);
        }
        base.commit_to_depth(depth);
    }
};
