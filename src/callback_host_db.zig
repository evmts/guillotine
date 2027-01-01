//! C-callback-backed `DatabaseType` for embedding Guillotine against external
//! state stores (RPC forks, LevelDB/MDBX/Pebble, custom Go/Rust/Python/Node hosts).
//!
//! Lazily fetches accounts, contract bytecode, and storage slots from caller-provided
//! C callbacks and caches them in an in-memory `Database` overlay so snapshots,
//! nested call reverts, `simulate()`, and `dumpState()` work without extra host
//! round-trips or leaking reverted writes.

const std = @import("std");
const invariant = @import("internal/invariant.zig");
const Database = @import("storage/database.zig").Database;
const Account = @import("storage/database_interface_account.zig").Account;

/// Account metadata returned by `GuillotineHostVTable.get_account`.
pub const GuillotineHostAccount = extern struct {
    /// Account balance as 32-byte big-endian u256.
    balance: [32]u8,
    /// Account nonce.
    nonce: u64,
    /// True for every existing record, including accounts with only storage.
    exists: bool,
};

/// C callback table for external read-through state loading.
///
/// Any callback may be NULL to treat that domain as empty (defaulting to the
/// local overlay populated via `guillotine_set_*`). Returning `false` from
/// `get_account` or `get_storage` signals a host I/O error and aborts execution
/// with a host failure rather than silently treating the state as zero.
pub const GuillotineHostVTable = extern struct {
    /// Populate `*out` for `address`. Return `true` on success (even when
    /// `out->exists == false`), or `false` on host I/O failure.
    get_account: ?*const fn (
        ctx: ?*anyopaque,
        address: *const [20]u8,
        out: *GuillotineHostAccount,
    ) callconv(.c) bool = null,
    /// Populate `*value_out` (big-endian u256) for `(address, key)`. Return `true`
    /// on success (zero-fill when absent), or `false` on host I/O failure.
    get_storage: ?*const fn (
        ctx: ?*anyopaque,
        address: *const [20]u8,
        key: *const [32]u8,
        value_out: *[32]u8,
    ) callconv(.c) bool = null,
    /// Query or copy contract bytecode for `address`. When `buf == NULL` or
    /// `buf_len == 0`, return the full bytecode length in bytes. Otherwise copy up
    /// to `buf_len` bytes into `buf` and return the number of bytes copied.
    /// A copy must report exactly the queried length or loading fails.
    get_code: ?*const fn (
        ctx: ?*anyopaque,
        address: *const [20]u8,
        buf: ?[*]u8,
        buf_len: usize,
    ) callconv(.c) usize = null,
};

/// A separate type and constructor preserve the size of the original host table.
/// Report whether host storage contains any non-zero slot outside the supplied
/// big-endian keys. Those slots are shadowed by local zeroes. False means I/O error.
pub const GuillotineHostVTableV2 = extern struct {
    base: GuillotineHostVTable,
    has_storage: ?*const fn (
        ctx: ?*anyopaque,
        address: *const [20]u8,
        excluded: ?[*]const [32]u8,
        count: usize,
        out: *bool,
    ) callconv(.c) bool,
};

