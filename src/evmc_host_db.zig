//! EVMC v12 host adapter implementing Guillotine's `EvmConfig.DatabaseType`.

const std = @import("std");
const evm = @import("evm");
const types = @import("evmc_types.zig");

const EvmcAddress = types.EvmcAddress;
const EvmcBytes32 = types.EvmcBytes32;
const EvmcHostContext = types.EvmcHostContext;
const EvmcHostInterface = types.EvmcHostInterface;

pub inline fn bytes32ToU256(b: EvmcBytes32) u256 {
    const limb3 = std.mem.bigToNative(u64, @bitCast(b.bytes[0..8].*));
    const limb2 = std.mem.bigToNative(u64, @bitCast(b.bytes[8..16].*));
    const limb1 = std.mem.bigToNative(u64, @bitCast(b.bytes[16..24].*));
    const limb0 = std.mem.bigToNative(u64, @bitCast(b.bytes[24..32].*));
    return (@as(u256, limb3) << 192) | (@as(u256, limb2) << 128) | (@as(u256, limb1) << 64) | @as(u256, limb0);
}

pub inline fn u256ToBytes32(v: u256) EvmcBytes32 {
    var out: EvmcBytes32 = undefined;
    out.bytes[0..8].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v >> 192)));
    out.bytes[8..16].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v >> 128)));
    out.bytes[16..24].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v >> 64)));
    out.bytes[24..32].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v)));
    return out;
}