/// Read-through caching database backed by a `GuillotineHostVTable`.
pub const CallbackHostDb = struct {
    pub const Error = Database.Error;
    pub const defer_code_on_balance = true;

    const SlotKey = struct { address: [20]u8, key: u256 };

    // A balance read can cache metadata without claiming code has been installed.
    // Only a full load or a local account edit sets complete.
    const State = struct {
        raw: ?GuillotineHostAccount = null,
        complete: bool = false,
        cleared: bool = false,
        // Whether the host lacks the account; null until the host was asked.
        // A local edit sets complete without answering this.
        absent: ?bool = null,
    };
    const Change = struct { address: [20]u8, prior: ?State };
    const SnapMark = struct { id: ?u64, acc_len: usize, stor_len: usize };
    const View = struct { mark: SnapMark, snap_len: usize };

    inner: Database,
    vtable: GuillotineHostVTable,
    presence: @FieldType(GuillotineHostVTableV2, "has_storage") = null,
    user_ctx: ?*anyopaque,
    loaded_accounts: std.AutoHashMap([20]u8, State),
    loaded_storage: std.AutoHashMap(SlotKey, void),
    loaded_account_log: std.ArrayList(Change) = .empty,
    loaded_storage_log: std.ArrayList(SlotKey) = .empty,
    snap_marks: std.ArrayList(SnapMark) = .empty,
    failure: ?Error = null,
    views: std.ArrayList(View) = .empty,

    fn mark(self: *const CallbackHostDb, id: ?u64) SnapMark {
        return .{
            .id = id,
            .acc_len = self.loaded_account_log.items.len,
            .stor_len = self.loaded_storage_log.items.len,
        };
    }

    fn recording(self: *const CallbackHostDb) bool {
        return self.snap_marks.items.len != 0 or self.views.items.len != 0;
    }

    // Nested views own one private inner snapshot. Never let an in-view
    // commit/revert close it or a snapshot belonging to the caller.
    fn floor(self: *const CallbackHostDb) usize {
        const view = self.views.last() orelse return 0;
        return view.snap_len + @as(usize, @intFromBool(self.views.items.len > 1));
    }

    pub fn begin_ephemeral_view(self: *CallbackHostDb) Error!void {
        const nested = self.views.items.len != 0;
        try self.views.ensureUnusedCapacity(self.inner.allocator, 1);
        if (nested) try self.snap_marks.ensureUnusedCapacity(self.inner.allocator, 1);
        try self.inner.begin_ephemeral_view();
        const view = View{ .mark = self.mark(null), .snap_len = self.snap_marks.items.len };
        self.views.appendAssumeCapacity(view);
        if (nested) self.snap_marks.appendAssumeCapacity(view.mark);
    }

    pub fn discard_ephemeral_view(self: *CallbackHostDb) void {
        const saved = self.views.last() orelse return;
        self.inner.revert_to_depth(self.floor());
        self.inner.discard_ephemeral_view();
        self.rollbackLoadedTo(saved.mark);
        self.snap_marks.shrinkRetainingCapacity(saved.snap_len);
        _ = self.views.pop();
        invariant.assert(
            self.snap_marks.items.len == self.inner.snapshot_depth(),
            "CallbackHostDb.discard_ephemeral_view: snapshot depth mismatch",
        );
    }

    pub fn init(allocator: std.mem.Allocator, vtable: GuillotineHostVTable, user_ctx: ?*anyopaque) CallbackHostDb {
        return initV2(allocator, .{ .base = vtable, .has_storage = null }, user_ctx);
    }

    pub fn initV2(allocator: std.mem.Allocator, vtable: GuillotineHostVTableV2, user_ctx: ?*anyopaque) CallbackHostDb {
        return .{
            .inner = Database.init(allocator),
            .vtable = vtable.base,
            .presence = vtable.has_storage,
            .user_ctx = user_ctx,
            .loaded_accounts = std.AutoHashMap([20]u8, State).init(allocator),
            .loaded_storage = std.AutoHashMap(SlotKey, void).init(allocator),
        };
    }

    pub fn deinit(self: *CallbackHostDb) void {
        while (self.views.items.len != 0) self.discard_ephemeral_view();
        self.views.deinit(self.inner.allocator);
        self.snap_marks.deinit(self.inner.allocator);
        self.loaded_account_log.deinit(self.inner.allocator);
        self.loaded_storage_log.deinit(self.inner.allocator);
        self.loaded_accounts.deinit();
        self.loaded_storage.deinit();
        self.inner.deinit();
    }

    fn recordFailure(self: *CallbackHostDb, err: Error) void {
        if (self.failure == null) self.failure = err;
    }

    fn noteFailure(self: *CallbackHostDb, err: Error) Error {
        self.recordFailure(err);
        return err;
    }

    // Reserve marker and journal space before mutating the inner database.
    fn reserveAccount(self: *CallbackHostDb, address: [20]u8) Error!void {
        if (!self.loaded_accounts.contains(address)) try self.loaded_accounts.ensureUnusedCapacity(1);
        if (self.recording()) try self.loaded_account_log.ensureUnusedCapacity(self.inner.allocator, 1);
    }

    fn publishAccount(self: *CallbackHostDb, address: [20]u8, state: State) void {
        if (self.recording()) {
            self.loaded_account_log.appendAssumeCapacity(.{
                .address = address,
                .prior = self.loaded_accounts.get(address),
            });
        }
        self.loaded_accounts.putAssumeCapacity(address, state);
    }

    fn rollbackLoadedTo(self: *CallbackHostDb, saved: SnapMark) void {
        invariant.assert(saved.acc_len <= self.loaded_account_log.items.len, "CallbackHostDb: invalid account mark");
        invariant.assert(saved.stor_len <= self.loaded_storage_log.items.len, "CallbackHostDb: invalid storage mark");
        while (self.loaded_account_log.items.len > saved.acc_len) {
            const change = self.loaded_account_log.pop().?;
            if (change.prior) |prior| {
                self.loaded_accounts.putAssumeCapacity(change.address, prior);
            } else {
                _ = self.loaded_accounts.remove(change.address);
            }
        }
        while (self.loaded_storage_log.items.len > saved.stor_len) {
            _ = self.loaded_storage.remove(self.loaded_storage_log.pop().?);
        }
    }

    fn loadAccount(self: *CallbackHostDb, address: [20]u8, balance_only: bool) Error!void {
        errdefer self.recordFailure(error.OutOfMemory);
        var state = self.loaded_accounts.get(address) orelse State{};
        if (state.complete or (balance_only and state.raw != null)) return;
        try self.reserveAccount(address);
        if (self.vtable.get_account) |get_acc| {
            if (state.raw == null) {
                var raw = GuillotineHostAccount{ .balance = @splat(0), .nonce = 0, .exists = false };
                if (!get_acc(self.user_ctx, &address, &raw)) return self.noteFailure(error.DatabaseCorrupted);
                state.raw = raw;
                state.absent = !raw.exists;
            }
            const raw = state.raw.?;
            if (raw.exists) {
                if (balance_only and self.vtable.get_code != null) return self.publishAccount(address, state);
                try self.inner.set_account(address, .{
                    .balance = std.mem.readInt(u256, &raw.balance, .big),
                    .nonce = raw.nonce,
                    .code_hash = try self.loadCode(address),
                    .storage_root = @splat(0),
                });
            }
        }
        state.raw = null;
        state.complete = true;
        self.publishAccount(address, state);
    }

    // True when the host certified that it has no such account. Asks the host
    // when a local edit came first, and leaves that local account in place.
    fn hostAbsent(self: *CallbackHostDb, address: [20]u8) Error!bool {
        try self.loadAccount(address, true);
        var state = self.loaded_accounts.get(address) orelse State{};
        if (state.absent) |absent| return absent;
        const get_acc = self.vtable.get_account orelse return false;
        try self.reserveAccount(address);
        var raw = GuillotineHostAccount{ .balance = @splat(0), .nonce = 0, .exists = false };
        if (!get_acc(self.user_ctx, &address, &raw)) return self.noteFailure(error.DatabaseCorrupted);
        state.absent = !raw.exists;
        self.publishAccount(address, state);
        return !raw.exists;
    }

    fn loadCode(self: *CallbackHostDb, address: [20]u8) Error![32]u8 {
        const get = self.vtable.get_code orelse return @splat(0);
        const len = get(self.user_ctx, &address, null, 0);
        if (len == 0) return @splat(0);
        const buf = try self.inner.allocator.alloc(u8, len);
        defer self.inner.allocator.free(buf);
        if (get(self.user_ctx, &address, buf.ptr, len) != len) return self.noteFailure(error.DatabaseCorrupted);
        return self.inner.set_code(buf);
    }

    fn ensureStorageLoaded(self: *CallbackHostDb, address: [20]u8, key: u256) Error!void {
        const sk = SlotKey{ .address = address, .key = key };
        if (self.loaded_storage.contains(sk)) return;
        if (self.loaded_accounts.get(address)) |state| {
            if (state.cleared) return;
        }
        const get_slot = self.vtable.get_storage orelse return;
        var key_be: [32]u8 = undefined;
        std.mem.writeInt(u256, &key_be, key, .big);
        var val_be: [32]u8 = @splat(0);
        if (!get_slot(self.user_ctx, &address, &key_be, &val_be)) return self.noteFailure(error.DatabaseCorrupted);
        try self.installSlot(sk, std.mem.readInt(u256, &val_be, .big), true);
    }

    fn installSlot(self: *CallbackHostDb, sk: SlotKey, value: u256, fetched: bool) Error!void {
        errdefer self.recordFailure(error.OutOfMemory);
        if (self.loaded_storage.contains(sk)) return self.inner.set_storage(sk.address, sk.key, value);
        try self.loaded_storage.ensureUnusedCapacity(1);
        if (self.recording()) try self.loaded_storage_log.ensureUnusedCapacity(self.inner.allocator, 1);
        if (!fetched or value != 0) try self.inner.set_storage(sk.address, sk.key, value);
        self.loaded_storage.putAssumeCapacity(sk, {});
        if (self.recording()) self.loaded_storage_log.appendAssumeCapacity(sk);
    }

    pub fn get_account(self: *CallbackHostDb, address: [20]u8) Error!?Account {
        try self.loadAccount(address, false);
        return self.inner.get_account(address);
    }

    pub fn set_account(self: *CallbackHostDb, address: [20]u8, account: Account) Error!void {
        errdefer self.recordFailure(error.OutOfMemory);
        var state = self.loaded_accounts.get(address) orelse State{};
        if (state.complete) return self.inner.set_account(address, account);
        try self.reserveAccount(address);
        try self.inner.set_account(address, account);
        state.raw = null;
        state.complete = true;
        self.publishAccount(address, state);
    }

    pub fn delete_account(self: *CallbackHostDb, address: [20]u8) Error!void {
        errdefer self.recordFailure(error.OutOfMemory);
        try self.reserveAccount(address);
        try self.inner.delete_account(address);
        self.publishAccount(address, .{ .complete = true, .cleared = true });
    }

    pub fn account_exists(self: *CallbackHostDb, address: [20]u8) bool {
        self.loadAccount(address, false) catch |err| {
            self.recordFailure(err);
            return false;
        };
        return self.inner.account_exists(address);
    }

    pub fn get_balance(self: *CallbackHostDb, address: [20]u8) Error!u256 {
        try self.loadAccount(address, true);
        if (self.loaded_accounts.get(address)) |state| {
            if (state.raw) |raw| return std.mem.readInt(u256, &raw.balance, .big);
        }
        return self.inner.get_balance(address);
    }

    pub fn set_balance(self: *CallbackHostDb, address: [20]u8, balance: u256) Error!void {
        try self.loadAccount(address, false);
        return self.inner.set_balance(address, balance);
    }

    pub fn get_storage(self: *CallbackHostDb, address: [20]u8, key: u256) Error!u256 {
        try self.ensureStorageLoaded(address, key);
        return self.inner.get_storage(address, key);
    }

    pub fn read_storage(self: *CallbackHostDb, address: [20]u8, key: u256) u256 {
        return self.get_storage(address, key) catch |err| {
            self.recordFailure(err);
            return 0;
        };
    }

    pub fn set_storage(self: *CallbackHostDb, address: [20]u8, key: u256, value: u256) Error!void {
        return self.installSlot(.{ .address = address, .key = key }, value, false);
    }

    // null requires an authoritative host answer for keys outside the local map.
    fn storageDecision(local: bool, cleared: bool) ?bool {
        if (local) return true;
        if (cleared) return false;
        return null;
    }

    pub fn has_storage(self: *CallbackHostDb, address: [20]u8) Error!bool {
        errdefer self.recordFailure(error.OutOfMemory);
        const state = self.loaded_accounts.get(address) orelse State{};
        if (storageDecision(try self.inner.has_storage(address), state.cleared)) |answer| return answer;
        const query = self.presence orelse {
            // Legacy hosts certify absence through get_account. Point reads alone
            // cannot rule out unseen slots for an existing account.
            if (self.vtable.get_storage == null) return false;
            if (try self.hostAbsent(address)) return false;
            return self.noteFailure(error.DatabaseCorrupted);
        };
        // Every visible local slot is zero here. Pass only this address's keys,
        // skipping base keys shadowed by the simulation overlay.
        var excluded: std.ArrayList([32]u8) = .empty;
        defer excluded.deinit(self.inner.allocator);
        const overlay = self.views.items.len != 0;
        var base = self.inner.storage.accountIterator(address);
        while (base.next()) |slot| {
            if (overlay and self.inner.overlay_storage.contains(.{ .address = address, .key = slot.key })) continue;
            try excluded.append(self.inner.allocator, @bitCast(std.mem.nativeToBig(u256, slot.key)));
        }
        if (overlay) {
            var it = self.inner.overlay_storage.accountIterator(address);
            while (it.next()) |slot| {
                try excluded.append(self.inner.allocator, @bitCast(std.mem.nativeToBig(u256, slot.key)));
            }
        }
        const keys = if (excluded.items.len == 0) null else excluded.items.ptr;
        var present = false;
        if (!query(self.user_ctx, &address, keys, excluded.items.len, &present)) {
            return self.noteFailure(error.DatabaseCorrupted);
        }
        return present;
    }

    pub fn clear_account_storage(self: *CallbackHostDb, address: [20]u8) Error!void {
        errdefer self.recordFailure(error.OutOfMemory);
        var state = self.loaded_accounts.get(address) orelse State{};
        if (state.cleared) return self.inner.clear_account_storage(address);
        try self.reserveAccount(address);
        try self.inner.clear_account_storage(address);
        state.cleared = true;
        self.publishAccount(address, state);
    }

    pub fn get_transient_storage(self: *CallbackHostDb, address: [20]u8, key: u256) Error!u256 {
        return self.inner.get_transient_storage(address, key);
    }

    pub fn set_transient_storage(self: *CallbackHostDb, address: [20]u8, key: u256, value: u256) Error!void {
        return self.inner.set_transient_storage(address, key, value);
    }

    pub fn clear_transient_storage(self: *CallbackHostDb) void {
        self.inner.clear_transient_storage();
    }

    pub fn get_code(self: *CallbackHostDb, code_hash: [32]u8) Error![]const u8 {
        return self.inner.get_code(code_hash);
    }

    pub fn set_code(self: *CallbackHostDb, code: []const u8) Error![32]u8 {
        return self.inner.set_code(code);
    }

    pub fn create_snapshot(self: *CallbackHostDb) Error!u64 {
        try self.snap_marks.ensureUnusedCapacity(self.inner.allocator, 1);
        const id = try self.inner.create_snapshot();
        self.snap_marks.appendAssumeCapacity(self.mark(id));
        invariant.assert(self.snap_marks.items.len == self.inner.snapshot_depth(), "CallbackHostDb: snapshot mismatch");
        return id;
    }

    fn snapshotIndex(self: *CallbackHostDb, id: u64) Error!usize {
        var idx = self.snap_marks.items.len;
        const boundary = self.floor();
        while (idx > boundary) {
            idx -= 1;
            if (self.snap_marks.items[idx].id == id) return idx;
        }
        return error.SnapshotNotFound;
    }

    pub fn revert_to_snapshot(self: *CallbackHostDb, id: u64) Error!void {
        self.revert_to_depth(try self.snapshotIndex(id));
    }

    pub fn commit_snapshot(self: *CallbackHostDb, id: u64) Error!void {
        const idx = try self.snapshotIndex(id);
        try self.inner.commit_snapshot(id);
        _ = self.snap_marks.orderedRemove(idx);
        self.clearCommitted();
    }

    fn clearCommitted(self: *CallbackHostDb) void {
        if (self.recording()) return;
        self.loaded_account_log.clearRetainingCapacity();
        self.loaded_storage_log.clearRetainingCapacity();
    }

    pub fn snapshot_depth(self: *const CallbackHostDb) usize {
        return self.inner.snapshot_depth();
    }

    pub fn commit_to_depth(self: *CallbackHostDb, depth: usize) void {
        const target = @max(self.floor(), depth);
        if (target >= self.snap_marks.items.len) return;
        self.inner.commit_to_depth(target);
        self.snap_marks.shrinkRetainingCapacity(target);
        self.clearCommitted();
    }

    pub fn revert_to_depth(self: *CallbackHostDb, depth: usize) void {
        const target = @max(self.floor(), depth);
        if (target >= self.snap_marks.items.len) return;
        self.inner.revert_to_depth(target);
        self.rollbackLoadedTo(self.snap_marks.items[target]);
        self.snap_marks.shrinkRetainingCapacity(target);
        self.clearCommitted();
    }
};

test "CallbackHostDb lazily loads accounts, code, and storage once and caches" {
    const Mock = struct {
        account_calls: usize = 0,
        storage_calls: usize = 0,
        code_calls: usize = 0,
        fail_next: bool = false,

        fn getAccount(raw: ?*anyopaque, addr: *const [20]u8, out: *GuillotineHostAccount) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.account_calls += 1;
            if (self.fail_next) return false;
            if (addr[19] == 0xAA) {
                std.mem.writeInt(u256, &out.balance, 9_000, .big);
                out.nonce = 7;
                out.exists = true;
            } else {
                out.exists = false;
            }
            return true;
        }

        fn getStorage(raw: ?*anyopaque, _: *const [20]u8, key: *const [32]u8, out: *[32]u8) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.storage_calls += 1;
            if (self.fail_next) return false;
            const k = std.mem.readInt(u256, key, .big);
            std.mem.writeInt(u256, out, k + 100, .big);
            return true;
        }

        fn getCode(raw: ?*anyopaque, addr: *const [20]u8, buf: ?[*]u8, buf_len: usize) callconv(.c) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.code_calls += 1;
            if (addr[19] != 0xAA) return 0;
            const bytecode = [_]u8{ 0x60, 0x01, 0x00 };
            if (buf == null or buf_len == 0) return bytecode.len;
            const n = @min(buf_len, bytecode.len);
            @memcpy(buf.?[0..n], bytecode[0..n]);
            return n;
        }
    };

    var mock = Mock{};
    var db = CallbackHostDb.init(std.testing.allocator, .{
        .get_account = Mock.getAccount,
        .get_storage = Mock.getStorage,
        .get_code = Mock.getCode,
    }, &mock);
    defer db.deinit();

    var addr: [20]u8 = @splat(0);
    addr[19] = 0xAA;

    const acc1 = (try db.get_account(addr)).?;
    try std.testing.expectEqual(@as(u256, 9_000), acc1.balance);
    try std.testing.expectEqual(@as(u64, 7), acc1.nonce);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01, 0x00 }, try db.get_code(acc1.code_hash));

    // Second read hits cache; host is not called again.
    _ = try db.get_account(addr);
    try std.testing.expectEqual(@as(usize, 1), mock.account_calls);

    // Storage lazy read + cache
    try std.testing.expectEqual(@as(u256, 105), try db.get_storage(addr, 5));
    try std.testing.expectEqual(@as(u256, 105), try db.get_storage(addr, 5));
    try std.testing.expectEqual(@as(usize, 1), mock.storage_calls);

    // Reverting a snapshot that lazily hydrated a new account/slot must not poison the cache.
    var db2 = CallbackHostDb.init(std.testing.allocator, .{
        .get_account = Mock.getAccount,
        .get_storage = Mock.getStorage,
        .get_code = Mock.getCode,
    }, &mock);
    defer db2.deinit();
    const snap = try db2.create_snapshot();
    const loaded_in_snap = (try db2.get_account(addr)).?;
    try std.testing.expectEqual(@as(u256, 9_000), loaded_in_snap.balance);
    try std.testing.expectEqual(@as(u256, 107), try db2.get_storage(addr, 7));
    try db2.revert_to_snapshot(snap);
    // Subsequent reads after revert must still see the host account and storage slot.
    const after_revert = (try db2.get_account(addr)).?;
    try std.testing.expectEqual(@as(u256, 9_000), after_revert.balance);
    try std.testing.expectEqual(@as(u256, 107), try db2.get_storage(addr, 7));

    // Host failure records db.failure and propagates error.
    mock.fail_next = true;
    try std.testing.expectError(error.DatabaseCorrupted, db.get_storage(addr, 6));
    try std.testing.expectEqual(@as(?CallbackHostDb.Error, error.DatabaseCorrupted), db.failure);
}