/// Bridges an `evmc_host_interface` into Guillotine's `EvmConfig.DatabaseType`.
/// Reads lazily from the EVMC host, keeps local snapshot/undo semantics for nested
/// frames, and flushes net storage/transient mutations back to the host on success.
pub const EvmcHostDb = struct {
    pub const Error = evm.Database.Error;
    pub const EvmcTypes = types;
    // The host owns value transfers in nested calls. BALANCE and SELFBALANCE
    // must query it directly, even if we cached the account to load its code.
    pub const defer_code_on_balance = true;

    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    host_refund: i64 = 0,
    failure: ?Error = null,
    inner_dirty: bool = false,
    has_dirty: bool = false,
    host_storage_undo: std.ArrayList(HostStorageUndo) = .empty,
    host_transient_undo: std.ArrayList(HostStorageUndo) = .empty,
    dirty_storage: std.AutoHashMap(SlotKey, u256),
    dirty_transient: std.AutoHashMap(SlotKey, u256),
    loaded_accounts: std.AutoHashMap([20]u8, void),
    loaded_storage: std.AutoHashMap(SlotKey, void),
    loaded_transient: std.AutoHashMap(SlotKey, void),
    loaded_account_log: std.ArrayList([20]u8) = .empty,
    loaded_storage_log: std.ArrayList(SlotKey) = .empty,
    loaded_transient_log: std.ArrayList(SlotKey) = .empty,
    dirty_storage_log: std.ArrayList(DirtyUndo) = .empty,
    dirty_transient_log: std.ArrayList(DirtyUndo) = .empty,
    snap_marks: std.ArrayList(SnapMark) = .empty,
    inner: evm.Database,

    const SlotKey = struct { address: [20]u8, key: u256 };
    const DirtyUndo = struct { key: SlotKey, prev: ?u256 };
    const HostStorageUndo = struct { address: [20]u8, key: EvmcBytes32, prev: EvmcBytes32 };
    const SnapMark = struct {
        id: u64,
        acc_len: usize,
        stor_len: usize,
        tr_len: usize,
        dirty_stor_len: usize,
        dirty_tr_len: usize,
        host_stor_undo_len: usize,
        host_tr_undo_len: usize,
        host_refund: i64,
    };

    pub fn init(allocator: std.mem.Allocator, host: ?*const EvmcHostInterface, ctx: ?*EvmcHostContext) EvmcHostDb {
        return .{
            .inner = evm.Database.init(allocator),
            .host = host,
            .ctx = ctx,
            .loaded_accounts = std.AutoHashMap([20]u8, void).init(allocator),
            .loaded_storage = std.AutoHashMap(SlotKey, void).init(allocator),
            .loaded_transient = std.AutoHashMap(SlotKey, void).init(allocator),
            .dirty_storage = std.AutoHashMap(SlotKey, u256).init(allocator),
            .dirty_transient = std.AutoHashMap(SlotKey, u256).init(allocator),
        };
    }

    pub fn deinit(self: *EvmcHostDb) void {
        self.snap_marks.deinit(self.inner.allocator);
        self.host_storage_undo.deinit(self.inner.allocator);
        self.host_transient_undo.deinit(self.inner.allocator);
        self.loaded_account_log.deinit(self.inner.allocator);
        self.loaded_storage_log.deinit(self.inner.allocator);
        self.loaded_transient_log.deinit(self.inner.allocator);
        self.dirty_storage_log.deinit(self.inner.allocator);
        self.dirty_transient_log.deinit(self.inner.allocator);
        self.loaded_accounts.deinit();
        self.loaded_storage.deinit();
        self.loaded_transient.deinit();
        self.dirty_storage.deinit();
        self.dirty_transient.deinit();
        self.inner.deinit();
    }

    fn innerNeedsReset(self: *const EvmcHostDb) bool {
        return self.inner.accounts.count() != 0 or
            self.inner.storage.count() != 0 or
            self.inner.code_storage.count() != 0 or
            self.inner.transient_storage.count() != 0 or
            self.inner.transient_dirty or
            self.inner.transient_inline_len != 0 or
            self.inner.transient_spilled or
            self.inner.delegation_targets.count() != 0 or
            self.inner.overlay_active or
            !self.inner.overlayIsClean() or
            self.inner.undo_log.len() != 0 or
            self.inner.snapshots.items.len != 0 or
            self.inner.failure != null or
            self.inner.precompile_accounts_mask != 0 or
            self.inner.precompile_p256_account_present or
            self.inner.storage_epoch != 1 or
            self.inner.transient_epoch != 1 or
            self.inner.nested_views.items.len != 0 or
            self.inner.code_pool.slabs != null;
    }

    /// Bind a host/context onto an already-clean `EvmcHostDb` without scanning cold maps.
    pub inline fn attachHost(self: *EvmcHostDb, host: ?*const EvmcHostInterface, ctx: ?*EvmcHostContext) void {
        evm.invariant.assert(!self.has_dirty, "EvmcHostDb.attachHost: dirty host db");
        evm.invariant.assert(!self.inner_dirty, "EvmcHostDb.attachHost: dirty inner db");
        evm.invariant.assert(self.host_storage_undo.items.len == 0, "EvmcHostDb.attachHost: stale storage undo");
        evm.invariant.assert(self.host_transient_undo.items.len == 0, "EvmcHostDb.attachHost: stale transient undo");
        self.host = host;
        self.ctx = ctx;
        self.host_refund = 0;
        self.failure = null;
    }

    fn hasDirtyMaps(self: *const EvmcHostDb) bool {
        return self.inner_dirty or
            self.dirty_storage.count() != 0 or
            self.dirty_transient.count() != 0 or
            self.loaded_accounts.count() != 0 or
            self.loaded_storage.count() != 0 or
            self.loaded_transient.count() != 0 or
            self.snap_marks.items.len != 0 or
            self.loaded_account_log.items.len != 0 or
            self.loaded_storage_log.items.len != 0 or
            self.loaded_transient_log.items.len != 0 or
            self.dirty_storage_log.items.len != 0 or
            self.dirty_transient_log.items.len != 0 or
            self.innerNeedsReset();
    }

    /// Reset per-message state in place while retaining empty map/list capacities.
    /// Avoids touching cold maps and `inner` (24 KiB) on hosted calls that never dirtied them.
    /// Always clears `host`/`ctx` when called with `(null, null)` on pool return.
    pub inline fn reset(self: *EvmcHostDb, host: ?*const EvmcHostInterface, ctx: ?*EvmcHostContext) void {
        self.host = host;
        self.ctx = ctx;
        self.host_refund = 0;
        self.failure = null;
        if (self.host_storage_undo.items.len != 0) self.host_storage_undo.items.len = 0;
        if (self.host_transient_undo.items.len != 0) self.host_transient_undo.items.len = 0;
        if (self.has_dirty) {
            @branchHint(.cold);
            self.resetSlow();
        } else {
            evm.invariant.assert(!self.hasDirtyMaps(), "EvmcHostDb.reset: state mutated without has_dirty");
        }
    }

    noinline fn resetSlow(self: *EvmcHostDb) void {
        if (self.dirty_storage.count() != 0) self.dirty_storage.clearRetainingCapacity();
        if (self.dirty_transient.count() != 0) self.dirty_transient.clearRetainingCapacity();
        if (self.loaded_accounts.count() != 0) self.loaded_accounts.clearRetainingCapacity();
        if (self.loaded_storage.count() != 0) self.loaded_storage.clearRetainingCapacity();
        if (self.loaded_transient.count() != 0) self.loaded_transient.clearRetainingCapacity();
        if (self.snap_marks.items.len != 0) self.snap_marks.clearRetainingCapacity();
        if (self.loaded_account_log.items.len != 0) self.loaded_account_log.clearRetainingCapacity();
        if (self.loaded_storage_log.items.len != 0) self.loaded_storage_log.clearRetainingCapacity();
        if (self.loaded_transient_log.items.len != 0) self.loaded_transient_log.clearRetainingCapacity();
        if (self.dirty_storage_log.items.len != 0) self.dirty_storage_log.clearRetainingCapacity();
        if (self.dirty_transient_log.items.len != 0) self.dirty_transient_log.clearRetainingCapacity();
        if (self.inner_dirty) {
            const alloc = self.inner.allocator;
            self.inner.deinit();
            self.inner = evm.Database.init(alloc);
            self.inner_dirty = false;
        } else {
            evm.invariant.assert(!self.innerNeedsReset(), "EvmcHostDb.reset: inner mutated without inner_dirty");
        }
        self.has_dirty = false;
    }

    fn recordFailure(self: *EvmcHostDb, err: Error) void {
        if (self.failure == null) self.failure = err;
    }

    fn noteFailure(self: *EvmcHostDb, err: Error) Error {
        self.recordFailure(err);
        return err;
    }

    fn markAccountLoaded(self: *EvmcHostDb, address: [20]u8) Error!void {
        self.has_dirty = true;
        const gop = try self.loaded_accounts.getOrPut(address);
        if (!gop.found_existing and self.snap_marks.items.len > 0) {
            errdefer _ = self.loaded_accounts.remove(address);
            try self.loaded_account_log.append(self.inner.allocator, address);
        }
    }

    fn markStorageLoaded(self: *EvmcHostDb, sk: SlotKey) Error!void {
        self.has_dirty = true;
        const gop = try self.loaded_storage.getOrPut(sk);
        if (!gop.found_existing and self.snap_marks.items.len > 0) {
            errdefer _ = self.loaded_storage.remove(sk);
            try self.loaded_storage_log.append(self.inner.allocator, sk);
        }
    }

    fn markTransientLoaded(self: *EvmcHostDb, sk: SlotKey) Error!void {
        self.has_dirty = true;
        const gop = try self.loaded_transient.getOrPut(sk);
        if (!gop.found_existing and self.snap_marks.items.len > 0) {
            errdefer _ = self.loaded_transient.remove(sk);
            try self.loaded_transient_log.append(self.inner.allocator, sk);
        }
    }

    fn putDirtyStorage(self: *EvmcHostDb, sk: SlotKey, value: u256) Error!void {
        self.has_dirty = true;
        const gop = try self.dirty_storage.getOrPut(sk);
        const prev: ?u256 = if (gop.found_existing) gop.value_ptr.* else null;
        if (self.snap_marks.items.len > 0) {
            errdefer if (prev) |p| {
                gop.value_ptr.* = p;
            } else {
                _ = self.dirty_storage.remove(sk);
            };
            try self.dirty_storage_log.append(self.inner.allocator, .{ .key = sk, .prev = prev });
        }
        gop.value_ptr.* = value;
    }

    fn putDirtyTransient(self: *EvmcHostDb, sk: SlotKey, value: u256) Error!void {
        self.has_dirty = true;
        const gop = try self.dirty_transient.getOrPut(sk);
        const prev: ?u256 = if (gop.found_existing) gop.value_ptr.* else null;
        if (self.snap_marks.items.len > 0) {
            errdefer if (prev) |p| {
                gop.value_ptr.* = p;
            } else {
                _ = self.dirty_transient.remove(sk);
            };
            try self.dirty_transient_log.append(self.inner.allocator, .{ .key = sk, .prev = prev });
        }
        gop.value_ptr.* = value;
    }

    fn rollbackToMark(self: *EvmcHostDb, mark: SnapMark) void {
        evm.invariant.assert(mark.acc_len <= self.loaded_account_log.items.len, "EvmcHostDb: account mark beyond log");
        evm.invariant.assert(mark.stor_len <= self.loaded_storage_log.items.len, "EvmcHostDb: storage mark beyond log");
        while (self.loaded_account_log.items.len > mark.acc_len) {
            _ = self.loaded_accounts.remove(self.loaded_account_log.pop().?);
        }
        while (self.loaded_storage_log.items.len > mark.stor_len) {
            _ = self.loaded_storage.remove(self.loaded_storage_log.pop().?);
        }
        while (self.loaded_transient_log.items.len > mark.tr_len) {
            _ = self.loaded_transient.remove(self.loaded_transient_log.pop().?);
        }
        while (self.dirty_storage_log.items.len > mark.dirty_stor_len) {
            const entry = self.dirty_storage_log.pop().?;
            if (entry.prev) |p| {
                if (self.dirty_storage.getPtr(entry.key)) |ptr| ptr.* = p;
            } else {
                _ = self.dirty_storage.remove(entry.key);
            }
        }
        while (self.dirty_transient_log.items.len > mark.dirty_tr_len) {
            const entry = self.dirty_transient_log.pop().?;
            if (entry.prev) |p| {
                if (self.dirty_transient.getPtr(entry.key)) |ptr| ptr.* = p;
            } else {
                _ = self.dirty_transient.remove(entry.key);
            }
        }
        while (self.host_storage_undo.items.len > mark.host_stor_undo_len) {
            const entry = self.host_storage_undo.pop().?;
            if (self.host) |host| {
                const c_addr = EvmcAddress{ .bytes = entry.address };
                _ = host.set_storage(self.ctx, &c_addr, &entry.key, &entry.prev);
            }
        }
        while (self.host_transient_undo.items.len > mark.host_tr_undo_len) {
            const entry = self.host_transient_undo.pop().?;
            if (self.host) |host| {
                const c_addr = EvmcAddress{ .bytes = entry.address };
                host.set_transient_storage(self.ctx, &c_addr, &entry.key, &entry.prev);
            }
        }
        self.host_refund = mark.host_refund;
    }

    fn clearLogsIfCommitted(self: *EvmcHostDb) void {
        if (self.snap_marks.items.len == 0) {
            self.loaded_account_log.clearRetainingCapacity();
            self.loaded_storage_log.clearRetainingCapacity();
            self.loaded_transient_log.clearRetainingCapacity();
            self.dirty_storage_log.clearRetainingCapacity();
            self.dirty_transient_log.clearRetainingCapacity();
            // Do NOT clear `host_storage_undo` here: `rollbackAllHostWrites()` still
            // needs the full top-level undo trail if the outer EVMC message reverts or
            // halts after a committed child snapshot.
        }
    }

    fn ensureAccountLoaded(self: *EvmcHostDb, address: [20]u8) Error!void {
        if (self.loaded_accounts.contains(address)) return;
        try self.markAccountLoaded(address);
        const host = self.host orelse return;
        const c_addr = EvmcAddress{ .bytes = address };
        if (!host.account_exists(self.ctx, &c_addr)) return;
        const bal = bytes32ToU256(host.get_balance(self.ctx, &c_addr));
        const code_len = host.get_code_size(self.ctx, &c_addr);
        var code_hash: [32]u8 = @splat(0);
        self.inner_dirty = true;
        if (code_len > 0) {
            const buf = self.inner.allocator.alloc(u8, code_len) catch return error.OutOfMemory;
            defer self.inner.allocator.free(buf);
            const copied = @min(host.copy_code(self.ctx, &c_addr, 0, buf.ptr, code_len), code_len);
            code_hash = try self.inner.set_code(buf[0..copied]);
        }
        try self.inner.set_account(address, .{
            .balance = bal,
            .nonce = 0,
            .code_hash = code_hash,
            .storage_root = @splat(0),
        });
    }

    pub fn get_account(self: *EvmcHostDb, address: [20]u8) Error!?evm.Account {
        try self.ensureAccountLoaded(address);
        return self.inner.get_account(address);
    }

    pub fn set_account(self: *EvmcHostDb, address: [20]u8, account: evm.Account) Error!void {
        try self.markAccountLoaded(address);
        self.inner_dirty = true;
        return self.inner.set_account(address, account);
    }

    pub fn delete_account(self: *EvmcHostDb, address: [20]u8) Error!void {
        try self.markAccountLoaded(address);
        self.inner_dirty = true;
        return self.inner.delete_account(address);
    }

    pub fn account_exists(self: *EvmcHostDb, address: [20]u8) bool {
        if (self.host) |host| {
            const c_addr = EvmcAddress{ .bytes = address };
            return host.account_exists(self.ctx, &c_addr);
        }
        return self.inner.account_exists(address);
    }

    pub fn get_balance(self: *EvmcHostDb, address: [20]u8) Error!u256 {
        if (self.host) |host| {
            const c_addr = EvmcAddress{ .bytes = address };
            return bytes32ToU256(host.get_balance(self.ctx, &c_addr));
        }
        return self.inner.get_balance(address);
    }

    pub fn set_balance(self: *EvmcHostDb, address: [20]u8, balance: u256) Error!void {
        try self.ensureAccountLoaded(address);
        self.inner_dirty = true;
        return self.inner.set_balance(address, balance);
    }

    pub fn read_storage(self: *EvmcHostDb, address: [20]u8, key: u256) u256 {
        return self.get_storage(address, key) catch |err| {
            self.recordFailure(err);
            return 0;
        };
    }

    pub fn get_storage(self: *EvmcHostDb, address: [20]u8, key: u256) Error!u256 {
        if (self.has_dirty and self.dirty_storage.count() != 0) {
            @branchHint(.unlikely);
            const sk = SlotKey{ .address = address, .key = key };
            if (self.dirty_storage.get(sk)) |val| return val;
        }
        if (self.host) |host| {
            const c_addr = EvmcAddress{ .bytes = address };
            const c_key = u256ToBytes32(key);
            return bytes32ToU256(host.get_storage(self.ctx, &c_addr, &c_key));
        }
        return self.inner.get_storage(address, key);
    }

    pub inline fn hasHost(self: *const EvmcHostDb) bool {
        return self.host != null;
    }

    /// Fetch the current EVMC transaction/block context lazily from the host.
    pub inline fn evmc_get_tx_context(self: *const EvmcHostDb) ?types.EvmcTxContext {
        const host = self.host orelse return null;
        return host.get_tx_context(self.ctx);
    }

    /// Delegate account existence directly to the EVMC host (EIP-161 dead check on Spurious Dragon+).
    pub fn evmc_account_exists(self: *EvmcHostDb, address: [20]u8) ?bool {
        const host = self.host orelse return null;
        const c_addr = EvmcAddress{ .bytes = address };
        return host.account_exists(self.ctx, &c_addr);
    }

    /// Delegate Berlin+ account warm/cold tracking to the EVMC host.
    /// Returns `true` when cold, `false` when warm, or `null` when no host is attached.
    pub fn evmc_access_account(self: *EvmcHostDb, address: [20]u8) ?bool {
        const host = self.host orelse return null;
        const c_addr = EvmcAddress{ .bytes = address };
        return host.access_account(self.ctx, &c_addr) == .cold;
    }

    /// Delegate EXTCODESIZE directly to `host.get_code_size`.
    pub fn evmc_get_code_size(self: *EvmcHostDb, address: [20]u8) ?usize {
        const host = self.host orelse return null;
        const c_addr = EvmcAddress{ .bytes = address };
        return host.get_code_size(self.ctx, &c_addr);
    }

    /// Delegate EXTCODEHASH directly to `host.get_code_hash`.
    pub fn evmc_get_code_hash(self: *EvmcHostDb, address: [20]u8) ?[32]u8 {
        const host = self.host orelse return null;
        const c_addr = EvmcAddress{ .bytes = address };
        return host.get_code_hash(self.ctx, &c_addr).bytes;
    }

    /// Delegate EXTCODECOPY directly to `host.copy_code`.
    pub fn evmc_copy_code(self: *EvmcHostDb, address: [20]u8, offset: usize, dst: []u8) ?usize {
        const host = self.host orelse return null;
        if (dst.len == 0) return 0;
        const c_addr = EvmcAddress{ .bytes = address };
        return @min(host.copy_code(self.ctx, &c_addr, offset, dst.ptr, dst.len), dst.len);
    }

    /// Delegate LOG0..LOG4 live to `host.emit_log` in exact execution order.
    pub fn evmc_emit_log(self: *EvmcHostDb, address: [20]u8, topics: []const u256, data: []const u8) bool {
        const host = self.host orelse return false;
        const c_addr = EvmcAddress{ .bytes = address };
        var topics_buf: [4]EvmcBytes32 = undefined;
        const n = @min(topics.len, 4);
        for (topics[0..n], 0..) |t, i| topics_buf[i] = u256ToBytes32(t);
        const data_ptr: ?[*]const u8 = if (data.len > 0) data.ptr else null;
        const topics_ptr: ?[*]const EvmcBytes32 = if (n > 0) &topics_buf else null;
        host.emit_log(self.ctx, &c_addr, data_ptr, data.len, topics_ptr, n);
        return true;
    }

    /// Delegate SELFDESTRUCT live to `host.selfdestruct` on all forks (including EIP-6780).
    pub fn evmc_selfdestruct(self: *EvmcHostDb, address: [20]u8, beneficiary: [20]u8) ?bool {
        const host = self.host orelse return null;
        const c_addr = EvmcAddress{ .bytes = address };
        const c_benef = EvmcAddress{ .bytes = beneficiary };
        return host.selfdestruct(self.ctx, &c_addr, &c_benef);
    }

    /// Delegate nested CALL/CALLCODE/DELEGATECALL/STATICCALL/CREATE/CREATE2 to `host.call`.
    pub fn evmc_call(self: *EvmcHostDb, msg: *const types.EvmcMessage) ?types.EvmcResult {
        const host = self.host orelse return null;
        return host.call(self.ctx, msg);
    }

    /// Delegate Berlin+ storage warm/cold tracking to the EVMC host with a pre-converted key.
    pub inline fn evmc_access_storage_bytes32(
        self: *EvmcHostDb,
        addr: *const EvmcAddress,
        key: *const EvmcBytes32,
    ) ?bool {
        const host = self.host orelse return null;
        return host.access_storage(self.ctx, addr, key) == .cold;
    }

    /// Read a storage slot from the EVMC host using a pre-converted key (avoids redundant bswap).
    pub inline fn evmc_get_storage_bytes32(
        self: *EvmcHostDb,
        addr: *const EvmcAddress,
        key: *const EvmcBytes32,
        slot: u256,
    ) ?u256 {
        if (self.has_dirty and self.dirty_storage.count() != 0) {
            @branchHint(.unlikely);
            const sk = SlotKey{ .address = addr.bytes, .key = slot };
            if (self.dirty_storage.get(sk)) |val| return val;
        }
        const host = self.host orelse return null;
        return bytes32ToU256(host.get_storage(self.ctx, addr, key));
    }

    /// Delegate Berlin+ storage warm/cold tracking to the EVMC host.
    /// Returns `true` when cold, `false` when warm, or `null` when no host is attached.
    pub inline fn evmc_access_storage(self: *EvmcHostDb, address: [20]u8, key: u256) ?bool {
        const c_addr = EvmcAddress{ .bytes = address };
        const c_key = u256ToBytes32(key);
        return self.evmc_access_storage_bytes32(&c_addr, &c_key);
    }

    /// Execute `SSTORE` live against the EVMC host using a pre-converted `(addr, key)` pair.
    /// Records the raw `EvmcBytes32` prior value so nested reverts or top-level failures restore it
    /// without redundant endian conversions.
    pub fn evmc_set_storage_bytes32(
        self: *EvmcHostDb,
        addr: *const EvmcAddress,
        key: *const EvmcBytes32,
        slot: u256,
        value: u256,
    ) Error!?c_int {
        const host = self.host orelse return null;
        const host_prev = host.get_storage(self.ctx, addr, key);
        const undo_entry = HostStorageUndo{
            .address = addr.bytes,
            .key = key.*,
            .prev = host_prev,
        };
        if (self.host_storage_undo.items.len < self.host_storage_undo.capacity) {
            @branchHint(.likely);
            self.host_storage_undo.appendAssumeCapacity(undo_entry);
        } else {
            self.host_storage_undo.append(self.inner.allocator, undo_entry) catch |err| {
                return self.noteFailure(err);
            };
        }
        errdefer _ = self.host_storage_undo.pop();
        if (self.has_dirty and self.dirty_storage.count() != 0) {
            @branchHint(.unlikely);
            const sk = SlotKey{ .address = addr.bytes, .key = slot };
            if (self.dirty_storage.contains(sk)) {
                self.inner_dirty = true;
                self.inner.set_storage(addr.bytes, slot, value) catch |err| return self.noteFailure(err);
                self.putDirtyStorage(sk, value) catch |err| return self.noteFailure(err);
            }
        }
        const c_val = u256ToBytes32(value);
        const status = host.set_storage(self.ctx, addr, key, &c_val);
        return @backingInt(status);
    }

    /// Execute `SSTORE` live against the EVMC host so the host computes the
    /// authoritative `evmc_storage_status` from its own `(original, current, new)`
    /// slot state (required for nested EVMC messages and reused hosts).
    /// Records the previous value so nested reverts or top-level failures restore it.
    pub fn evmc_set_storage(self: *EvmcHostDb, address: [20]u8, key: u256, value: u256) Error!?c_int {
        const c_addr = EvmcAddress{ .bytes = address };
        const c_key = u256ToBytes32(key);
        return self.evmc_set_storage_bytes32(&c_addr, &c_key, key, value);
    }

    pub fn evmc_add_refund(self: *EvmcHostDb, delta: i64) void {
        self.host_refund +|= delta;
    }

    /// Delegate BLOCKHASH (0x40) to the EVMC host for recent ancestor blocks.
    pub fn evmc_get_block_hash(self: *EvmcHostDb, block_number: u64) ?[32]u8 {
        const host = self.host orelse return null;
        if (block_number > std.math.maxInt(i64)) return null;
        return host.get_block_hash(self.ctx, @intCast(block_number)).bytes;
    }

    /// Restore all live host storage and transient mutations when the top-level EVMC message fails.
    pub fn rollbackAllHostWrites(self: *EvmcHostDb) void {
        while (self.host_storage_undo.items.len > 0) {
            const entry = self.host_storage_undo.pop().?;
            if (self.host) |host| {
                const c_addr = EvmcAddress{ .bytes = entry.address };
                _ = host.set_storage(self.ctx, &c_addr, &entry.key, &entry.prev);
            }
        }
        while (self.host_transient_undo.items.len > 0) {
            const entry = self.host_transient_undo.pop().?;
            if (self.host) |host| {
                const c_addr = EvmcAddress{ .bytes = entry.address };
                host.set_transient_storage(self.ctx, &c_addr, &entry.key, &entry.prev);
            }
        }
        self.host_refund = 0;
    }

    pub fn set_storage(self: *EvmcHostDb, address: [20]u8, key: u256, value: u256) Error!void {
        const sk = SlotKey{ .address = address, .key = key };
        try self.markStorageLoaded(sk);
        try self.putDirtyStorage(sk, value);
        self.inner_dirty = true;
        return self.inner.set_storage(address, key, value);
    }

    pub fn has_storage(self: *EvmcHostDb, address: [20]u8) Error!bool {
        return self.inner.has_storage(address);
    }

    pub fn clear_account_storage(self: *EvmcHostDb, address: [20]u8) Error!void {
        self.inner_dirty = true;
        self.has_dirty = true;
        return self.inner.clear_account_storage(address);
    }

    fn ensureTransientLoaded(self: *EvmcHostDb, address: [20]u8, key: u256) Error!void {
        const sk = SlotKey{ .address = address, .key = key };
        if (self.loaded_transient.contains(sk)) return;
        try self.markTransientLoaded(sk);
        if (self.host) |host| {
            const c_addr = EvmcAddress{ .bytes = address };
            const c_key = u256ToBytes32(key);
            const val = bytes32ToU256(host.get_transient_storage(self.ctx, &c_addr, &c_key));
            if (val != 0) {
                self.inner_dirty = true;
                try self.inner.set_transient_storage(address, key, val);
            }
        }
    }

    pub fn get_transient_storage(self: *EvmcHostDb, address: [20]u8, key: u256) Error!u256 {
        if (self.host) |host| {
            const c_addr = EvmcAddress{ .bytes = address };
            const c_key = u256ToBytes32(key);
            return bytes32ToU256(host.get_transient_storage(self.ctx, &c_addr, &c_key));
        }
        return self.inner.get_transient_storage(address, key);
    }

    pub fn set_transient_storage(self: *EvmcHostDb, address: [20]u8, key: u256, value: u256) Error!void {
        if (self.host) |host| {
            const c_addr = EvmcAddress{ .bytes = address };
            const c_key = u256ToBytes32(key);
            const prev = host.get_transient_storage(self.ctx, &c_addr, &c_key);
            const undo_entry = HostStorageUndo{
                .address = address,
                .key = c_key,
                .prev = prev,
            };
            if (self.host_transient_undo.items.len < self.host_transient_undo.capacity) {
                @branchHint(.likely);
                self.host_transient_undo.appendAssumeCapacity(undo_entry);
            } else {
                self.host_transient_undo.append(self.inner.allocator, undo_entry) catch |err| {
                    return self.noteFailure(err);
                };
            }
            const c_val = u256ToBytes32(value);
            host.set_transient_storage(self.ctx, &c_addr, &c_key, &c_val);
            return;
        }
        const sk = SlotKey{ .address = address, .key = key };
        try self.putDirtyTransient(sk, value);
        self.inner_dirty = true;
        return self.inner.set_transient_storage(address, key, value);
    }

    pub inline fn clear_transient_storage(self: *EvmcHostDb) void {
        if (!self.has_dirty) return;
        self.clearTransientSlow();
    }

    noinline fn clearTransientSlow(self: *EvmcHostDb) void {
        if (self.loaded_transient.count() != 0) self.loaded_transient.clearRetainingCapacity();
        if (self.dirty_transient.count() != 0) self.dirty_transient.clearRetainingCapacity();
        if (self.inner_dirty) self.inner.clear_transient_storage();
    }

    pub fn get_code(self: *EvmcHostDb, code_hash: [32]u8) Error![]const u8 {
        return self.inner.get_code(code_hash);
    }
    pub fn set_code(self: *EvmcHostDb, code: []const u8) Error![32]u8 {
        self.inner_dirty = true;
        self.has_dirty = true;
        return self.inner.set_code(code);
    }
    pub fn set_code_hashed(self: *EvmcHostDb, hash: [32]u8, code: []const u8) Error![]const u8 {
        self.inner_dirty = true;
        self.has_dirty = true;
        return self.inner.set_code_hashed_slice(hash, code);
    }
    pub fn set_code_borrowed_hashed(self: *EvmcHostDb, hash: [32]u8, code: [:0]const u8) Error!void {
        self.inner_dirty = true;
        self.has_dirty = true;
        return self.inner.set_code_borrowed_hashed(hash, code);
    }
    pub fn create_snapshot(self: *EvmcHostDb) Error!u64 {
        try self.snap_marks.ensureUnusedCapacity(self.inner.allocator, 1);
        self.inner_dirty = true;
        self.has_dirty = true;
        const id = try self.inner.create_snapshot();
        self.snap_marks.appendAssumeCapacity(.{
            .id = id,
            .acc_len = self.loaded_account_log.items.len,
            .stor_len = self.loaded_storage_log.items.len,
            .tr_len = self.loaded_transient_log.items.len,
            .dirty_stor_len = self.dirty_storage_log.items.len,
            .dirty_tr_len = self.dirty_transient_log.items.len,
            .host_stor_undo_len = self.host_storage_undo.items.len,
            .host_tr_undo_len = self.host_transient_undo.items.len,
            .host_refund = self.host_refund,
        });
        evm.invariant.assert(
            self.snap_marks.items.len == self.inner.snapshot_depth(),
            "EvmcHostDb.create_snapshot: snapshot depth mismatch",
        );
        return id;
    }
    pub fn revert_to_snapshot(self: *EvmcHostDb, id: u64) Error!void {
        try self.inner.revert_to_snapshot(id);
        var idx = self.snap_marks.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.snap_marks.items[idx].id == id) {
                self.rollbackToMark(self.snap_marks.items[idx]);
                self.snap_marks.shrinkRetainingCapacity(idx);
                return;
            }
        }
    }
    pub fn commit_snapshot(self: *EvmcHostDb, id: u64) Error!void {
        try self.inner.commit_snapshot(id);
        var idx = self.snap_marks.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.snap_marks.items[idx].id == id) {
                self.snap_marks.shrinkRetainingCapacity(idx);
                break;
            }
        }
        self.clearLogsIfCommitted();
    }
    pub fn snapshot_depth(self: *const EvmcHostDb) usize {
        return self.inner.snapshot_depth();
    }
    pub fn commit_to_depth(self: *EvmcHostDb, depth: usize) void {
        self.inner.commit_to_depth(depth);
        if (depth < self.snap_marks.items.len) self.snap_marks.shrinkRetainingCapacity(depth);
        self.clearLogsIfCommitted();
        evm.invariant.assert(
            self.snap_marks.items.len == self.inner.snapshot_depth(),
            "EvmcHostDb.commit_to_depth: snapshot depth mismatch",
        );
    }
    pub fn revert_to_depth(self: *EvmcHostDb, depth: usize) void {
        self.inner.revert_to_depth(depth);
        if (depth < self.snap_marks.items.len) {
            self.rollbackToMark(self.snap_marks.items[depth]);
            self.snap_marks.shrinkRetainingCapacity(depth);
        }
        evm.invariant.assert(
            self.snap_marks.items.len == self.inner.snapshot_depth(),
            "EvmcHostDb.revert_to_depth: snapshot depth mismatch",
        );
    }

    /// Flush net committed storage and transient writes back to the EVMC host.
    pub inline fn flushToHost(self: *EvmcHostDb) void {
        if (!self.has_dirty) return;
        self.flushToHostSlow();
    }

    noinline fn flushToHostSlow(self: *EvmcHostDb) void {
        if (self.dirty_storage.count() == 0 and self.dirty_transient.count() == 0) return;
        const host = self.host orelse return;
        var st_it = self.dirty_storage.iterator();
        while (st_it.next()) |entry| {
            const c_addr = EvmcAddress{ .bytes = entry.key_ptr.address };
            const c_key = u256ToBytes32(entry.key_ptr.key);
            const cur = self.inner.get_storage(entry.key_ptr.address, entry.key_ptr.key) catch continue;
            const c_val = u256ToBytes32(cur);
            _ = host.set_storage(self.ctx, &c_addr, &c_key, &c_val);
        }
        var tr_it = self.dirty_transient.iterator();
        while (tr_it.next()) |entry| {
            const c_addr = EvmcAddress{ .bytes = entry.key_ptr.address };
            const c_key = u256ToBytes32(entry.key_ptr.key);
            const cur = self.inner.get_transient_storage(entry.key_ptr.address, entry.key_ptr.key) catch continue;
            const c_val = u256ToBytes32(cur);
            host.set_transient_storage(self.ctx, &c_addr, &c_key, &c_val);
        }
    }
};