test "CallbackHostDb commit_to_depth, revert_to_depth, null callbacks, and set_code" {
    const allocator = std.testing.allocator;
    // Null callbacks behave like an isolated local Database with snapshot/commit/revert.
    var db = CallbackHostDb.init(allocator, .{
        .get_account = null,
        .get_storage = null,
        .get_code = null,
    }, null);
    defer db.deinit();

    const addr: [20]u8 = @splat(0x33);
    try std.testing.expectEqual(@as(?Account, null), try db.get_account(addr));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 1));

    const code = [_]u8{ 0x60, 0x2a, 0x00 };
    const hash = try db.set_code(&code);
    try std.testing.expectEqualSlices(u8, &code, try db.get_code(hash));

    const d0 = db.snapshot_depth();
    _ = try db.create_snapshot();
    try db.set_storage(addr, 1, 42);
    const d1 = db.snapshot_depth();
    _ = try db.create_snapshot();
    try db.set_storage(addr, 1, 99);
    try std.testing.expectEqual(@as(u256, 99), try db.get_storage(addr, 1));

    db.revert_to_depth(d1);
    try std.testing.expectEqual(@as(u256, 42), try db.get_storage(addr, 1));
    db.commit_to_depth(d0);
    try std.testing.expectEqual(@as(usize, 0), db.snap_marks.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.loaded_account_log.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.loaded_storage_log.items.len);
    try std.testing.expectEqual(@as(u256, 42), try db.get_storage(addr, 1));
}

test "CallbackHostDb rejects partial and oversized code, retries after every failed allocation" {
    const Host = struct {
        reported: usize = 32,
        reads: usize = 0,
        fn account(_: ?*anyopaque, _: *const [20]u8, out: *GuillotineHostAccount) callconv(.c) bool {
            out.exists = true;
            out.balance[31] = 9;
            return true;
        }
        fn code(ctx: ?*anyopaque, _: *const [20]u8, buf: ?[*]u8, len: usize) callconv(.c) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.reads += 1;
            if (buf) |ptr| {
                @memset(ptr[0..@min(len, self.reported)], 0x5b);
                return self.reported;
            }
            return 32;
        }
    };
    const addr: [20]u8 = @splat(1);
    const vt = GuillotineHostVTable{ .get_account = Host.account, .get_code = Host.code };
    for ([_]usize{ 0, 16, 31, 33, std.math.maxInt(usize) }) |n| {
        var host = Host{ .reported = n };
        var db = CallbackHostDb.init(std.testing.allocator, vt, &host);
        defer db.deinit();
        try std.testing.expectError(error.DatabaseCorrupted, db.get_account(addr));
        try std.testing.expectEqual(error.DatabaseCorrupted, db.failure.?);
        try std.testing.expect(!db.loaded_accounts.contains(addr));
        try std.testing.expect(!db.inner.account_exists(addr));
        host.reported = 32;
        db.failure = null;
        const acc = (try db.get_account(addr)).?;
        try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x5b)), try db.get_code(acc.code_hash));
    }
    for (0..64) |index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var host = Host{};
        var db = CallbackHostDb.init(failing.allocator(), vt, &host);
        defer db.deinit();
        failing.fail_index = failing.alloc_index + index;
        const result = db.get_account(addr);
        failing.fail_index = std.math.maxInt(usize);
        if (result) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(err, db.failure.?);
            try std.testing.expect(!db.loaded_accounts.contains(addr));
            db.failure = null;
            const acc = (try db.get_account(addr)).?;
            try std.testing.expectEqual(@as(usize, 32), (try db.get_code(acc.code_hash)).len);
        }
    } else return error.AllocationSweepIncomplete;
}