test "EvmcHostDb stores and retrieves local storage without a host" {
    var db = EvmcHostDb.init(std.testing.allocator, null, null);
    defer db.deinit();
    const addr: [20]u8 = @splat(0x22);
    try db.set_storage(addr, 3, 99);
    try std.testing.expectEqual(@as(u256, 99), try db.get_storage(addr, 3));
}

test "EvmcHostDb lazy hydration, nested snapshot rollback/commit (host_storage_undo preserved), flushToHost, and top-level rollback" {
    const MockHost = struct {
        storage: std.AutoHashMap(u256, u256),
        transient: std.AutoHashMap(u256, u256),
        account_queries: usize = 0,
        storage_queries: usize = 0,
        set_storage_calls: usize = 0,
        set_transient_calls: usize = 0,

        const Self = @This();
        fn fromCtx(ctx: ?*EvmcHostContext) *Self {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn accountExists(ctx: ?*EvmcHostContext, addr: *const EvmcAddress) callconv(.c) bool {
            const self = fromCtx(ctx);
            self.account_queries += 1;
            return addr.bytes[19] == 0xAA;
        }
        fn getStorage(ctx: ?*EvmcHostContext, _: *const EvmcAddress, key: *const EvmcBytes32) callconv(.c) EvmcBytes32 {
            const self = fromCtx(ctx);
            self.storage_queries += 1;
            return u256ToBytes32(self.storage.get(bytes32ToU256(key.*)) orelse 0);
        }
        fn setStorage(
            ctx: ?*EvmcHostContext,
            _: *const EvmcAddress,
            key: *const EvmcBytes32,
            val: *const EvmcBytes32,
        ) callconv(.c) types.EvmcStorageStatus {
            const self = fromCtx(ctx);
            self.set_storage_calls += 1;
            self.storage.put(bytes32ToU256(key.*), bytes32ToU256(val.*)) catch {};
            return .modified;
        }
        fn getBalance(_: ?*EvmcHostContext, addr: *const EvmcAddress) callconv(.c) EvmcBytes32 {
            return u256ToBytes32(if (addr.bytes[19] == 0xAA) 50_000 else 0);
        }
        fn getCodeSize(_: ?*EvmcHostContext, addr: *const EvmcAddress) callconv(.c) usize {
            return if (addr.bytes[19] == 0xAA) 3 else 0;
        }
        fn getCodeHash(_: ?*EvmcHostContext, _: *const EvmcAddress) callconv(.c) EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn copyCode(
            _: ?*EvmcHostContext,
            addr: *const EvmcAddress,
            off: usize,
            out: [*]u8,
            size: usize,
        ) callconv(.c) usize {
            if (addr.bytes[19] != 0xAA) return 0;
            const code = [_]u8{ 0x60, 0x01, 0x00 };
            if (off >= code.len) return 0;
            const n = @min(size, code.len - off);
            @memcpy(out[0..n], code[off .. off + n]);
            return n;
        }
        fn selfdestruct(_: ?*EvmcHostContext, _: *const EvmcAddress, _: *const EvmcAddress) callconv(.c) bool {
            return false;
        }
        fn call(_: ?*EvmcHostContext, _: *const types.EvmcMessage) callconv(.c) types.EvmcResult {
            return .{
                .status_code = .failure,
                .gas_left = 0,
                .gas_refund = 0,
                .output_data = null,
                .output_size = 0,
                .release = null,
                .create_address = .{ .bytes = @splat(0) },
            };
        }
        fn getTxContext(_: ?*EvmcHostContext) callconv(.c) types.EvmcTxContext {
            return std.mem.zeroes(types.EvmcTxContext);
        }
        fn getBlockHash(_: ?*EvmcHostContext, _: i64) callconv(.c) EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn emitLog(
            _: ?*EvmcHostContext,
            _: *const EvmcAddress,
            _: ?[*]const u8,
            _: usize,
            _: ?[*]const EvmcBytes32,
            _: usize,
        ) callconv(.c) void {}
        fn accessAccount(_: ?*EvmcHostContext, _: *const EvmcAddress) callconv(.c) types.EvmcAccessStatus {
            return .warm;
        }
        fn accessStorage(
            _: ?*EvmcHostContext,
            _: *const EvmcAddress,
            _: *const EvmcBytes32,
        ) callconv(.c) types.EvmcAccessStatus {
            return .warm;
        }
        fn getTransient(
            ctx: ?*EvmcHostContext,
            _: *const EvmcAddress,
            key: *const EvmcBytes32,
        ) callconv(.c) EvmcBytes32 {
            const self = fromCtx(ctx);
            return u256ToBytes32(self.transient.get(bytes32ToU256(key.*)) orelse 0);
        }
        fn setTransient(
            ctx: ?*EvmcHostContext,
            _: *const EvmcAddress,
            key: *const EvmcBytes32,
            val: *const EvmcBytes32,
        ) callconv(.c) void {
            const self = fromCtx(ctx);
            self.set_transient_calls += 1;
            self.transient.put(bytes32ToU256(key.*), bytes32ToU256(val.*)) catch {};
        }

        const iface = EvmcHostInterface{
            .account_exists = accountExists,
            .get_storage = getStorage,
            .set_storage = setStorage,
            .get_balance = getBalance,
            .get_code_size = getCodeSize,
            .get_code_hash = getCodeHash,
            .copy_code = copyCode,
            .selfdestruct = selfdestruct,
            .call = call,
            .get_tx_context = getTxContext,
            .get_block_hash = getBlockHash,
            .emit_log = emitLog,
            .access_account = accessAccount,
            .access_storage = accessStorage,
            .get_transient_storage = getTransient,
            .set_transient_storage = setTransient,
        };
    };

    const allocator = std.testing.allocator;
    var mock = MockHost{
        .storage = std.AutoHashMap(u256, u256).init(allocator),
        .transient = std.AutoHashMap(u256, u256).init(allocator),
    };
    defer mock.storage.deinit();
    defer mock.transient.deinit();
    try mock.storage.put(1, 111);
    try mock.transient.put(2, 222);

    var db = EvmcHostDb.init(allocator, &MockHost.iface, @ptrCast(&mock));
    defer db.deinit();
    var addr: [20]u8 = @splat(0);
    addr[19] = 0xAA;

    // Lazy account & code hydration caches after first read.
    const acc = (try db.get_account(addr)).?;
    try std.testing.expectEqual(@as(u256, 50_000), acc.balance);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01, 0x00 }, try db.get_code(acc.code_hash));
    _ = try db.get_account(addr);
    try std.testing.expectEqual(@as(usize, 1), mock.account_queries);

    // Nested snapshot: live evmc_set_storage + set_transient_storage, revert inner, commit outer.
    const outer = try db.create_snapshot();
    try std.testing.expectEqual(@as(u256, 111), try db.get_storage(addr, 1));
    try std.testing.expectEqual(@as(u256, 222), try db.get_transient_storage(addr, 2));
    try std.testing.expectEqual(@as(u256, 50_000), try db.get_balance(addr));
    try std.testing.expectEqual(@as(?usize, 3), db.evmc_get_code_size(addr));
    _ = try db.evmc_set_storage(addr, 1, 555);
    try db.set_transient_storage(addr, 2, 666);

    const inner = try db.create_snapshot();
    try db.host_storage_undo.append(allocator, .{ .address = addr, .key = u256ToBytes32(9), .prev = u256ToBytes32(77) });
    _ = try db.evmc_set_storage(addr, 1, 999);
    try db.set_transient_storage(addr, 2, 888);
    try std.testing.expectEqual(@as(u256, 999), try db.get_storage(addr, 1));
    try std.testing.expectEqual(@as(u256, 888), try db.get_transient_storage(addr, 2));
    try db.revert_to_snapshot(inner);

    // Inner revert restored host_storage_undo and host_transient_undo to mock host.
    try std.testing.expectEqual(@as(?u256, 77), mock.storage.get(9));
    try std.testing.expectEqual(@as(u256, 555), try db.get_storage(addr, 1));
    try std.testing.expectEqual(@as(u256, 666), try db.get_transient_storage(addr, 2));

    // Append another host_storage_undo entry in outer snapshot, then commit outer:
    // the 5 local snapshot logs MUST clear, while `host_storage_undo` & `host_transient_undo`
    // MUST be preserved so `rollbackAllHostWrites()` can undo live host writes if outer fails.
    try db.host_storage_undo.append(allocator, .{ .address = addr, .key = u256ToBytes32(10), .prev = u256ToBytes32(88) });
    try db.commit_snapshot(outer);
    try std.testing.expectEqual(@as(usize, 0), db.snap_marks.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.loaded_account_log.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.loaded_storage_log.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.loaded_transient_log.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.dirty_storage_log.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.dirty_transient_log.items.len);
    try std.testing.expectEqual(@as(usize, 2), db.host_storage_undo.items.len);
    try std.testing.expectEqual(@as(usize, 1), db.host_transient_undo.items.len);
    try std.testing.expectEqual(@as(?u256, 555), mock.storage.get(1));
    try std.testing.expectEqual(@as(?u256, 666), mock.transient.get(2));

    // Top-level rollbackAllHostWrites replays both preserved host undo trails and drains them.
    db.rollbackAllHostWrites();
    try std.testing.expectEqual(@as(?u256, 88), mock.storage.get(10));
    try std.testing.expectEqual(@as(?u256, 111), mock.storage.get(1));
    try std.testing.expectEqual(@as(?u256, 222), mock.transient.get(2));
    try std.testing.expectEqual(@as(usize, 0), db.host_storage_undo.items.len);
    try std.testing.expectEqual(@as(usize, 0), db.host_transient_undo.items.len);

    // Reset clears dirty/loaded maps, inner database, refund, failure, and detaches host pointers.
    try db.set_storage(addr, 5, 777);
    db.evmc_add_refund(4200);
    db.recordFailure(error.OutOfMemory);
    db.reset(null, null);
    try std.testing.expect(!db.hasHost());
    try std.testing.expectEqual(@as(i64, 0), db.host_refund);
    try std.testing.expectEqual(@as(?EvmcHostDb.Error, null), db.failure);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 5));
    try std.testing.expect(!db.innerNeedsReset());

    // Hosted evmc_set_storage without dirty_storage writes directly to the host,
    // keeps `inner` untouched (O(1) reset), and rolls back cleanly on revert.
    db.reset(&MockHost.iface, @ptrCast(&mock));
    _ = try db.evmc_set_storage(addr, 42, 12345);
    try std.testing.expectEqual(@as(u256, 12345), try db.get_storage(addr, 42));
    try std.testing.expect(!db.innerNeedsReset());
    db.rollbackAllHostWrites();
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(addr, 42));
    try std.testing.expect(!db.innerNeedsReset());
}

test "EvmcHostDb 4x64 big-endian bytes32ToU256 and u256ToBytes32 match std.mem bit-for-bit" {
    // Boundary values + all 256 single-bit positions + deterministic PRNG sweep.
    const fixed = [_]u256{
        0,
        1,
        std.math.maxInt(u64),
        (@as(u256, 1) << 64) - 1,
        @as(u256, 1) << 64,
        @as(u256, 1) << 128,
        @as(u256, 1) << 192,
        std.math.maxInt(u256),
        0x0102030405060708_1112131415161718_2122232425262728_3132333435363738,
    };
    for (fixed) |val| {
        var ref_bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &ref_bytes, val, .big);
        const got_bytes = u256ToBytes32(val);
        try std.testing.expectEqualSlices(u8, &ref_bytes, &got_bytes.bytes);
        try std.testing.expectEqual(val, bytes32ToU256(got_bytes));
    }
    for (0..256) |bit| {
        const val = @as(u256, 1) << @as(u8, @intCast(bit));
        var ref_bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &ref_bytes, val, .big);
        const got_bytes = u256ToBytes32(val);
        try std.testing.expectEqualSlices(u8, &ref_bytes, &got_bytes.bytes);
        try std.testing.expectEqual(val, bytes32ToU256(got_bytes));
    }
    var prng = std.Random.DefaultPrng.init(0x2026_1214_be256);
    const rng = prng.random();
    for (0..512) |_| {
        var raw: [32]u8 = undefined;
        rng.bytes(&raw);
        const ref_val = std.mem.readInt(u256, &raw, .big);
        const got_val = bytes32ToU256(.{ .bytes = raw });
        try std.testing.expectEqual(ref_val, got_val);
        try std.testing.expectEqualSlices(u8, &raw, &u256ToBytes32(got_val).bytes);
    }
}