test "CallbackHostDb balance defers code until account read and preserves delegation across nested views" {
    const Host = struct {
        accounts: usize = 0,
        calls: usize = 0,
        const designator = [_]u8{ 0xef, 0x01, 0x00 } ++ @as([20]u8, @splat(0x42));
        fn account(ctx: ?*anyopaque, _: *const [20]u8, out: *GuillotineHostAccount) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.accounts += 1;
            out.exists = true;
            out.balance[31] = 8;
            return true;
        }
        fn code(ctx: ?*anyopaque, _: *const [20]u8, buf: ?[*]u8, _: usize) callconv(.c) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (buf) |ptr| @memcpy(ptr[0..designator.len], &designator);
            return designator.len;
        }
    };
    var host = Host{};
    var db = CallbackHostDb.init(std.testing.allocator, .{ .get_account = Host.account, .get_code = Host.code }, &host);
    defer db.deinit();
    const addr: [20]u8 = @splat(7);
    for (0..32) |_| try std.testing.expectEqual(@as(u256, 8), try db.get_balance(addr));
    try std.testing.expectEqual(@as(usize, 0), host.calls);
    try db.begin_ephemeral_view();
    _ = try db.create_snapshot();
    try db.set_balance(addr, 11);
    db.commit_to_depth(0);
    try db.begin_ephemeral_view();
    const nested = try db.create_snapshot();
    try db.set_balance(addr, 13);
    try db.commit_snapshot(nested);
    db.discard_ephemeral_view();
    try std.testing.expectEqual(@as(u256, 11), try db.get_balance(addr));
    db.discard_ephemeral_view();
    try std.testing.expectEqual(@as(u256, 8), try db.get_balance(addr));
    const restored = (try db.get_account(addr)).?;
    try std.testing.expectEqual(@as([20]u8, @splat(0x42)), restored.delegated_address.?.bytes);
    try std.testing.expectEqual(@as(usize, 1), host.accounts);
    try std.testing.expectEqual(@as(usize, 4), host.calls);
}

test "CallbackHostDb checks unseen storage, excludes local zeros, and restores wipes on rollback" {
    const Host = struct {
        fail: bool = false,
        fn slot(_: ?*anyopaque, _: *const [20]u8, key: *const [32]u8, out: *[32]u8) callconv(.c) bool {
            if (std.mem.readInt(u256, key, .big) == 42) out[31] = 7;
            return true;
        }
        fn present(
            ctx: ?*anyopaque,
            _: *const [20]u8,
            excluded: ?[*]const [32]u8,
            count: usize,
            out: *bool,
        ) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail) return false;
            out.* = true;
            for (0..count) |i| {
                if (std.mem.readInt(u256, &excluded.?[i], .big) == 42) out.* = false;
            }
            return true;
        }
    };
    var host = Host{};
    const addr: [20]u8 = @splat(1);
    var db = CallbackHostDb.initV2(std.testing.allocator, .{
        .base = .{ .get_storage = Host.slot },
        .has_storage = Host.present,
    }, &host);
    defer db.deinit();
    try std.testing.expect(try db.has_storage(addr));
    host.fail = true;
    try std.testing.expectError(error.DatabaseCorrupted, db.has_storage(addr));
    try std.testing.expectEqual(error.DatabaseCorrupted, db.failure.?);
    db.failure = null;
    host.fail = false;
    const outer = try db.create_snapshot();
    try db.clear_account_storage(addr);
    try std.testing.expect(!try db.has_storage(addr));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 42));
    try db.set_storage(addr, 4, 99);
    try std.testing.expect(try db.has_storage(addr));
    try db.revert_to_snapshot(outer);
    try std.testing.expectEqual(@as(u256, 7), try db.get_storage(addr, 42));
    try std.testing.expect(try db.has_storage(addr));
    try db.begin_ephemeral_view();
    try db.set_storage(addr, 42, 0);
    try std.testing.expect(!try db.has_storage(addr));
    db.discard_ephemeral_view();
    try std.testing.expect(try db.has_storage(addr));
    try db.delete_account(addr);
    try std.testing.expect(!try db.has_storage(addr));
}

test "CallbackHostDb journal fuzz compares nested views and commits with flat storage" {
    const Host = struct {
        fn slot(_: ?*anyopaque, _: *const [20]u8, key: *const [32]u8, out: *[32]u8) callconv(.c) bool {
            if (std.mem.readInt(u256, key, .big) == 5) out[31] = 7;
            return true;
        }
        fn present(
            _: ?*anyopaque,
            _: *const [20]u8,
            keys: ?[*]const [32]u8,
            len: usize,
            out: *bool,
        ) callconv(.c) bool {
            out.* = true;
            for (0..len) |idx| {
                if (std.mem.readInt(u256, &keys.?[idx], .big) == 5) out.* = false;
            }
            return true;
        }
    };
    const addr: [20]u8 = @splat(2);
    var db = CallbackHostDb.initV2(std.testing.allocator, .{
        .base = .{ .get_storage = Host.slot },
        .has_storage = Host.present,
    }, null);
    defer db.deinit();
    var generator = std.Random.DefaultPrng.init(0xc011_1510_7610);
    const random = generator.random();
    var oracle: [8]u256 = @splat(0);
    oracle[5] = 7;
    for (0..128) |_| {
        const base = try db.create_snapshot();
        try db.begin_ephemeral_view();
        for (0..4) |_| {
            const saved = oracle;
            try db.begin_ephemeral_view();
            const first = try db.create_snapshot();
            const second = try db.create_snapshot();
            try db.commit_snapshot(first);
            for (0..8) |_| {
                const key = random.int(u3);
                switch (random.int(u2)) {
                    0 => try std.testing.expectEqual(oracle[key], try db.get_storage(addr, key)),
                    1 => {
                        try db.clear_account_storage(addr);
                        oracle = @splat(0);
                    },
                    else => {
                        const value = random.int(u2);
                        try db.set_storage(addr, key, value);
                        oracle[key] = value;
                    },
                }
                try std.testing.expectEqual(!std.mem.allEqual(u256, &oracle, 0), try db.has_storage(addr));
            }
            if (random.boolean()) try db.commit_snapshot(second) else try db.revert_to_snapshot(second);
            db.discard_ephemeral_view();
            oracle = saved;
            const next = random.int(u3);
            try std.testing.expectEqual(oracle[next], try db.get_storage(addr, next));
            oracle[next] = random.int(u3);
            try db.set_storage(addr, next, oracle[next]);
        }
        db.discard_ephemeral_view();
        try db.revert_to_snapshot(base);
        oracle = @splat(0);
        oracle[5] = 7;
        try std.testing.expect(try db.has_storage(addr));
        try std.testing.expectEqual(@as(usize, 0), db.loaded_storage.count());
    }
}

test "CallbackHostDb repeated view allocation and host calls stay independent of warm slots" {
    const Host = struct {
        fn slot(ctx: ?*anyopaque, _: *const [20]u8, _: *const [32]u8, out: *[32]u8) callconv(.c) bool {
            const calls: *usize = @ptrCast(@alignCast(ctx.?));
            calls.* += 1;
            out.* = @splat(0);
            return true;
        }
    };
    for ([_]usize{ 0, 10_000, 100_000 }) |warm| {
        var counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var calls: usize = 0;
        var db = CallbackHostDb.init(counts.allocator(), .{ .get_storage = Host.slot }, &calls);
        defer db.deinit();
        const addr: [20]u8 = @splat(1);
        for (0..warm) |key| _ = try db.get_storage(addr, key);
        for (0..17) |pass| {
            const before = counts.allocated_bytes;
            try db.begin_ephemeral_view();
            const snap = try db.create_snapshot();
            _ = try db.get_storage(addr, warm);
            _ = try db.get_storage(addr, warm);
            try db.commit_snapshot(snap);
            db.discard_ephemeral_view();
            if (pass > 0) try std.testing.expectEqual(before, counts.allocated_bytes);
            try std.testing.expectEqual(warm, db.loaded_storage.count());
            try std.testing.expectEqual(warm + pass + 1, calls);
        }
    }
}

test "CallbackHostDb storage decision agrees with overlay precedence for every key" {
    // For any single key, host storage and a clear are booleans, and the
    // overlay is absent, zero, or nonzero. The address query takes OR over
    // these witnesses: any local nonzero short-circuits the whole query.
    comptime {
        const bits = [_]bool{ false, true };
        for (bits) |host| {
            for (bits) |cleared| {
                for ([_]?bool{ null, false, true }) |local| {
                    const visible = local orelse (!cleared and host);
                    const query = host and local == null;
                    const decision = CallbackHostDb.storageDecision(local orelse false, cleared) orelse query;
                    if (visible != decision) @compileError("host storage precedence mismatch");
                }
            }
        }
    }
}

test "CallbackHostDb legacy host certifies absence for an account set locally before any read" {
    const Host = struct {
        exists: bool = false,
        fail: bool = false,
        calls: usize = 0,
        fn account(ctx: ?*anyopaque, _: *const [20]u8, out: *GuillotineHostAccount) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.fail) return false;
            out.exists = self.exists;
            return true;
        }
        fn slot(_: ?*anyopaque, _: *const [20]u8, _: *const [32]u8, out: *[32]u8) callconv(.c) bool {
            out.* = @splat(0);
            return true;
        }
    };
    const vt = GuillotineHostVTable{ .get_account = Host.account, .get_storage = Host.slot };
    const addr: [20]u8 = @splat(3);
    var local = Account.zero();
    local.nonce = 3;
    {
        // The host is asked once and the local account stays in place.
        var host = Host{};
        var db = CallbackHostDb.init(std.testing.allocator, vt, &host);
        defer db.deinit();
        try db.set_account(addr, local);
        for (0..2) |_| try std.testing.expect(!try db.has_storage(addr));
        try std.testing.expectEqual(@as(usize, 1), host.calls);
        try std.testing.expectEqual(@as(?CallbackHostDb.Error, null), db.failure);
        try std.testing.expectEqual(@as(u64, 3), (try db.get_account(addr)).?.nonce);
    }
    {
        // A revert drops the cached answer together with the local account.
        var host = Host{};
        var db = CallbackHostDb.init(std.testing.allocator, vt, &host);
        defer db.deinit();
        const snap = try db.create_snapshot();
        try db.set_account(addr, local);
        try std.testing.expect(!try db.has_storage(addr));
        try db.revert_to_snapshot(snap);
        try std.testing.expect(!db.loaded_accounts.contains(addr));
        try std.testing.expectEqual(@as(?Account, null), try db.get_account(addr));
        try std.testing.expect(!try db.has_storage(addr));
        try std.testing.expectEqual(@as(?CallbackHostDb.Error, null), db.failure);
    }
    {
        // An account the host holds may still have unseen slots.
        var host = Host{ .exists = true };
        var db = CallbackHostDb.init(std.testing.allocator, vt, &host);
        defer db.deinit();
        try db.set_account(addr, local);
        try std.testing.expectError(error.DatabaseCorrupted, db.has_storage(addr));
        try std.testing.expectEqual(error.DatabaseCorrupted, db.failure.?);
        try std.testing.expectEqual(@as(u64, 3), (try db.get_account(addr)).?.nonce);
    }
    {
        // A failed query is reported and not cached.
        var host = Host{ .fail = true };
        var db = CallbackHostDb.init(std.testing.allocator, vt, &host);
        defer db.deinit();
        try db.set_account(addr, local);
        try std.testing.expectError(error.DatabaseCorrupted, db.has_storage(addr));
        try std.testing.expectEqual(error.DatabaseCorrupted, db.failure.?);
        host.fail = false;
        db.failure = null;
        try std.testing.expect(!try db.has_storage(addr));
    }
}

test "CallbackHostDb legacy host can certify absence but cannot infer empty storage from point reads" {
    const Host = struct {
        fn account(_: ?*anyopaque, addr: *const [20]u8, out: *GuillotineHostAccount) callconv(.c) bool {
            out.exists = addr[0] == 1;
            return true;
        }
        fn slot(_: ?*anyopaque, _: *const [20]u8, _: *const [32]u8, out: *[32]u8) callconv(.c) bool {
            out.* = @splat(0);
            return true;
        }
    };
    var db = CallbackHostDb.init(std.testing.allocator, .{
        .get_account = Host.account,
        .get_storage = Host.slot,
    }, null);
    defer db.deinit();
    try std.testing.expect(!try db.has_storage(@splat(0)));
    _ = try db.get_storage(@splat(1), 4);
    try std.testing.expectError(error.DatabaseCorrupted, db.has_storage(@splat(1)));
    try std.testing.expectEqual(error.DatabaseCorrupted, db.failure.?);
}
