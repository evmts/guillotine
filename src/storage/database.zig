//! Concrete Database Implementation for EVM State Management
//!
//! High-performance in-memory database with full Merkle Patricia Trie state root calculation.
//!
//! ## Features
//!
//! - **Account Management**: Balance, nonce, code hash, storage root
//! - **Contract Storage**: Persistent (SLOAD/SSTORE) and transient (TLOAD/TSTORE, EIP-1153)
//! - **Contract Code**: Keccak256-indexed bytecode storage
//! - **State Root**: Real Merkle Patricia Trie-based state root calculation
//! - **Snapshots**: O(1) checkpoints backed by an undo log
//! - **Transactions**: Begin/commit/rollback with snapshot-based isolation
//! - **EIP-7702 Support**: EOA delegation for code execution
//! - **Ephemeral Views**: overlay for simulate() that never touches base state
//!
//! ## Snapshots and the undo log
//!
//! `create_snapshot` records the current length of the undo log and costs O(1).
//! While at least one snapshot is open, every write appends the value it replaces
//! to the undo log before it mutates a map. `revert_to_snapshot` pops entries back
//! to the recorded length and restores each previous value, so its cost is the
//! number of writes being undone, independent of the size of the state.
//!
//! The undo log covers every layer a write can land in: base state and the
//! ephemeral overlay (accounts, deletions, persistent storage, transient storage
//! and code).
//!
//! The log (`undo_log.zig`) is an order stream of one-byte tags plus one payload
//! array per kind of write, so a storage write records 85 bytes rather than an
//! entry sized for an account, and discarding a layer scans only the tags.
//!
//! Rollback never allocates and cannot fail once a snapshot exists. All fallible
//! work (growing the undo log and the target map) happens when the write is
//! recorded. Restoring a value writes through an existing entry, removes an entry,
//! or re-inserts a key that the undone write removed. Re-insertion uses the slot
//! the removal freed: map capacity never shrinks while a snapshot is open and
//! entries are undone in LIFO order, so the map holds no more entries at that
//! point than it did immediately after the removal.
//!
//! ## Per-account storage
//!
//! Base and overlay storage are `SlotStore`s (`slot_store.zig`): a slot map plus
//! a per-address index of the keys it holds. `clear_account_storage`,
//! `delete_account` and `has_storage` (EIP-7610) use the index, so they cost
//! O(slots of the account) in every layer. Storage must be written through
//! `set_storage`, which keeps the index and its per-address count of non-zero
//! slots exact.
//!
//! ## Ephemeral view and dirtiness
//!
//! `simulate()` brackets a call with `begin_ephemeral_view` and
//! `discard_ephemeral_view`. Each overlay table records whether anything was
//! written to it since it was last cleared, so entering and leaving a view
//! clears only the tables a call wrote and skips the undo-log scan when the
//! overlay is clean. `clear_transient_storage` uses the same record.
//!
//! ## EIP-7702 delegation designators
//!
//! A delegated EOA is stored as an account with `delegated_address` set and no
//! code hash. `set_code` recognizes a designator (`0xef0100 || address`, 23
//! bytes) and `set_account` normalizes an account whose code hash names one to
//! that form, so a host that loads raw designator code gets the same account as
//! `set_delegation`.
//!
//! ## Memory Management
//!
//! All allocated memory is tracked and properly freed on deinit:
//! - Code buffers are owned by the database
//! - Overlay state is cleared on discard
//!
//! ## Error Handling
//!
//! All operations return proper errors without swallowing them:
//! - `AccountNotFound`: Account does not exist
//! - `CodeNotFound`: Code hash not found
//! - `SnapshotNotFound`: Invalid snapshot ID
//! - `WriteProtection`: Write attempted in static context
//! - `OutOfMemory`: Allocation failed
//!
//! This implementation uses hash maps for O(1) lookups and provides
//! all functionality needed for EVM execution without vtable overhead.

const std = @import("std");
const log = @import("../log.zig");
const primitives = @import("voltaire");
const keccak_fast = @import("crypto").keccak_fast;
pub const Account = @import("database_interface_account.zig").Account;

/// All-zero code hash for EOA detection
const ZERO_CODE_HASH = @as([32]u8, @splat(0));

/// Root of an empty trie: keccak256(RLP("")) = keccak256(0x80).
const EMPTY_STORAGE_ROOT = [_]u8{
    0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
    0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
    0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
    0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
};

const slot_store = @import("slot_store.zig");
const slot_hash = @import("slot_hash.zig");
const code_pad = @import("code_pad.zig");
const SlabPool = @import("../internal/slab_pool.zig").SlabPool;
const slot_key = @import("slot_key.zig");
const undo = @import("undo_log.zig");
const SlotKey = slot_store.SlotKey;
pub const SlotStore = slot_store.SlotStore;

/// EIP-7702 delegation designator: `0xef0100 || address`.
const DELEGATION_PREFIX = [_]u8{ 0xef, 0x01, 0x00 };
const DELEGATION_DESIGNATOR_LENGTH = DELEGATION_PREFIX.len + 20;

/// The delegate a designator names, or null when `code` is not a designator.
fn delegationTarget(code: []const u8) ?[20]u8 {
    if (code.len != DELEGATION_DESIGNATOR_LENGTH) return null;
    if (!std.mem.startsWith(u8, code, &DELEGATION_PREFIX)) return null;
    return code[DELEGATION_PREFIX.len..][0..20].*;
}

/// High-performance in-memory database for EVM state
pub const Database = struct {
    /// Only base-layer code enters these slots. An overlay write invalidates its
    /// address too, so discarding an overlay never exposes an overlay-owned slice.
    pub const CachedCode = struct { address: [20]u8, hash: [32]u8, bytes: []const u8 };
    /// 2-entry epoch-guarded base-layer `Account` pointer cache entry (typically
    /// holds block coinbase + current tx sender across debit, transfer, and fee refund).
    const HotAccount = struct {
        address: [20]u8 = @splat(0),
        ptr: ?*Account = null,
        epoch: u64 = 0,
    };

    /// 2-way set-associative hot code cache (512 sets x 2 ways = 1,024 entries,
    /// ~80 KiB L2-resident, indexed with a vanity-safe address mix).
    hot_code: [512][2]?CachedCode = @splat(.{ null, null }),
    hot_accounts: [2]HotAccount = @splat(.{}),
    accounts_epoch: u64 = 1,

    accounts: std.HashMap([20]u8, Account, ArrayHashContext, std.hash_map.default_max_load_percentage),
    /// Persistent storage with its per-address index. Write it through `set_storage`.
    storage: SlotStore,
    transient_storage: TransientMap,
    code_storage: CodeMap,
    code_pool: SlabPool,
    /// Open snapshots, oldest first. Each one is a position in `undo_log`.
    snapshots: std.ArrayList(Snapshot),
    /// Previous values of every write made while a snapshot is open, oldest first.
    undo_log: undo.UndoLog,
    /// Delegate of every designator `set_code` has seen, by code hash. The mapping
    /// is a property of the code's content, so entries are never undone or removed.
    delegation_targets: std.HashMap([32]u8, [20]u8, CodeHashContext, std.hash_map.default_max_load_percentage),
    next_snapshot_id: u64,
    /// Monotonic non-zero epoch bumped on any storage map structural change, revert, or overlay switch.
    /// `0` is reserved as an invalid cache sentinel for `Evm.WarmSlotEntry`.
    /// `try_update_slot_fast` updates in place without bumping, preserving valid cached `*u256` pointers.
    storage_epoch: u64 = 1,
    /// Coreth partitions persistent slots by bit 0 of the first big-endian byte.
    /// The execution host scopes this flag to a transaction. Raw state import stays unmodified.
    partition_storage: bool = false,

    /// Active non-zero snapshot epoch for `WarmSlotEntry.undo_snapshot_ver` and
    /// `TransientCacheEntry.undo_snap_ver`. Fresh epochs are allocated from the
    /// strictly monotonic `next_snapshot_epoch` (ABA-free across reverts), and a
    /// zero-write child `commit_to_depth` restores the parent's `prev_epoch`.
    snapshot_epoch: u64 = 1,
    next_snapshot_epoch: u64 = 1,
    /// Monotonic non-zero epoch bumped on transient clear, revert, overlay switch, or map rehash.
    transient_epoch: u64 = 1,
    /// 16-entry direct-mapped cache for hot EIP-1153 transient storage slots.
    transient_cache: [transient_cache_len]TransientCacheEntry = @splat(.{}),
    /// Conservative presence mask for built-in precompile addresses (`0x00..0x1f`,
    /// plus `0x0100` for EIP-7951 P256VERIFY). When a bit is 0, no account exists at
    /// that address in base or overlay (neither EIP-7702 delegated nor prunable).
    precompile_accounts_mask: u32 = 0,
    precompile_p256_account_present: bool = false,
    allocator: std.mem.Allocator,
    // Ephemeral overlay state (active only during simulate)
    overlay_active: bool = false,
    /// Single-entry inline fast path for ephemeral overlay account writes. Most
    /// `simulate()` calls write only the transaction origin, so keeping the first
    /// distinct account inline avoids allocating, hashing, probing, and clearing
    /// `overlay_accounts`. A second distinct address spills into `overlay_accounts`.
    overlay_single_addr: [20]u8 = @splat(0),
    overlay_single_val: ?Account = null,
    overlay_single_active: bool = false,
    overlay_single_spilled: bool = false,
    /// Overlay accounts. A null value is a tombstone: the account is deleted in the view.
    overlay_accounts: std.HashMap([20]u8, ?Account, ArrayHashContext, std.hash_map.default_max_load_percentage),
    /// First allocation failure of a write or snapshot since the field was last
    /// cleared. Callers that turn a failed write into something else (an EVM frame
    /// halts on a failed SSTORE) cannot lose it: whoever runs the transaction reads
    /// this field and aborts. The host clears it; `Evm.call` does at its start.
    failure: ?Error = null,
    /// Overlay storage. A zero value hides a non-zero base slot.
    overlay_storage: SlotStore,
    overlay_transient: TransientMap,
    overlay_code: CodeMap,
    /// Ephemeral views opened inside the outermost one, oldest first.
    nested_views: std.ArrayList(NestedView) = .empty,
    /// Which overlay tables have been written since they were last cleared.
    overlay_dirty: OverlayDirty = .{},
    /// True when base transient storage has been written since it was last cleared.
    transient_dirty: bool = false,
    /// Active slot count and spill flag for the 8-slot inline base transient store
    /// (packed next to `transient_dirty` so cold txs touch one cache line).
    transient_inline_len: u8 = 0,
    transient_spilled: bool = false,
    /// Active slot count and spill flag for the 8-slot inline overlay transient store.
    overlay_transient_inline_len: u8 = 0,
    overlay_transient_spilled: bool = false,
    /// 8-slot inline SoA backing store for base EIP-1153 transient storage (kept at
    /// the tail of `Database` so `storage` / `overlay_active` cache layout is unchanged).
    transient_inline: TransientInlineStore = .{},
    /// 8-slot inline SoA backing store for overlay EIP-1153 transient storage (`simulate()`).
    overlay_transient_inline: TransientInlineStore = .{},

    /// Overlay tables written since the last `clearOverlay`. A clean table holds
    /// nothing and no undo entry points into it.
    const OverlayDirty = packed struct(u8) {
        accounts: bool = false,
        storage: bool = false,
        transient: bool = false,
        code: bool = false,
        transient_cleared: bool = false,
        _: u3 = 0,

        fn any(self: OverlayDirty) bool {
            return @as(u8, @bitCast(self)) != 0;
        }
    };

    pub const transient_cache_bits: u6 = 4;
    pub const transient_cache_len: usize = 1 << transient_cache_bits;

    /// Stored transient slot value paired with its snapshot undo-dedup epoch so
    /// `getTransientSlow` never poisons `transient_cache.undo_snap_ver = 0` and
    /// `writeTransientSlot` skips `undo_log.isTopLiveSlot` scans on repeated writes.
    const TransientSlot = struct {
        value: u256,
        undo_epoch: u64 = 0,
    };

    const TransientMap = std.HashMap(StorageKey, TransientSlot, StorageKeyContext, std.hash_map.default_max_load_percentage);

    /// Where a nested ephemeral view started.
    const NestedView = struct {
        /// Open snapshots when the view began; its own snapshot sits at this index.
        snapshot_depth: usize,
        /// The overlay's transient slots when the view began, or null if it had none.
        saved_transient: ?TransientMap,
        /// Whether the enclosing view had already cleared base transient storage.
        transient_cleared: bool = false,
    };

    /// Code by code hash.
    /// Stored bytecode slices in `code_storage`/`overlay_code` are allocated with
    /// `code_pad.len` trailing zero bytes (`code_pad.alloc`, released by
    /// `code_pad.free`), so Tier 0 dispatch and PUSH decoding omit their
    /// `pc < code_end` bounds checks without copying.
    pub const code_has_stop_sentinel = true;
    /// Trailing zero bytes required past the end of every stored or borrowed code slice.
    pub const code_pad_len: usize = code_pad.len;

    const CodeMap = std.HashMap([32]u8, [:0]const u8, CodeHashContext, std.hash_map.default_max_load_percentage);

    /// Database operation errors
    pub const Error = error{
        /// Account not found in the database
        AccountNotFound,
        /// Storage slot not found for the given address
        StorageNotFound,
        /// Contract code not found for the given hash
        CodeNotFound,
        /// Invalid address format
        InvalidAddress,
        /// Database corruption detected
        DatabaseCorrupted,
        /// Network error when accessing remote database
        NetworkError,
        /// Permission denied accessing database
        PermissionDenied,
        /// Out of memory during database operation
        OutOfMemory,
        /// Invalid snapshot identifier
        InvalidSnapshot,
        /// Batch operation not in progress
        NoBatchInProgress,
        /// Snapshot not found
        SnapshotNotFound,
        /// Write protection for static calls
        WriteProtection,
    };

    const StorageKey = SlotKey;

    /// An open snapshot: its ID and the undo log length when it was created.
    const Snapshot = struct {
        id: u64,
        undo_len: usize,
        prev_epoch: u64,
    };

    /// The map a write landed in.
    const Layer = undo.Layer;

    /// What a layer held for an account before a write.
    const PreviousAccount = undo.PreviousAccount;

    const ArrayHashContext = struct {
        pub fn hash(self: @This(), s: anytype) u64 {
            _ = self;
            if (@TypeOf(s) == [20]u8) {
                const lo = std.mem.readInt(u64, s[0..8], .little);
                const mid = std.mem.readInt(u64, s[8..16], .little);
                const hi: u64 = std.mem.readInt(u32, s[16..20], .little);
                var h = (lo ^ (hi *% 0x9E3779B97F4A7C15)) *% 0xBF58476D1CE4E5B9;
                h ^= mid;
                h = (h ^ (h >> 30)) *% 0x94D049BB133111EB;
                return h ^ (h >> 31);
            }
            return std.hash_map.hashString(@as([]const u8, &s));
        }
        pub fn eql(self: @This(), a: anytype, b: anytype) bool {
            _ = self;
            if (@TypeOf(a) == [20]u8) return slot_key.bytesEqual(20, &a, &b);
            if (@TypeOf(a) == [32]u8) return slot_key.bytesEqual(32, &a, &b);
            return std.mem.eql(u8, &a, &b);
        }
    };

    /// Context for maps keyed by a keccak256 code hash. The key is already
    /// uniformly distributed, so its first eight bytes are the table hash; the
    /// full 32 bytes still decide equality.
    pub const CodeHashContext = struct {
        pub fn hash(_: @This(), key: [32]u8) u64 {
            return std.mem.readInt(u64, key[0..8], .little);
        }
        pub fn eql(_: @This(), a: [32]u8, b: [32]u8) bool {
            return slot_key.bytesEqual(32, &a, &b);
        }
    };

    const StorageKeyContext = slot_store.SlotKeyContext;

    /// Vanity-safe 9-bit set index skipping leading zero bytes (`addr[0..3]`)
    /// common on CREATE2/vanity mainnet routers (Seaport, Permit2, Universal Router).
    inline fn codeSetIndex(address: [20]u8) u9 {
        const w1 = std.mem.readInt(u64, address[8..16], .little);
        const w2: u64 = std.mem.readInt(u32, address[16..20], .little);
        const mixed = w1 ^ (w1 >> 32) ^ w2;
        return @truncate(mixed ^ (mixed >> 9));
    }

    inline fn invalidateHotCode(self: *Database, address: [20]u8) void {
        const set = &self.hot_code[codeSetIndex(address)];
        if (set[0]) |w0| {
            if (slot_key.bytesEqual(20, &w0.address, &address)) {
                set[0] = set[1];
                set[1] = null;
                return;
            }
        }
        if (set[1]) |w1| {
            if (slot_key.bytesEqual(20, &w1.address, &address)) {
                set[1] = null;
            }
        }
    }

    inline fn bumpAccountsEpoch(self: *Database) void {
        self.accounts_epoch = if (self.accounts_epoch == std.math.maxInt(u64)) 1 else self.accounts_epoch + 1;
    }

    inline fn lookupHotAccountPtr(self: *const Database, address: [20]u8) ?*Account {
        const ep = self.accounts_epoch;
        if (self.hot_accounts[0].epoch == ep and slot_key.bytesEqual(20, &self.hot_accounts[0].address, &address)) {
            return self.hot_accounts[0].ptr;
        }
        if (self.hot_accounts[1].epoch == ep and slot_key.bytesEqual(20, &self.hot_accounts[1].address, &address)) {
            return self.hot_accounts[1].ptr;
        }
        return null;
    }

    inline fn rememberHotAccount(self: *Database, address: [20]u8, ptr: *Account) void {
        const ep = self.accounts_epoch;
        if (self.hot_accounts[0].epoch == ep and slot_key.bytesEqual(20, &self.hot_accounts[0].address, &address)) {
            self.hot_accounts[0].ptr = ptr;
            return;
        }
        self.hot_accounts[1] = self.hot_accounts[0];
        self.hot_accounts[0] = .{ .address = address, .ptr = ptr, .epoch = ep };
    }

    pub fn cachedCode(self: *const Database, address: [20]u8) ?CachedCode {
        const set = &self.hot_code[codeSetIndex(address)];
        if (set[0]) |entry| {
            if (slot_key.bytesEqual(20, &entry.address, &address)) return entry;
        }
        if (set[1]) |entry| {
            if (slot_key.bytesEqual(20, &entry.address, &address)) return entry;
        }
        return null;
    }

    /// Returns true if `address` (known to have upper 18 bytes zero) might exist in
    /// `accounts` or the ephemeral overlay. Conservative: a false result guarantees
    /// `get_account(address) == null`.
    pub inline fn hasPrecompileAccount(self: *const Database, address: [20]u8) bool {
        if (address[18] == 0) {
            if (address[19] < 32) {
                return (self.precompile_accounts_mask & (@as(u32, 1) << @intCast(address[19]))) != 0;
            }
            return true;
        }
        if (address[18] == 0x01 and address[19] == 0x00) {
            return self.precompile_p256_account_present;
        }
        return true;
    }

    inline fn notePrecompileAccount(self: *Database, address: [20]u8) void {
        const hi = std.mem.readInt(u128, address[0..16], .big) |
            @as(u128, std.mem.readInt(u16, address[16..18], .big));
        if (hi != 0) return;
        if (address[18] == 0 and address[19] < 32) {
            self.precompile_accounts_mask |= @as(u32, 1) << @intCast(address[19]);
        } else if (address[18] == 0x01 and address[19] == 0x00) {
            self.precompile_p256_account_present = true;
        }
    }

    inline fn getOverlayAccount(self: *const Database, address: [20]u8) ??Account {
        if (!self.overlay_single_spilled) {
            if (self.overlay_single_active and slot_key.bytesEqual(20, &self.overlay_single_addr, &address)) {
                return self.overlay_single_val;
            }
            return null;
        }
        return self.overlay_accounts.get(address);
    }

    pub fn rememberCode(self: *Database, address: [20]u8, hash: [32]u8, bytes: []const u8) void {
        if (self.overlay_active and ((self.overlay_dirty.accounts and self.getOverlayAccount(address) != null) or
            (self.overlay_dirty.code and self.overlay_code.contains(hash)))) return;
        const set = &self.hot_code[codeSetIndex(address)];
        const fresh = CachedCode{ .address = address, .hash = hash, .bytes = bytes };
        if (set[0]) |w0| {
            if (slot_key.bytesEqual(20, &w0.address, &address)) {
                set[0] = fresh;
                return;
            }
            set[1] = w0;
        }
        set[0] = fresh;
    }

    // =========================================================================
    // Lifecycle & Ephemeral Overlay Views
    // =========================================================================

    pub fn init(allocator: std.mem.Allocator) Database {
        const load = std.hash_map.default_max_load_percentage;
        return Database{
            .accounts = std.HashMap([20]u8, Account, ArrayHashContext, load).init(allocator),
            .storage = SlotStore.init(allocator),
            .transient_storage = TransientMap.init(allocator),
            .code_storage = CodeMap.init(allocator),
            .code_pool = SlabPool.init(allocator),
            .snapshots = .empty,
            .undo_log = .empty,
            .delegation_targets = std.HashMap([32]u8, [20]u8, CodeHashContext, load).init(allocator),
            .next_snapshot_id = 1,
            .allocator = allocator,
            .overlay_active = false,
            .overlay_accounts = std.HashMap([20]u8, ?Account, ArrayHashContext, load).init(allocator),
            .overlay_storage = SlotStore.init(allocator),
            .overlay_transient = TransientMap.init(allocator),
            .overlay_code = CodeMap.init(allocator),
        };
    }

    /// Free all allocated code slices in a code storage HashMap.
    ///
    /// Safety: Zig's HashMap iterator is stable during iteration because we're only
    /// freeing the memory that the value *points to* (the code slice), not modifying
    /// the HashMap entry itself. The HashMap structure remains unchanged.
    fn freeAllCodeInMap(self: *Database, code_map: *CodeMap) void {
        var it = code_map.iterator();
        while (it.next()) |entry| {
            code_pad.free(self.allocator, entry.value_ptr.*);
        }
    }

    /// Drop everything the overlay holds and forget undo entries that point into it.
    ///
    /// Only tables written since the last clear are cleared: clearing a hash map
    /// rewrites its whole metadata array, however little it holds. A table is
    /// also cleared when it holds entries without being marked (a host wrote the
    /// field directly). An undo entry for the overlay exists only when an overlay
    /// table was written, so a clean overlay skips the undo-log scan as well.
    inline fn bumpStorageEpoch(self: *Database) void {
        self.storage_epoch = if (self.storage_epoch == std.math.maxInt(u64)) 1 else self.storage_epoch + 1;
    }

    inline fn clearOverlay(self: *Database) void {
        if (!self.overlay_single_spilled and !self.overlay_transient_spilled and
            self.overlay_transient_inline_len == 0 and self.undo_log.len() == 0 and
            !self.overlay_dirty.storage and !self.overlay_dirty.transient and !self.overlay_dirty.code and
            self.overlay_accounts.count() == 0 and self.overlay_storage.count() == 0 and
            self.overlay_transient.count() == 0 and self.overlay_code.count() == 0)
        {
            self.overlay_single_active = false;
            self.overlay_dirty = .{};
            return;
        }
        self.clearOverlaySlow();
    }

    noinline fn clearOverlaySlow(self: *Database) void {
        self.bumpStorageEpoch();
        const dirty = self.overlay_dirty;
        if (dirty.any() and self.undo_log.len() != 0) self.undo_log.discardLayer(.overlay);
        self.overlay_single_active = false;
        if (self.overlay_single_spilled or self.overlay_accounts.count() != 0) self.overlay_accounts.clearRetainingCapacity();
        self.overlay_single_spilled = false;
        if (dirty.storage or self.overlay_storage.count() != 0) self.overlay_storage.clearRetainingCapacity();
        if (dirty.transient or self.overlay_transient_inline_len != 0 or self.overlay_transient_spilled or self.overlay_transient.count() != 0) {
            if (self.overlay_transient_spilled or self.overlay_transient.count() != 0) {
                self.overlay_transient.clearRetainingCapacity();
            }
            self.overlay_transient_inline_len = 0;
            self.overlay_transient_spilled = false;
            self.bumpTransientEpoch();
        }
        if (dirty.code or self.overlay_code.count() != 0) {
            self.freeAllCodeInMap(&self.overlay_code);
            self.overlay_code.clearRetainingCapacity();
        }
        self.overlay_dirty = .{};
    }

    /// True when no overlay table has been written since the overlay was last
    /// cleared: entering or leaving a view then costs O(1).
    pub fn overlayIsClean(self: *const Database) bool {
        return !self.overlay_dirty.any();
    }

    /// Open an ephemeral view: until the matching `discard_ephemeral_view`, every
    /// write lands in the overlay and base state is not changed.
    ///
    /// Views nest. The outermost view owns the overlay and clears it on discard. A
    /// view opened inside another one keeps the outer view's writes visible and
    /// marks its own start with a snapshot (plus a copy of the overlay's transient
    /// slots, which `clear_transient_storage` drops without an undo record), so
    /// discarding it removes exactly the writes made since, never the outer view's.
    /// Opening the outermost view cannot fail; a nested one allocates its mark.
    inline fn bumpSnapshotEpoch(self: *Database) void {
        self.next_snapshot_epoch = if (self.next_snapshot_epoch == std.math.maxInt(u64)) 1 else self.next_snapshot_epoch + 1;
        self.snapshot_epoch = self.next_snapshot_epoch;
    }

    pub inline fn begin_ephemeral_view(self: *Database) Error!void {
        self.bumpSnapshotEpoch();
        if (!self.overlay_active) {
            self.clearOverlay();
            self.overlay_active = true;
            self.bumpStorageEpoch();
            self.bumpTransientEpoch();
            return;
        }
        return self.beginNestedEphemeralView();
    }

    noinline fn beginNestedEphemeralView(self: *Database) Error!void {
        errdefer self.noteAllocationFailure();
        try self.nested_views.ensureUnusedCapacity(self.allocator, 1);
        if (!self.overlay_transient_spilled and self.overlay_transient_inline_len != 0) {
            try self.spillOverlayTransientInline();
        }
        var saved_transient: ?TransientMap = null;
        if (self.overlay_transient.count() != 0) saved_transient = try self.overlay_transient.clone();
        errdefer if (saved_transient) |*saved| saved.deinit();
        const depth = self.snapshots.items.len;
        _ = try self.create_snapshot();
        self.nested_views.appendAssumeCapacity(.{
            .snapshot_depth = depth,
            .saved_transient = saved_transient,
            .transient_cleared = self.overlay_dirty.transient_cleared,
        });
    }

    /// Close the innermost open ephemeral view and drop its writes. Does nothing
    /// when no view is open. Never allocates and cannot fail.
    pub inline fn discard_ephemeral_view(self: *Database) void {
        self.bumpSnapshotEpoch();
        if (!self.overlay_active) return;
        if (self.nested_views.items.len == 0) {
            self.overlay_active = false;
            self.bumpStorageEpoch();
            self.bumpTransientEpoch();
            self.clearOverlay();
            return;
        }
        self.discardNestedEphemeralView();
    }

    noinline fn discardNestedEphemeralView(self: *Database) void {
        var view = self.nested_views.pop() orelse return;
        self.revert_to_depth(view.snapshot_depth);
        // Transient slots the nested view left behind have no undo record once a
        // transaction end cleared them, so the saved table replaces the current one.
        self.bumpTransientEpoch();
        self.overlay_dirty.transient_cleared = view.transient_cleared;
        self.overlay_transient_inline_len = 0;
        if (view.saved_transient) |*saved| {
            std.mem.swap(TransientMap, &self.overlay_transient, saved);
            saved.deinit();
            self.overlay_transient_spilled = true;
            self.overlay_dirty.transient = true;
            return;
        }
        self.overlay_transient_spilled = false;
        if (self.overlay_transient.count() != 0) self.overlay_transient.clearRetainingCapacity();
    }

    /// Number of open ephemeral views, the outermost included.
    pub fn ephemeral_view_depth(self: *const Database) usize {
        if (!self.overlay_active) return 0;
        return self.nested_views.items.len + 1;
    }

    /// Clean up database resources
    pub fn deinit(self: *Database) void {
        self.accounts.deinit();
        self.storage.deinit();
        self.transient_storage.deinit();
        self.delegation_targets.deinit();

        self.code_storage.deinit();
        self.code_pool.deinit();

        self.snapshots.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        // Deinit overlay
        self.freeAllCodeInMap(&self.overlay_code);
        self.overlay_code.deinit();
        self.overlay_accounts.deinit();
        self.overlay_storage.deinit();
        self.overlay_transient.deinit();
        for (self.nested_views.items) |*view| {
            if (view.saved_transient) |*saved| saved.deinit();
        }
        self.nested_views.deinit(self.allocator);
    }

    /// Remember that a write or snapshot ran out of memory. See `failure`. Used by
    /// the functions whose only possible error is an allocation failure.
    fn noteAllocationFailure(self: *Database) void {
        if (self.failure == null) self.failure = Error.OutOfMemory;
    }

    // Undo log

    /// True while a snapshot is open, which is when writes must be recorded.
    inline fn recording(self: *const Database) bool {
        return self.snapshots.items.len != 0;
    }

    /// Make room for one undo record of `kind`, so that recording after the map
    /// write cannot fail.
    inline fn reserveUndo(self: *Database, comptime kind: undo.Kind) Error!void {
        if (self.recording()) try self.undo_log.reserve(self.allocator, kind);
    }

    /// Record an account write in space reserved by `reserveUndo(.account)`.
    inline fn recordAccountUndo(self: *Database, layer: Layer, address: [20]u8, previous: PreviousAccount) void {
        if (self.recording()) self.undo_log.pushAccount(layer, address, previous);
    }

    /// Record a slot write in space reserved by `reserveUndo(kind)`.
    inline fn recordSlotUndo(
        self: *Database,
        comptime kind: undo.Kind,
        layer: Layer,
        key: StorageKey,
        previous: ?u256,
    ) void {
        if (self.recording()) self.undo_log.pushSlot(kind, layer, key, previous);
    }

    /// Record a code insertion in space reserved by `reserveUndo(.code)`.
    inline fn recordCodeUndo(self: *Database, layer: Layer, hash: [32]u8) void {
        if (self.recording()) self.undo_log.pushCode(layer, hash);
    }

    /// Write `value` into the overlay account layer, keeping a single distinct
    /// address inline until a second address forces a spill into `overlay_accounts`.
    fn writeOverlayAccount(self: *Database, address: [20]u8, value: ?Account) Error!void {
        try self.reserveUndo(.account);
        if (!self.overlay_single_spilled) {
            if (!self.overlay_single_active) {
                self.overlay_single_addr = address;
                self.overlay_single_val = value;
                self.overlay_single_active = true;
                self.overlay_dirty.accounts = true;
                self.recordAccountUndo(.overlay, address, .absent);
                return;
            }
            if (slot_key.bytesEqual(20, &self.overlay_single_addr, &address)) {
                const previous: PreviousAccount = if (self.overlay_single_val) |acc| .{ .present = acc } else .deleted;
                self.overlay_single_val = value;
                self.recordAccountUndo(.overlay, address, previous);
                return;
            }
            try self.overlay_accounts.put(self.overlay_single_addr, self.overlay_single_val);
            self.overlay_single_active = false;
            self.overlay_single_spilled = true;
        }
        self.overlay_dirty.accounts = true;
        const slot = try self.overlay_accounts.getOrPut(address);
        const previous: PreviousAccount = if (!slot.found_existing)
            .absent
        else if (slot.value_ptr.*) |account|
            .{ .present = account }
        else
            .deleted;
        self.recordAccountUndo(.overlay, address, previous);
        slot.value_ptr.* = value;
    }

    /// Write a slot into a storage layer and record what it replaces. `hash` is
    /// the slot's `slot_hash`. The store keeps its per-address non-zero count.
    fn writeSlot(self: *Database, store: *SlotStore, layer: Layer, key: StorageKey, hash: u64, value: u256) Error!void {
        const should_record = if (self.snapshots.items.len == 0)
            false
        else
            !self.undo_log.isTopLiveSlot(
                self.snapshots.items[self.snapshots.items.len - 1].undo_len,
                .storage,
                layer,
                key,
            );
        if (should_record) try self.undo_log.reserve(self.allocator, .storage);
        if (layer == .overlay) self.overlay_dirty.storage = true;
        const previous = try store.putHashed(key, hash, value);
        self.bumpStorageEpoch();
        if (should_record) self.undo_log.pushSlotHashed(.storage, layer, key, hash, previous);
    }

    fn writeSlotPtr(
        self: *Database,
        store: *SlotStore,
        layer: Layer,
        key: StorageKey,
        hash: u64,
        value: u256,
        known_absent: bool,
    ) Error!*u256 {
        const should_record = if (self.snapshots.items.len == 0)
            false
        else if (known_absent)
            true
        else
            !self.undo_log.isTopLiveSlot(
                self.snapshots.items[self.snapshots.items.len - 1].undo_len,
                .storage,
                layer,
                key,
            );
        if (should_record) try self.undo_log.reserve(self.allocator, .storage);
        if (layer == .overlay) self.overlay_dirty.storage = true;
        const put = if (known_absent)
            try store.putAbsentHashedWithPtr(key, hash, value)
        else
            try store.putHashedWithPtr(key, hash, value);
        if (put.reallocated or self.partition_storage) self.bumpStorageEpoch();
        if (should_record) self.undo_log.pushSlotHashed(.storage, layer, key, hash, put.previous);
        return put.ptr;
    }

    /// ABI-pinned 80-byte transient cache entry shared with native JIT inline probes.
    pub const TransientCacheEntry = extern struct {
        key_limbs: [4]u64 = @splat(0),
        epoch: u64 = 0,
        undo_snap_ver: u64 = 0,
        value_ptr: ?*anyopaque = null,
        address: [20]u8 = @splat(0),
        is_overlay: bool = false,
        _pad: [3]u8 = @splat(0),

        pub inline fn keyU256(self: *const TransientCacheEntry) u256 {
            return @bitCast(self.key_limbs);
        }

        pub inline fn valuePtr(self: *const TransientCacheEntry) ?*u256 {
            const raw = self.value_ptr orelse return null;
            return @ptrCast(@alignCast(raw));
        }

        pub inline fn make(
            epoch: u64,
            undo_snap_ver: u64,
            key: u256,
            address: [20]u8,
            is_overlay: bool,
            value_ptr: ?*u256,
        ) TransientCacheEntry {
            return .{
                .key_limbs = @bitCast(key),
                .epoch = epoch,
                .undo_snap_ver = undo_snap_ver,
                .value_ptr = if (value_ptr) |p| @ptrCast(p) else null,
                .address = address,
                .is_overlay = is_overlay,
            };
        }

        comptime {
            if (@sizeOf(@This()) != 80) @compileError("TransientCacheEntry must stay 80 bytes");
        }
    };

    /// 8-slot Structure-of-Arrays inline transient store. Scanning `tags[0..len]`
    /// touches at most one 64-byte cache line on misses instead of 12 lines for AoS.
    const TransientInlineStore = struct {
        tags: [8]u64 = undefined,
        keys: [8]u256 = undefined,
        values: [8]u256 = undefined,
        undo_epochs: [8]u64 = undefined,
        addresses: [8][20]u8 = undefined,

        inline fn find(self: *const TransientInlineStore, len: usize, tag: u64, address: [20]u8, key: u256) ?usize {
            for (self.tags[0..len], 0..) |t, i| {
                if (t == tag and self.keys[i] == key and slot_key.bytesEqual(20, &self.addresses[i], &address)) {
                    return i;
                }
            }
            return null;
        }
    };

    inline fn transientTag(address: [20]u8, key: u256) u64 {
        const k0: u64 = @truncate(key);
        const k1: u64 = @truncate(key >> 64);
        const k2: u64 = @truncate(key >> 128);
        const k3: u64 = @truncate(key >> 192);
        const a0 = std.mem.readInt(u64, address[0..8], .little);
        const a1 = std.mem.readInt(u64, address[8..16], .little);
        const a2: u64 = std.mem.readInt(u32, address[16..20], .little);
        const h = (k0 ^ a0) +% ((k1 ^ a1) *% 0x9E37_79B9_7F4A_7C15) +% ((k2 ^ k3 ^ a2) *% 0xBF58_476D_1CE4_E5B9);
        return h ^ (h >> 32);
    }

    inline fn transientCacheIndex(address: [20]u8, key: u256) usize {
        const k0: u64 = @truncate(key);
        const k3: u64 = @truncate(key >> 192);
        return @as(usize, @truncate(k0 ^ k3 ^ @as(u64, address[19]))) & (transient_cache_len - 1);
    }

    inline fn bumpTransientEpoch(self: *Database) void {
        self.transient_epoch = if (self.transient_epoch == std.math.maxInt(u64)) 1 else self.transient_epoch + 1;
    }

    noinline fn spillTransientInline(self: *Database) Error!void {
        errdefer self.noteAllocationFailure();
        const len: usize = self.transient_inline_len;
        try self.transient_storage.ensureUnusedCapacity(@as(u32, self.transient_inline_len) + 1);
        for (0..len) |i| {
            self.transient_storage.putAssumeCapacity(
                .{ .address = self.transient_inline.addresses[i], .key = self.transient_inline.keys[i] },
                .{ .value = self.transient_inline.values[i], .undo_epoch = self.transient_inline.undo_epochs[i] },
            );
        }
        self.transient_inline_len = 0;
        self.transient_spilled = true;
        self.bumpTransientEpoch();
    }

    noinline fn spillOverlayTransientInline(self: *Database) Error!void {
        errdefer self.noteAllocationFailure();
        const len: usize = self.overlay_transient_inline_len;
        try self.overlay_transient.ensureUnusedCapacity(@as(u32, self.overlay_transient_inline_len) + 1);
        for (0..len) |i| {
            self.overlay_transient.putAssumeCapacity(
                .{ .address = self.overlay_transient_inline.addresses[i], .key = self.overlay_transient_inline.keys[i] },
                .{ .value = self.overlay_transient_inline.values[i], .undo_epoch = self.overlay_transient_inline.undo_epochs[i] },
            );
        }
        self.overlay_transient_inline_len = 0;
        self.overlay_transient_spilled = true;
        self.bumpTransientEpoch();
    }

    fn restoreTransientMap(map: *TransientMap, key: StorageKey, previous: ?u256) void {
        const value = previous orelse {
            _ = map.remove(key);
            return;
        };
        if (map.getPtr(key)) |ptr| {
            ptr.* = .{ .value = value, .undo_epoch = 0 };
            return;
        }
        map.putAssumeCapacity(key, .{ .value = value, .undo_epoch = 0 });
    }

    fn restoreTransientInline(
        store: *TransientInlineStore,
        len_ptr: *u8,
        key: StorageKey,
        previous: ?u256,
    ) void {
        const len: usize = len_ptr.*;
        const tag = transientTag(key.address, key.key);
        if (store.find(len, tag, key.address, key.key)) |i| {
            if (previous) |val| {
                store.values[i] = val;
                store.undo_epochs[i] = 0;
            } else {
                const last = len - 1;
                if (i < last) {
                    store.tags[i] = store.tags[last];
                    store.keys[i] = store.keys[last];
                    store.values[i] = store.values[last];
                    store.undo_epochs[i] = store.undo_epochs[last];
                    store.addresses[i] = store.addresses[last];
                }
                len_ptr.* = @intCast(last);
            }
            return;
        }
        if (previous) |val| {
            if (len < store.tags.len) {
                store.tags[len] = tag;
                store.keys[len] = key.key;
                store.values[len] = val;
                store.undo_epochs[len] = 0;
                store.addresses[len] = key.address;
                len_ptr.* = @intCast(len + 1);
            }
        }
    }

    fn restoreTransientBase(self: *Database, key: StorageKey, previous: ?u256) void {
        if (self.transient_spilled) {
            restoreTransientMap(&self.transient_storage, key, previous);
            return;
        }
        restoreTransientInline(&self.transient_inline, &self.transient_inline_len, key, previous);
    }

    fn restoreTransientOverlay(self: *Database, key: StorageKey, previous: ?u256) void {
        if (self.overlay_transient_spilled) {
            restoreTransientMap(&self.overlay_transient, key, previous);
            return;
        }
        restoreTransientInline(&self.overlay_transient_inline, &self.overlay_transient_inline_len, key, previous);
    }

    const TransientWriteResult = struct {
        ptr: *u256,
        undo_epoch: u64,
    };

    /// Write a transient slot and record what it replaces. Returns the stable
    /// `*u256` slot pointer and its recorded `undo_epoch` (or null when writing 0 to an absent slot).
    fn writeTransientSlot(
        self: *Database,
        map: *TransientMap,
        layer: Layer,
        key: StorageKey,
        value: u256,
    ) Error!?TransientWriteResult {
        const cap_before = map.capacity();
        if (map.getPtr(key)) |slot_ptr| {
            const previous = slot_ptr.value;
            if (previous == value) return .{ .ptr = &slot_ptr.value, .undo_epoch = slot_ptr.undo_epoch };
            const should_record = self.recording() and slot_ptr.undo_epoch != self.snapshot_epoch;
            if (should_record) try self.undo_log.reserve(self.allocator, .transient);
            switch (layer) {
                .base => self.transient_dirty = true,
                .overlay => self.overlay_dirty.transient = true,
            }
            if (should_record) {
                self.undo_log.pushSlot(.transient, layer, key, previous);
                slot_ptr.undo_epoch = self.snapshot_epoch;
            }
            slot_ptr.value = value;
            return .{ .ptr = &slot_ptr.value, .undo_epoch = slot_ptr.undo_epoch };
        }
        if (value == 0 and (layer == .base or self.overlay_dirty.transient_cleared or !self.transient_dirty)) {
            return null;
        }
        try self.reserveUndo(.transient);
        switch (layer) {
            .base => self.transient_dirty = true,
            .overlay => self.overlay_dirty.transient = true,
        }
        const slot = try map.getOrPut(key);
        if (map.capacity() != cap_before) self.bumpTransientEpoch();
        const previous: ?u256 = if (slot.found_existing) slot.value_ptr.value else null;
        const snap = if (self.recording()) self.snapshot_epoch else 0;
        self.recordSlotUndo(.transient, layer, key, previous);
        slot.value_ptr.* = .{ .value = value, .undo_epoch = snap };
        return .{ .ptr = &slot.value_ptr.value, .undo_epoch = snap };
    }

    /// Put back what `map` held for `key` before a write: overwrite the entry the
    /// write left, remove it, or re-insert into the slot a removal freed.
    fn restoreEntry(map: anytype, key: anytype, previous: anytype) void {
        const value = previous orelse {
            _ = map.remove(key);
            return;
        };
        if (map.getPtr(key)) |ptr| {
            ptr.* = value;
            return;
        }
        map.putAssumeCapacity(key, value);
    }

    /// Put back what a tombstone-capable account map held before a write.
    fn restoreLayeredAccount(map: anytype, address: [20]u8, previous: PreviousAccount) void {
        switch (previous) {
            .absent => _ = map.remove(address),
            .deleted => restoreEntry(map, address, @as(??Account, @as(?Account, null))),
            .present => |account| restoreEntry(map, address, @as(??Account, @as(?Account, account))),
        }
    }

    /// Undo one recorded write. Never allocates and cannot fail.
    fn applyUndo(self: *Database, record: undo.Record) void {
        switch (record) {
            .account => |e| switch (e.layer) {
                .base => switch (e.previous) {
                    .absent, .deleted => {
                        self.invalidateHotCode(e.address);
                        self.bumpAccountsEpoch();
                        _ = self.accounts.remove(e.address);
                    },
                    .present => |account| {
                        if (self.accounts.getPtr(e.address)) |cur| {
                            if (!std.mem.eql(u8, &cur.code_hash, &account.code_hash) or
                                !std.meta.eql(cur.delegated_address, account.delegated_address))
                            {
                                self.invalidateHotCode(e.address);
                            }
                            cur.* = account;
                        } else {
                            self.invalidateHotCode(e.address);
                            const cap = self.accounts.capacity();
                            restoreEntry(&self.accounts, e.address, @as(?Account, account));
                            if (self.accounts.capacity() != cap) self.bumpAccountsEpoch();
                        }
                    },
                },
                .overlay => {
                    self.invalidateHotCode(e.address);
                    if (!self.overlay_single_spilled) {
                        switch (e.previous) {
                            .absent => self.overlay_single_active = false,
                            .deleted => {
                                self.overlay_single_addr = e.address;
                                self.overlay_single_val = null;
                                self.overlay_single_active = true;
                            },
                            .present => |account| {
                                self.overlay_single_addr = e.address;
                                self.overlay_single_val = account;
                                self.overlay_single_active = true;
                            },
                        }
                    } else {
                        restoreLayeredAccount(&self.overlay_accounts, e.address, e.previous);
                    }
                },
            },
            .storage => |e| {
                self.bumpStorageEpoch();
                switch (e.layer) {
                    .base => self.storage.restoreHashed(e.key, e.hash, e.previous),
                    .overlay => self.overlay_storage.restoreHashed(e.key, e.hash, e.previous),
                }
            },
            .transient => |e| {
                self.bumpTransientEpoch();
                switch (e.layer) {
                    .base => self.restoreTransientBase(e.key, e.previous),
                    .overlay => self.restoreTransientOverlay(e.key, e.previous),
                }
            },
            .code => |e| {
                if (e.layer == .base) self.hot_code = @splat(.{ null, null });
                switch (e.layer) {
                    .base => if (self.code_storage.fetchRemove(e.hash)) |removed| code_pad.free(self.code_pool.allocator(), removed.value),
                    .overlay => if (self.overlay_code.fetchRemove(e.hash)) |removed| code_pad.free(self.allocator, removed.value),
                }
            },
        }
    }

    // Account operations

    /// Get account data for the given address
    pub fn get_account(self: *Database, address: [20]u8) Error!?Account {
        return self.find_account(address);
    }

    /// The account a read sees at `address`, or null. An in-memory lookup that
    /// cannot fail; `get_account` is the same read behind the database interface.
    pub inline fn find_account(self: *const Database, address: [20]u8) ?Account {
        // Check overlay first (simulate mode), skipping clean overlay tables.
        if (self.overlay_active and self.overlay_dirty.accounts) {
            if (self.getOverlayAccount(address)) |maybe_acc| {
                return maybe_acc; // null means deleted in the view
            }
        }
        if (self.lookupHotAccountPtr(address)) |ptr| return ptr.*;
        return self.accounts.get(address);
    }

    /// The stored form of `account`. An account whose code hash names an EIP-7702
    /// designator becomes a delegated EOA (`delegated_address` set, no code hash);
    /// an account with any other code carries no delegation.
    fn normalizeDelegation(self: *const Database, account: Account) Account {
        if (!Account.is_code_hash_present(account.code_hash)) return account;
        var normalized = account;
        if (self.overlay_active and self.overlay_dirty.code) {
            if (self.overlay_code.get(account.code_hash)) |code| {
                if (delegationTarget(code)) |target| {
                    normalized.code_hash = ZERO_CODE_HASH;
                    normalized.delegated_address = .{ .bytes = target };
                    return normalized;
                }
                normalized.delegated_address = null;
                return normalized;
            }
        }
        if (self.delegation_targets.count() != 0) {
            if (self.delegation_targets.get(account.code_hash)) |target| {
                normalized.code_hash = ZERO_CODE_HASH;
                normalized.delegated_address = .{ .bytes = target };
                return normalized;
            }
        }
        normalized.delegated_address = null;
        return normalized;
    }

    // =========================================================================
    // Account State Operations
    // =========================================================================

    /// Set account data for the given address. The account is stored in its
    /// normalized EIP-7702 form (see `normalizeDelegation`).
    pub fn set_account(self: *Database, address: [20]u8, value: Account) Error!void {
        errdefer self.noteAllocationFailure();
        self.notePrecompileAccount(address);
        const account = self.normalizeDelegation(value);
        if (self.overlay_active) {
            self.invalidateHotCode(address);
            return self.writeOverlayAccount(address, account);
        }
        try self.reserveUndo(.account);
        if (self.lookupHotAccountPtr(address)) |ptr| {
            if (!std.mem.eql(u8, &ptr.code_hash, &account.code_hash) or
                !std.meta.eql(ptr.delegated_address, account.delegated_address))
            {
                self.invalidateHotCode(address);
            }
            self.recordAccountUndo(.base, address, .{ .present = ptr.* });
            ptr.* = account;
            return;
        }
        const cap = self.accounts.capacity();
        const slot = try self.accounts.getOrPut(address);
        if (self.accounts.capacity() != cap) self.bumpAccountsEpoch();
        const previous: PreviousAccount = if (slot.found_existing) .{ .present = slot.value_ptr.* } else .absent;
        if (!slot.found_existing or
            !std.mem.eql(u8, &slot.value_ptr.code_hash, &account.code_hash) or
            !std.meta.eql(slot.value_ptr.delegated_address, account.delegated_address))
        {
            self.invalidateHotCode(address);
        }
        self.recordAccountUndo(.base, address, previous);
        slot.value_ptr.* = account;
        self.rememberHotAccount(address, slot.value_ptr);
    }

    /// Credit `delta` wei to `address` in place without re-normalizing code/delegation
    /// or touching `hot_code` (only `balance` changes). Returns `false` on u256 overflow
    /// without modifying state.
    pub fn credit_balance(self: *Database, address: [20]u8, delta: u256) Error!bool {
        errdefer self.noteAllocationFailure();
        if (self.overlay_active) {
            var acc = (try self.get_account(address)) orelse Account.zero();
            acc.balance = std.math.add(u256, acc.balance, delta) catch return false;
            self.notePrecompileAccount(address);
            try self.writeOverlayAccount(address, acc);
            return true;
        }
        try self.reserveUndo(.account);
        if (self.lookupHotAccountPtr(address)) |ptr| {
            const next_bal = std.math.add(u256, ptr.balance, delta) catch return false;
            self.recordAccountUndo(.base, address, .{ .present = ptr.* });
            ptr.balance = next_bal;
            return true;
        }
        const cap = self.accounts.capacity();
        const slot = try self.accounts.getOrPut(address);
        if (self.accounts.capacity() != cap) self.bumpAccountsEpoch();
        if (slot.found_existing) {
            const next_bal = std.math.add(u256, slot.value_ptr.balance, delta) catch return false;
            self.recordAccountUndo(.base, address, .{ .present = slot.value_ptr.* });
            slot.value_ptr.balance = next_bal;
            self.rememberHotAccount(address, slot.value_ptr);
            return true;
        }
        self.notePrecompileAccount(address);
        self.recordAccountUndo(.base, address, .absent);
        var acc = Account.zero();
        acc.balance = delta;
        slot.value_ptr.* = acc;
        self.rememberHotAccount(address, slot.value_ptr);
        return true;
    }

    /// Debit `debit` wei from `address` and set its nonce to `next_nonce` in place
    /// without re-normalizing code/delegation or touching `hot_code`.
    pub fn debit_and_bump_nonce(self: *Database, address: [20]u8, debit: u256, next_nonce: u64) Error!void {
        errdefer self.noteAllocationFailure();
        if (self.overlay_active) {
            var acc = (try self.get_account(address)) orelse Account.zero();
            acc.balance -|= debit;
            acc.nonce = next_nonce;
            self.notePrecompileAccount(address);
            return self.writeOverlayAccount(address, acc);
        }
        try self.reserveUndo(.account);
        if (self.lookupHotAccountPtr(address)) |ptr| {
            self.recordAccountUndo(.base, address, .{ .present = ptr.* });
            ptr.balance -|= debit;
            ptr.nonce = next_nonce;
            return;
        }
        const cap = self.accounts.capacity();
        const slot = try self.accounts.getOrPut(address);
        if (self.accounts.capacity() != cap) self.bumpAccountsEpoch();
        if (slot.found_existing) {
            self.recordAccountUndo(.base, address, .{ .present = slot.value_ptr.* });
            slot.value_ptr.balance -|= debit;
            slot.value_ptr.nonce = next_nonce;
            self.rememberHotAccount(address, slot.value_ptr);
            return;
        }
        self.notePrecompileAccount(address);
        self.recordAccountUndo(.base, address, .absent);
        var acc = Account.zero();
        acc.nonce = next_nonce;
        slot.value_ptr.* = acc;
        self.rememberHotAccount(address, slot.value_ptr);
    }

    /// Single-pass atomic state update for a plain 21,000-gas EOA-to-EOA transfer
    /// with EIP-161 active, no open snapshots, and no active overlay.
    /// Returns `false` (leaving state completely untouched) if `to` has code/delegation
    /// or any recipient/coinbase balance addition would overflow u256.
    pub fn apply_plain_eoa_tx(
        self: *Database,
        from: [20]u8,
        to: [20]u8,
        coinbase: [20]u8,
        gas_plus_blob_fee: u256,
        value: u256,
        next_nonce: u64,
        coinbase_fee: u256,
    ) Error!bool {
        errdefer self.noteAllocationFailure();
        if (self.overlay_active or self.snapshots.items.len != 0) return false;
        if (self.cachedCode(to) != null) return false;

        const same_from_to = slot_key.bytesEqual(20, &from, &to);
        const same_from_cb = slot_key.bytesEqual(20, &from, &coinbase);
        const same_to_cb = slot_key.bytesEqual(20, &to, &coinbase);

        var fp_opt = self.lookupHotAccountPtr(from) orelse self.accounts.getPtr(from);
        var tp_opt = if (same_from_to) fp_opt else (self.lookupHotAccountPtr(to) orelse self.accounts.getPtr(to));
        if (tp_opt) |tp| {
            if (tp.has_code()) return false;
        }
        var cp_opt = if (same_from_cb) fp_opt else if (same_to_cb) tp_opt else (self.lookupHotAccountPtr(coinbase) orelse self.accounts.getPtr(coinbase));

        const from_bal = if (fp_opt) |fp| fp.balance else 0;
        const total_debit = gas_plus_blob_fee + (if (same_from_to) @as(u256, 0) else value);
        if (from_bal < total_debit) return false;
        var from_after = from_bal - total_debit;
        if (same_from_cb and coinbase_fee > 0) {
            from_after = std.math.add(u256, from_after, coinbase_fee) catch return false;
        }

        var to_after: u256 = 0;
        const touch_to_write = !same_from_to and (value > 0 or (same_to_cb and coinbase_fee > 0));
        if (touch_to_write) {
            var tb = if (tp_opt) |tp| tp.balance else 0;
            if (value > 0) tb = std.math.add(u256, tb, value) catch return false;
            if (same_to_cb and coinbase_fee > 0) tb = std.math.add(u256, tb, coinbase_fee) catch return false;
            to_after = tb;
        }

        var cb_after: u256 = 0;
        const touch_cb_write = !same_from_cb and !same_to_cb and coinbase_fee > 0;
        if (touch_cb_write) {
            const cbb = if (cp_opt) |cp| cp.balance else 0;
            cb_after = std.math.add(u256, cbb, coinbase_fee) catch return false;
        }
        const delete_to = !same_from_to and !touch_to_write and (tp_opt != null and tp_opt.?.is_empty());
        const delete_cb = !same_from_cb and !same_to_cb and !touch_cb_write and (cp_opt != null and cp_opt.?.is_empty());

        const new_entries: u32 = @as(u32, @intFromBool(fp_opt == null)) +
            @as(u32, @intFromBool(touch_to_write and tp_opt == null)) +
            @as(u32, @intFromBool(touch_cb_write and cp_opt == null));
        if (new_entries > 0) {
            // Only grow when inserting absent accounts; re-fetch interior pointers after potential rehash.
            const cap = self.accounts.capacity();
            try self.accounts.ensureUnusedCapacity(new_entries);
            if (self.accounts.capacity() != cap) self.bumpAccountsEpoch();
            fp_opt = self.accounts.getPtr(from);
            tp_opt = if (same_from_to) fp_opt else self.accounts.getPtr(to);
            cp_opt = if (same_from_cb) fp_opt else if (same_to_cb) tp_opt else self.accounts.getPtr(coinbase);
        }

        // All preconditions & overflow checks passed — mutate in place atomically.
        if (fp_opt) |fp| {
            fp.balance = from_after;
            fp.nonce = next_nonce;
        } else {
            self.notePrecompileAccount(from);
            const fe = self.accounts.getOrPutAssumeCapacity(from);
            var acc = Account.zero();
            acc.balance = from_after;
            acc.nonce = next_nonce;
            fe.value_ptr.* = acc;
        }

        if (touch_to_write) {
            if (tp_opt) |tp| {
                tp.balance = to_after;
            } else {
                self.notePrecompileAccount(to);
                const te = self.accounts.getOrPutAssumeCapacity(to);
                var acc = Account.zero();
                acc.balance = to_after;
                te.value_ptr.* = acc;
            }
        }

        if (touch_cb_write) {
            if (cp_opt) |cp| {
                cp.balance = cb_after;
                self.rememberHotAccount(coinbase, cp);
            } else {
                self.notePrecompileAccount(coinbase);
                const ce = self.accounts.getOrPutAssumeCapacity(coinbase);
                var acc = Account.zero();
                acc.balance = cb_after;
                ce.value_ptr.* = acc;
                self.rememberHotAccount(coinbase, ce.value_ptr);
            }
        }

        if (delete_to) try self.delete_account(to);
        if (delete_cb) try self.delete_account(coinbase);
        return true;
    }

    /// Delete the account and its storage (execution-specs `destroy_account`).
    /// Costs O(slots of the account). Every write is recorded in the undo log, so
    /// an open snapshot restores the account and its storage on revert. Without an
    /// open snapshot, an allocation failure can leave part of the storage cleared.
    pub fn delete_account(self: *Database, address: [20]u8) Error!void {
        errdefer self.noteAllocationFailure();
        self.invalidateHotCode(address);
        try self.clear_account_storage(address);
        if (self.overlay_active) {
            // A tombstone hides the base account for the lifetime of the view.
            return self.writeOverlayAccount(address, null);
        }
        const existing = self.accounts.get(address) orelse return;
        try self.reserveUndo(.account);
        self.recordAccountUndo(.base, address, .{ .present = existing });
        self.bumpAccountsEpoch();
        _ = self.accounts.remove(address);
    }

    /// Check if account exists in the database
    pub fn account_exists(self: *Database, address: [20]u8) bool {
        if (self.overlay_active and self.overlay_dirty.accounts) {
            if (self.getOverlayAccount(address)) |maybe_acc| {
                return maybe_acc != null;
            }
        }
        return self.accounts.contains(address);
    }

    /// Get account balance
    pub fn get_balance(self: *Database, address: [20]u8) Error!u256 {
        const account = (try self.get_account(address)) orelse return 0;
        return account.balance;
    }

    /// Set account balance
    pub fn set_balance(self: *Database, address: [20]u8, balance: u256) Error!void {
        var account = (try self.get_account(address)) orelse Account.zero();
        account.balance = balance;
        try self.set_account(address, account);
    }

    /// Get account nonce
    pub fn get_nonce(self: *Database, address: [20]u8) Error!u64 {
        const account = (try self.get_account(address)) orelse return 0;
        return account.nonce;
    }

    /// Set account nonce
    pub fn set_nonce(self: *Database, address: [20]u8, nonce: u64) Error!void {
        var account = (try self.get_account(address)) orelse Account.zero();
        account.nonce = nonce;
        try self.set_account(address, account);
    }

    /// Get account code hash
    pub fn get_code_hash(self: *Database, address: [20]u8) Error![32]u8 {
        const account = (try self.get_account(address)) orelse return ZERO_CODE_HASH;
        return account.code_hash;
    }

    /// Check if account is empty (zero balance, nonce, and no code)
    pub fn is_empty(self: *Database, address: [20]u8) Error!bool {
        if (try self.get_account(address)) |account| {
            return account.is_empty();
        }
        return true; // Non-existent accounts are considered empty
    }

    // Storage operations

    pub const asset_bit: u256 = 1 << 248;

    inline fn contractKey(self: *const Database, key: u256) u256 {
        return if (self.partition_storage) key & ~asset_bit else key;
    }

    // =========================================================================
    // Persistent & Transient Storage Operations
    // =========================================================================

    /// Get storage value for the given address and key
    pub fn get_storage(self: *Database, address: [20]u8, key: u256) Error!u256 {
        return self.read_storage(address, key);
    }

    /// The value a read sees in a storage slot; zero when the slot was never
    /// written. An in-memory lookup that cannot fail; `get_storage` is the same
    /// read behind the database interface.
    pub fn read_storage(self: *Database, address: [20]u8, key: u256) u256 {
        return self.read_storage_hashed(address, key, slot_hash.hash(address, key));
    }

    pub const StorageReadEntry = struct {
        value: u256,
        /// Non-null when the slot lives in storage (active layer or read-only base layer
        /// under an active overlay), allowing warm SLOAD hits to dereference directly.
        slot_ptr: ?*u256,
        /// True iff `slot_ptr` lives in the active write layer and may be updated in place.
        writable: bool = true,
    };

    /// Read a slot and return its cell pointer; `writable` is true only when the cell
    /// lives in the active write layer (overlay when `overlay_active`, base otherwise).
    pub inline fn read_storage_entry_hashed(self: *Database, address: [20]u8, raw: u256, hint: u64) StorageReadEntry {
        const key = self.contractKey(raw);
        const hash = if (key == raw) hint else slot_hash.hash(address, key);
        const storage_key = StorageKey{ .address = address, .key = key };
        if (self.overlay_active) {
            if (self.overlay_dirty.storage) {
                if (self.overlay_storage.getPtrHashed(storage_key, hash)) |ptr| {
                    return .{ .value = ptr.*, .slot_ptr = ptr, .writable = true };
                }
            }
            if (self.storage.getPtrHashed(storage_key, hash)) |ptr| {
                return .{ .value = ptr.*, .slot_ptr = ptr, .writable = false };
            }
            return .{ .value = 0, .slot_ptr = null, .writable = false };
        }
        if (self.storage.getPtrHashed(storage_key, hash)) |ptr| {
            return .{ .value = ptr.*, .slot_ptr = ptr, .writable = true };
        }
        return .{ .value = 0, .slot_ptr = null, .writable = false };
    }

    /// Update an existing active-layer slot pointer in place when its zero-ness does
    /// not change, recording an undo entry when required without re-probing the slot
    /// map. Returns false to fall back to `set_storage_hashed` (including on OOM).
    pub inline fn try_update_slot_fast(
        self: *Database,
        address: [20]u8,
        key: u256,
        hash: u64,
        slot_ptr: *u256,
        current: u256,
        value: u256,
    ) bool {
        if ((current == 0) != (value == 0)) return false;
        if (self.snapshots.items.len != 0) {
            const ckey = self.contractKey(key);
            const storage_key = StorageKey{ .address = address, .key = ckey };
            const effective_hash = if (ckey == key) hash else slot_hash.hash(address, ckey);
            const layer: Layer = if (self.overlay_active) .overlay else .base;
            const min_len = self.snapshots.items[self.snapshots.items.len - 1].undo_len;
            if (!self.undo_log.isTopLiveSlot(min_len, .storage, layer, storage_key)) {
                self.undo_log.reserve(self.allocator, .storage) catch return false;
                self.undo_log.pushSlotHashed(.storage, layer, storage_key, effective_hash, current);
            }
        }
        slot_ptr.* = value;
        return true;
    }

    /// `read_storage` for a caller that already has the slot's `slot_hash`.
    pub fn read_storage_hashed(self: *Database, address: [20]u8, raw: u256, hint: u64) u256 {
        const key = self.contractKey(raw);
        const hash = if (key == raw) hint else slot_hash.hash(address, key);
        const storage_key = StorageKey{ .address = address, .key = key };
        if (self.overlay_active and self.overlay_dirty.storage) {
            if (self.overlay_storage.getPtrHashed(storage_key, hash)) |ptr| return ptr.*;
        }
        if (self.storage.getPtrHashed(storage_key, hash)) |ptr| return ptr.*;
        return 0;
    }

    /// Set storage value for the given address and key
    pub fn set_storage(self: *Database, address: [20]u8, key: u256, value: u256) Error!void {
        return self.set_storage_hashed(address, key, slot_hash.hash(address, key), value);
    }

    /// `set_storage` for a caller that already has the slot's `slot_hash`.
    pub fn set_storage_hashed(self: *Database, address: [20]u8, raw: u256, hint: u64, value: u256) Error!void {
        const key = self.contractKey(raw);
        const hash = if (key == raw) hint else slot_hash.hash(address, key);
        errdefer self.noteAllocationFailure();
        const storage_key = StorageKey{ .address = address, .key = key };
        if (self.overlay_active) {
            return self.writeSlot(&self.overlay_storage, .overlay, storage_key, hash, value);
        }
        try self.writeSlot(&self.storage, .base, storage_key, hash, value);
    }

    /// Like `set_storage_hashed`, but returns the live `*u256` slot pointer and
    /// only bumps `storage_epoch` when the underlying map reallocates.
    pub fn set_storage_hashed_ptr(
        self: *Database,
        address: [20]u8,
        raw: u256,
        hint: u64,
        value: u256,
    ) Error!*u256 {
        return self.setStorageHashedPtrInner(address, raw, hint, value, false);
    }

    /// Like `set_storage_hashed_ptr` when `read_storage_entry_hashed` just observed
    /// `writable == false` (the key is absent in the active write layer: `overlay_storage`
    /// when `overlay_active`, or base `storage` otherwise).
    pub fn set_absent_storage_hashed_ptr(
        self: *Database,
        address: [20]u8,
        raw: u256,
        hint: u64,
        value: u256,
    ) Error!*u256 {
        return self.setStorageHashedPtrInner(address, raw, hint, value, true);
    }

    inline fn setStorageHashedPtrInner(
        self: *Database,
        address: [20]u8,
        raw: u256,
        hint: u64,
        value: u256,
        known_absent: bool,
    ) Error!*u256 {
        const key = self.contractKey(raw);
        const hash = if (key == raw) hint else slot_hash.hash(address, key);
        errdefer self.noteAllocationFailure();
        const storage_key = StorageKey{ .address = address, .key = key };
        if (self.overlay_active) {
            return self.writeSlotPtr(&self.overlay_storage, .overlay, storage_key, hash, value, known_absent);
        }
        return self.writeSlotPtr(&self.storage, .base, storage_key, hash, value, known_absent);
    }

    /// Set every storage slot of `address` to zero in the state a read sees.
    /// Costs O(slots of the account). In an ephemeral view the zeros land in the
    /// overlay and hide the base slots; base storage is not written. Every write
    /// is recorded in the undo log.
    pub fn clear_account_storage(self: *Database, address: [20]u8) Error!void {
        errdefer self.noteAllocationFailure();
        if (!self.overlay_active) return self.zeroSlots(&self.storage, .base, address);
        try self.zeroSlots(&self.overlay_storage, .overlay, address);
        // Hide every non-zero base slot the overlay does not already cover. The
        // writes change only the overlay, so the base key slice stays valid.
        if (self.storage.nonZeroCount(address) == 0) return;
        var it = self.storage.accountIterator(address);
        while (it.next()) |slot| {
            if (slot.value == 0) continue;
            const storage_key = StorageKey{ .address = address, .key = slot.key };
            const hash = storage_key.hash();
            if (self.overlay_storage.getHashed(storage_key, hash) != null) continue;
            try self.writeSlot(&self.overlay_storage, .overlay, storage_key, hash, 0);
        }
    }

    /// Write zero over every non-zero slot `store` holds for `address`.
    ///
    /// The key slice is fetched once. Each write overwrites a key the store
    /// already holds, which changes neither the key list nor its memory
    /// (`SlotStore.keysOf`), so the slice stays valid for the whole loop. An
    /// address without non-zero slots costs one index lookup.
    fn zeroSlots(self: *Database, store: *SlotStore, layer: Layer, address: [20]u8) Error!void {
        if (store.nonZeroCount(address) == 0) return;
        var it = store.accountIterator(address);
        while (it.next()) |slot| {
            if (slot.value == 0) continue;
            const storage_key = StorageKey{ .address = address, .key = slot.key };
            try self.writeSlot(store, layer, storage_key, storage_key.hash(), 0);
        }
    }

    /// True when `address` has any non-zero storage slot in the visible state,
    /// without re-reading the account record (caller already checked `storage_root`).
    pub fn has_storage_slots_only(self: *Database, address: [20]u8) bool {
        const base_count = self.storage.nonZeroCount(address);
        if (!self.overlay_active or !self.overlay_dirty.storage) return base_count != 0;
        if (self.overlay_storage.nonZeroCount(address) != 0) return true;
        if (base_count == 0) return false;
        var it = self.storage.accountIterator(address);
        while (it.next()) |slot| {
            if (slot.value == 0) continue;
            if (self.overlay_storage.get(.{ .address = address, .key = slot.key }) == null) return true;
        }
        return false;
    }

    /// True when `address` holds storage: a non-empty storage root, or at least one
    /// non-zero slot in the state a read would see (EIP-7610 collision check).
    pub fn has_storage(self: *Database, address: [20]u8) Error!bool {
        if (try self.get_account(address)) |account| {
            if (!std.mem.eql(u8, &account.storage_root, &ZERO_CODE_HASH) and
                !std.mem.eql(u8, &account.storage_root, &EMPTY_STORAGE_ROOT))
            {
                return true;
            }
        }
        return self.has_storage_slots_only(address);
    }

    // Transient storage operations

    /// Get transient storage value for the given address and key (EIP-1153).
    /// Inline fast path avoids register spills from `preserve_none` opcode handlers.
    pub inline fn get_transient_storage(self: *Database, address: [20]u8, key: u256) Error!u256 {
        if (!self.overlay_active and !self.transient_dirty) return 0;
        const idx = transientCacheIndex(address, key);
        const entry = &self.transient_cache[idx];
        if (entry.epoch == self.transient_epoch and
            entry.keyU256() == key and slot_key.bytesEqual(20, &entry.address, &address))
        {
            @branchHint(.likely);
            return if (entry.valuePtr()) |p| p.* else 0;
        }
        return self.getTransientSlow(address, key, entry);
    }

    noinline fn getTransientSlow(self: *Database, address: [20]u8, key: u256, entry: *TransientCacheEntry) u256 {
        const storage_key = StorageKey{ .address = address, .key = key };
        const tag = transientTag(address, key);
        if (self.overlay_active) {
            if (self.overlay_dirty.transient) {
                if (!self.overlay_transient_spilled) {
                    if (self.overlay_transient_inline.find(self.overlay_transient_inline_len, tag, address, key)) |i| {
                        entry.* = TransientCacheEntry.make(
                            self.transient_epoch,
                            self.overlay_transient_inline.undo_epochs[i],
                            key,
                            address,
                            true,
                            &self.overlay_transient_inline.values[i],
                        );
                        return self.overlay_transient_inline.values[i];
                    }
                } else if (self.overlay_transient.getPtr(storage_key)) |slot_ptr| {
                    entry.* = TransientCacheEntry.make(
                        self.transient_epoch,
                        slot_ptr.undo_epoch,
                        key,
                        address,
                        true,
                        &slot_ptr.value,
                    );
                    return slot_ptr.value;
                }
            }
            if (self.overlay_dirty.transient_cleared or !self.transient_dirty) {
                entry.* = TransientCacheEntry.make(self.transient_epoch, 0, key, address, true, null);
                return 0;
            }
            if (!self.transient_spilled) {
                if (self.transient_inline.find(self.transient_inline_len, tag, address, key)) |i| {
                    return self.transient_inline.values[i];
                }
                entry.* = TransientCacheEntry.make(self.transient_epoch, 0, key, address, true, null);
                return 0;
            }
            if (self.transient_storage.get(storage_key)) |slot| return slot.value;
            entry.* = TransientCacheEntry.make(self.transient_epoch, 0, key, address, true, null);
            return 0;
        }
        if (!self.transient_spilled) {
            if (self.transient_inline.find(self.transient_inline_len, tag, address, key)) |i| {
                entry.* = TransientCacheEntry.make(
                    self.transient_epoch,
                    self.transient_inline.undo_epochs[i],
                    key,
                    address,
                    false,
                    &self.transient_inline.values[i],
                );
                return self.transient_inline.values[i];
            }
            entry.* = TransientCacheEntry.make(self.transient_epoch, 0, key, address, false, null);
            return 0;
        }
        if (self.transient_storage.getPtr(storage_key)) |slot_ptr| {
            entry.* = TransientCacheEntry.make(
                self.transient_epoch,
                slot_ptr.undo_epoch,
                key,
                address,
                false,
                &slot_ptr.value,
            );
            return slot_ptr.value;
        }
        entry.* = TransientCacheEntry.make(self.transient_epoch, 0, key, address, false, null);
        return 0;
    }

    /// Set transient storage value for the given address and key (EIP-1153).
    /// Inline fast path avoids register spills from `preserve_none` opcode handlers.
    pub inline fn set_transient_storage(self: *Database, address: [20]u8, key: u256, value: u256) Error!void {
        const idx = transientCacheIndex(address, key);
        const entry = &self.transient_cache[idx];
        if (entry.epoch == self.transient_epoch and
            entry.keyU256() == key and slot_key.bytesEqual(20, &entry.address, &address))
        {
            if (entry.valuePtr()) |ptr| {
                if (!self.recording() or entry.undo_snap_ver == self.snapshot_epoch) {
                    @branchHint(.likely);
                    ptr.* = value;
                    return;
                }
                if (ptr.* == value) return;
            }
        }
        return self.setTransientSlow(address, key, value, entry);
    }

    noinline fn setTransientSlow(
        self: *Database,
        address: [20]u8,
        key: u256,
        value: u256,
        entry: *TransientCacheEntry,
    ) Error!void {
        errdefer self.noteAllocationFailure();
        if (self.overlay_active) {
            if (!self.overlay_transient_spilled) {
                if (try self.writeTransientInline(.overlay, address, key, value, entry)) return;
                try self.spillOverlayTransientInline();
            }
        } else if (!self.transient_spilled) {
            if (try self.writeTransientInline(.base, address, key, value, entry)) return;
            try self.spillTransientInline();
        }
        const storage_key = StorageKey{ .address = address, .key = key };
        const res = if (self.overlay_active)
            try self.writeTransientSlot(&self.overlay_transient, .overlay, storage_key, value)
        else
            try self.writeTransientSlot(&self.transient_storage, .base, storage_key, value);
        if (res) |r| {
            entry.* = TransientCacheEntry.make(
                self.transient_epoch,
                r.undo_epoch,
                key,
                address,
                self.overlay_active,
                r.ptr,
            );
        }
    }

    /// Write into the 8-slot inline SoA transient store for `layer` with per-slot `undo_epoch`
    /// deduplication. Returns false only when all 8 slots are occupied by other keys.
    fn writeTransientInline(
        self: *Database,
        comptime layer: Layer,
        address: [20]u8,
        key: u256,
        value: u256,
        entry: *TransientCacheEntry,
    ) Error!bool {
        const store = if (layer == .overlay) &self.overlay_transient_inline else &self.transient_inline;
        const len_ptr = if (layer == .overlay) &self.overlay_transient_inline_len else &self.transient_inline_len;
        const len: usize = len_ptr.*;
        const tag = transientTag(address, key);
        if (store.find(len, tag, address, key)) |i| {
            if (store.values[i] != value) {
                if (self.recording() and store.undo_epochs[i] != self.snapshot_epoch) {
                    try self.undo_log.reserve(self.allocator, .transient);
                    self.undo_log.pushSlot(.transient, layer, .{ .address = address, .key = key }, store.values[i]);
                    store.undo_epochs[i] = self.snapshot_epoch;
                }
                store.values[i] = value;
                if (layer == .overlay) self.overlay_dirty.transient = true else self.transient_dirty = true;
            }
            entry.* = TransientCacheEntry.make(
                self.transient_epoch,
                store.undo_epochs[i],
                key,
                address,
                layer == .overlay,
                &store.values[i],
            );
            return true;
        }
        if (value == 0 and (layer == .base or self.overlay_dirty.transient_cleared or !self.transient_dirty)) {
            return true;
        }
        if (len >= store.tags.len) return false;
        try self.reserveUndo(.transient);
        const snap = if (self.recording()) self.snapshot_epoch else 0;
        store.tags[len] = tag;
        store.keys[len] = key;
        store.values[len] = value;
        store.undo_epochs[len] = snap;
        store.addresses[len] = address;
        len_ptr.* = @intCast(len + 1);
        if (layer == .overlay) self.overlay_dirty.transient = true else self.transient_dirty = true;
        self.recordSlotUndo(.transient, layer, .{ .address = address, .key = key }, null);
        entry.* = TransientCacheEntry.make(
            self.transient_epoch,
            snap,
            key,
            address,
            layer == .overlay,
            &store.values[len],
        );
        return true;
    }

    /// Number of stored base transient slots (inline or spilled).
    pub fn transientCount(self: *const Database) usize {
        return if (self.transient_spilled) self.transient_storage.count() else self.transient_inline_len;
    }

    /// Direct lookup of a stored base transient slot (returns null if absent).
    pub fn findBaseTransientSlot(self: *const Database, key: StorageKey) ?u256 {
        if (self.transient_spilled) {
            return if (self.transient_storage.get(key)) |slot| slot.value else null;
        }
        const tag = transientTag(key.address, key.key);
        if (self.transient_inline.find(self.transient_inline_len, tag, key.address, key.key)) |i| {
            return self.transient_inline.values[i];
        }
        return null;
    }

    /// True when both databases hold identical base transient slot maps.
    pub fn transientEquals(self: *const Database, other: *const Database) bool {
        if (self.transientCount() != other.transientCount()) return false;
        if (self.transient_spilled) {
            var it = self.transient_storage.iterator();
            while (it.next()) |e| {
                if ((other.findBaseTransientSlot(e.key_ptr.*) orelse return false) != e.value_ptr.value) return false;
            }
            return true;
        }
        for (0..self.transient_inline_len) |i| {
            const k = StorageKey{ .address = self.transient_inline.addresses[i], .key = self.transient_inline.keys[i] };
            if ((other.findBaseTransientSlot(k) orelse return false) != self.transient_inline.values[i]) return false;
        }
        return true;
    }

    // =========================================================================
    // Contract Code Storage
    // =========================================================================

    /// Get contract code by hash
    pub fn get_code(self: *Database, code_hash: [32]u8) Error![]const u8 {
        if (self.overlay_active and self.overlay_dirty.code) {
            if (self.overlay_code.get(code_hash)) |buf| return buf;
        }
        const code = self.code_storage.get(code_hash) orelse {
            return Error.CodeNotFound;
        };
        return code;
    }

    /// Get contract code by address. An EIP-7702 delegation is followed exactly once:
    /// a delegate that is itself delegated contributes its own stored code (empty), so a
    /// delegation loop such as an EOA delegating to itself cannot recurse.
    pub fn get_code_by_address(self: *Database, address: [20]u8) Error![]const u8 {
        if (try self.get_account(address)) |account| {
            if (account.get_effective_code_address()) |delegated_addr| {
                return self.get_stored_code_by_address(delegated_addr.bytes);
            }
            return self.get_stored_code_by_address(address);
        }
        return Error.AccountNotFound;
    }

    /// Code stored under `address`'s code hash, ignoring EIP-7702 delegation. An
    /// account without code, or one that does not exist, has empty code.
    fn get_stored_code_by_address(self: *Database, address: [20]u8) Error![]const u8 {
        if (try self.get_account(address)) |account| {
            // Check if this is an EOA (all-zero code_hash or EMPTY_CODE_HASH)
            // EOAs don't have code stored, return empty code
            if (!Account.is_code_hash_present(account.code_hash)) {
                return &.{};
            }

            return self.get_code(account.code_hash);
        }
        return &.{};
    }

    /// Register an immutable, caller-owned bytecode slice that already carries
    /// `code_pad_len` trailing zero bytes and outlives `self`. Refused while an
    /// overlay or snapshot is open so neither rollback nor `code_pool.deinit`
    /// can ever free the borrowed slice.
    pub fn set_code_borrowed_hashed(self: *Database, hash: [32]u8, code: [:0]const u8) Error!void {
        if (self.overlay_active or self.recording()) return Error.WriteProtection;
        errdefer self.noteAllocationFailure();
        if (delegationTarget(code)) |target| try self.delegation_targets.put(hash, target);
        if (self.code_storage.contains(hash)) return;
        try self.code_storage.put(hash, code);
    }

    /// Hash and register an immutable, caller-owned padded bytecode slice.
    pub fn set_code_borrowed(self: *Database, code: [:0]const u8) Error![32]u8 {
        var hash: [32]u8 = undefined;
        keccak_fast.keccak256Bytes(code, &hash);
        try self.set_code_borrowed_hashed(hash, code);
        return hash;
    }

    /// Store contract code and return its hash. Designator code (EIP-7702) is also
    /// registered, so `set_account` stores an account that names it as a delegated EOA.
    pub fn set_code(self: *Database, code: []const u8) Error![32]u8 {
        return (try self.set_code_and_slice(code)).hash;
    }

    /// Store contract code and return both its hash and owned stored slice.
    pub fn set_code_and_slice(self: *Database, code: []const u8) Error!struct { hash: [32]u8, bytes: []const u8 } {
        var hash: [32]u8 = undefined;
        keccak_fast.keccak256Bytes(code, &hash);
        const bytes = try self.set_code_hashed_slice(hash, code);
        return .{ .hash = hash, .bytes = bytes };
    }

    /// Store contract code under a caller-verified `hash == keccak256(code)` and return the stored slice.
    pub fn set_code_hashed_slice(self: *Database, hash: [32]u8, code: []const u8) Error![]const u8 {
        errdefer self.noteAllocationFailure();

        if (!self.overlay_active) {
            if (delegationTarget(code)) |target| try self.delegation_targets.put(hash, target);
        }

        // Code is content-addressed: a hash any visible layer holds needs no new copy.
        if (self.overlay_active) {
            if (self.overlay_code.get(hash)) |existing| return existing;
        }
        if (self.code_storage.get(hash)) |existing| return existing;

        try self.reserveUndo(.code);

        // Copy the code with its zero pad, which Tier 0 reads past the last opcode.
        const code_alloc = if (self.overlay_active) self.allocator else self.code_pool.allocator();
        const code_copy = code_pad.alloc(code_alloc, code) catch return Error.OutOfMemory;
        errdefer code_pad.free(code_alloc, code_copy);

        if (self.overlay_active) {
            self.overlay_dirty.code = true;
            try self.overlay_code.put(hash, code_copy);
            self.recordCodeUndo(.overlay, hash);
        } else {
            try self.code_storage.put(hash, code_copy);
            self.recordCodeUndo(.base, hash);
        }
        return code_copy;
    }

    // State root operations

    /// Get current state root hash by building a trie from all accounts
    pub fn get_state_root(self: *Database) Error![32]u8 {
        return @import("state_root.zig").stateRoot(self.allocator, self);
    }

    /// Commit pending changes and return new state root
    pub fn commit_changes(self: *Database) Error![32]u8 {
        return self.get_state_root();
    }

    /// Clear transient storage (called at transaction end per EIP-1153).
    /// Uses clearRetainingCapacity to avoid memory churn between transactions.
    /// A layer that no TSTORE has written since its last clear is skipped in
    /// O(1): it holds nothing and no undo entry points into it.
    pub inline fn clear_transient_storage(self: *Database) void {
        const base_dirty = self.transient_dirty or self.transient_inline_len != 0 or self.transient_storage.count() != 0;
        const dirty = if (self.overlay_active)
            self.overlay_dirty.transient or self.overlay_transient_inline_len != 0 or self.overlay_transient.count() != 0 or
                (!self.overlay_dirty.transient_cleared and base_dirty)
        else
            base_dirty;
        if (!dirty) return;
        self.clearTransientStorageSlow();
    }

    noinline fn clearTransientStorageSlow(self: *Database) void {
        self.bumpTransientEpoch();
        const layer: Layer = if (self.overlay_active) .overlay else .base;
        // Undo entries for cleared slots must not bring the values back. Entries
        // older than the innermost nested view belong to the enclosing view, whose
        // transient slots that view's discard restores, so they are kept.
        if (self.undo_log.tags.items.len != 0) {
            self.undo_log.discardTransient(layer, self.transientClearStart(layer));
        }
        switch (layer) {
            .base => {
                if (self.transient_spilled) {
                    self.transient_storage.clearRetainingCapacity();
                    self.transient_spilled = false;
                }
                self.transient_inline_len = 0;
                self.transient_dirty = false;
            },
            .overlay => {
                if (self.overlay_transient_spilled or self.overlay_transient.count() != 0) {
                    self.overlay_transient.clearRetainingCapacity();
                    self.overlay_transient_spilled = false;
                }
                self.overlay_transient_inline_len = 0;
                self.overlay_dirty.transient = false;
                self.overlay_dirty.transient_cleared = true;
            },
        }
    }

    /// First undo-log index a transient clear of `layer` may erase.
    fn transientClearStart(self: *const Database, layer: Layer) usize {
        if (layer != .overlay or self.nested_views.items.len == 0) return 0;
        const depth = self.nested_views.items[self.nested_views.items.len - 1].snapshot_depth;
        if (depth >= self.snapshots.items.len) return 0;
        return self.snapshots.items[depth].undo_len;
    }

    // Snapshot operations

    /// Create a state snapshot and return its ID. O(1): the snapshot is the current
    /// length of the undo log.
    pub inline fn create_snapshot(self: *Database) Error!u64 {
        const prev_epoch = self.snapshot_epoch;
        self.bumpSnapshotEpoch();
        const snapshot_id = self.next_snapshot_id;
        const len = self.snapshots.items.len;
        if (len < self.snapshots.capacity) {
            self.snapshots.items.len = len + 1;
            self.snapshots.items[len] = .{ .id = snapshot_id, .undo_len = self.undo_log.len(), .prev_epoch = prev_epoch };
            self.next_snapshot_id = snapshot_id + 1;
            return snapshot_id;
        }
        return self.createSnapshotSlow(prev_epoch);
    }

    noinline fn createSnapshotSlow(self: *Database, prev_epoch: u64) Error!u64 {
        errdefer self.noteAllocationFailure();
        const snapshot_id = self.next_snapshot_id;
        try self.snapshots.append(self.allocator, .{ .id = snapshot_id, .undo_len = self.undo_log.len(), .prev_epoch = prev_epoch });
        self.next_snapshot_id += 1;
        return snapshot_id;
    }

    /// Position of the open snapshot with `snapshot_id`. The newest snapshot is the
    /// usual target, so the search starts there.
    fn snapshotIndex(self: *const Database, snapshot_id: u64) ?usize {
        var index = self.snapshots.items.len;
        while (index > 0) {
            index -= 1;
            if (self.snapshots.items[index].id == snapshot_id) return index;
        }
        return null;
    }

    // =========================================================================
    // Snapshots, EIP-7702 Delegations & Transactions
    // =========================================================================

    /// Number of open snapshots.
    pub fn snapshot_depth(self: *const Database) usize {
        return self.snapshots.items.len;
    }

    /// Revert and close every snapshot above `depth`, newest first. Does nothing when
    /// no more than `depth` snapshots are open. Never allocates and cannot fail.
    pub fn revert_to_depth(self: *Database, depth: usize) void {
        if (self.snapshots.items.len <= depth) return;
        const undo_len = self.snapshots.items[depth].undo_len;
        if (self.undo_log.len() > undo_len) {
            self.bumpSnapshotEpoch();
            while (self.undo_log.len() > undo_len) {
                if (self.undo_log.pop()) |record| self.applyUndo(record);
            }
        }
        self.snapshots.shrinkRetainingCapacity(depth);
    }

    /// Commit and close every snapshot above `depth`: their writes stay, recorded
    /// for the snapshots still open. Does nothing when no more than `depth`
    /// snapshots are open. Never allocates and cannot fail.
    pub inline fn commit_to_depth(self: *Database, depth: usize) void {
        if (self.snapshots.items.len <= depth) return;
        const snap = self.snapshots.items[depth];
        if (depth > 0 and self.undo_log.len() == snap.undo_len) {
            // Zero net state mutations in the committed child subtree: restore
            // parent's ABA-free epoch so parent warm_slots stay in-place valid.
            self.snapshot_epoch = snap.prev_epoch;
        }
        self.snapshots.shrinkRetainingCapacity(depth);
        if (depth == 0 and self.undo_log.len() != 0) self.undo_log.clear();
    }

    /// Revert state to the given snapshot and close it together with every snapshot
    /// created after it. The only error is an unknown snapshot ID; the rollback
    /// itself never allocates and cannot fail.
    pub fn revert_to_snapshot(self: *Database, snapshot_id: u64) Error!void {
        const index = self.snapshotIndex(snapshot_id) orelse return Error.SnapshotNotFound;
        self.revert_to_depth(index);
    }

    /// Commit a snapshot (discard it without reverting). Its writes stay recorded for
    /// the snapshots that are still open; the undo log empties with the last one.
    pub fn commit_snapshot(self: *Database, snapshot_id: u64) Error!void {
        self.bumpSnapshotEpoch();
        const index = self.snapshotIndex(snapshot_id) orelse return Error.SnapshotNotFound;
        _ = self.snapshots.orderedRemove(index);
        if (self.snapshots.items.len == 0 and self.undo_log.len() != 0) self.undo_log.clear();
    }

    // EIP-7702 Delegation operations

    /// Set delegation for an EOA to execute another address's code
    pub fn set_delegation(self: *Database, eoa_address: [20]u8, delegated_address: [20]u8) Error!void {

        // Get or create the EOA account
        var account = (try self.get_account(eoa_address)) orelse Account.zero();

        // Only EOAs can have delegations (no existing code)
        if (Account.is_code_hash_present(account.code_hash)) {
            log.debug("set_delegation: Address {x} is a contract, cannot set delegation", .{eoa_address});
            return Error.InvalidAddress;
        }

        // Convert to Address type for the delegation
        const delegate_addr = primitives.Address.Address{ .bytes = delegated_address };

        account.set_delegation(delegate_addr);
        try self.set_account(eoa_address, account);

        log.debug("set_delegation: Set delegation for EOA {x} to {x}", .{ eoa_address, delegated_address });
    }

    /// Clear delegation for an EOA
    pub fn clear_delegation(self: *Database, eoa_address: [20]u8) Error!void {
        if (try self.get_account(eoa_address)) |account| {
            var mutable_account = account;
            mutable_account.clear_delegation();
            try self.set_account(eoa_address, mutable_account);
            log.debug("clear_delegation: Cleared delegation for EOA {x}", .{eoa_address});
        }
    }

    /// Check if an address has a delegation
    pub fn has_delegation(self: *Database, address: [20]u8) Error!bool {
        if (try self.get_account(address)) |account| {
            return account.has_delegation();
        }
        return false;
    }

    // Transaction operations

    /// Begin a transaction and return its ID. A transaction is a snapshot whose ID
    /// fits `u32`.
    pub fn begin_transaction(self: *Database) Error!u32 {
        const id = std.math.cast(u32, self.next_snapshot_id) orelse return Error.InvalidSnapshot;
        _ = try self.create_snapshot();
        return id;
    }

    /// Commit a transaction: keep its writes. An enclosing snapshot can still undo them.
    pub fn commit_transaction(self: *Database, id: u32) Error!void {
        try self.commit_snapshot(id);
    }

    /// Roll back a transaction: undo its writes. Never allocates.
    pub fn rollback_transaction(self: *Database, id: u32) Error!void {
        try self.revert_to_snapshot(id);
    }
};

// Compile-time validation helper
/// Validates that a type can be used as a database implementation
///
/// This function checks that all required interface methods are present at compile time.
/// Use this to ensure your custom database implementation is complete.
pub fn validate_database_implementation(comptime T: type) void {
    // Account operations
    if (!@hasDecl(T, "get_account")) @compileError("Database implementation missing get_account method");
    if (!@hasDecl(T, "set_account")) @compileError("Database implementation missing set_account method");
    if (!@hasDecl(T, "delete_account")) @compileError("Database implementation missing delete_account method");
    if (!@hasDecl(T, "account_exists")) @compileError("Database implementation missing account_exists method");

    // Balance and nonce operations
    if (!@hasDecl(T, "get_balance")) @compileError("Database implementation missing get_balance method");
    if (!@hasDecl(T, "set_balance")) @compileError("Database implementation missing set_balance method");
    if (!@hasDecl(T, "get_nonce")) @compileError("Database implementation missing get_nonce method");
    if (!@hasDecl(T, "set_nonce")) @compileError("Database implementation missing set_nonce method");

    // Code operations
    if (!@hasDecl(T, "get_code")) @compileError("Database implementation missing get_code method");
    if (!@hasDecl(T, "get_code_by_address")) {
        @compileError("Database implementation missing get_code_by_address method");
    }
    if (!@hasDecl(T, "set_code")) @compileError("Database implementation missing set_code method");
    if (!@hasDecl(T, "get_code_hash")) @compileError("Database implementation missing get_code_hash method");

    // Storage operations
    if (!@hasDecl(T, "get_storage")) @compileError("Database implementation missing get_storage method");
    if (!@hasDecl(T, "set_storage")) @compileError("Database implementation missing set_storage method");
    if (!@hasDecl(T, "get_transient_storage")) {
        @compileError("Database implementation missing get_transient_storage method");
    }
    if (!@hasDecl(T, "set_transient_storage")) {
        @compileError("Database implementation missing set_transient_storage method");
    }

    // State operations
    if (!@hasDecl(T, "get_state_root")) @compileError("Database implementation missing get_state_root method");
    if (!@hasDecl(T, "commit_changes")) @compileError("Database implementation missing commit_changes method");
    if (!@hasDecl(T, "is_empty")) @compileError("Database implementation missing is_empty method");

    // Snapshot operations
    if (!@hasDecl(T, "create_snapshot")) @compileError("Database implementation missing create_snapshot method");
    if (!@hasDecl(T, "revert_to_snapshot")) @compileError("Database implementation missing revert_to_snapshot method");
    if (!@hasDecl(T, "commit_snapshot")) @compileError("Database implementation missing commit_snapshot method");

    // Transaction operations
    if (!@hasDecl(T, "begin_transaction")) @compileError("Database implementation missing begin_transaction method");
    if (!@hasDecl(T, "commit_transaction")) @compileError("Database implementation missing commit_transaction method");
    if (!@hasDecl(T, "rollback_transaction")) {
        @compileError("Database implementation missing rollback_transaction method");
    }

    // Cleanup
    if (!@hasDecl(T, "deinit")) @compileError("Database implementation missing deinit method");
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "Database operations work correctly" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const test_address = [_]u8{0x12} ++ @as([19]u8, @splat(0));

    // Test account operations
    try testing.expect(!db.account_exists(test_address));
    try testing.expectEqual(@as(?Account, null), try db.get_account(test_address));

    var test_account = Account{
        .balance = 1000,
        .nonce = 5,
        .code_hash = @as([32]u8, @splat(0xAB)),
        .storage_root = @as([32]u8, @splat(0xCD)),
    };

    try db.set_account(test_address, test_account);
    try testing.expect(db.account_exists(test_address));

    const retrieved_account = (try db.get_account(test_address)).?;
    try testing.expectEqual(test_account.balance, retrieved_account.balance);
    try testing.expectEqual(test_account.nonce, retrieved_account.nonce);
    try testing.expectEqualSlices(u8, &test_account.code_hash, &retrieved_account.code_hash);
    try testing.expectEqualSlices(u8, &test_account.storage_root, &retrieved_account.storage_root);

    try testing.expectEqual(@as(u256, 1000), try db.get_balance(test_address));
}

test "Database storage operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const test_address = [_]u8{0x34} ++ @as([19]u8, @splat(0));
    const storage_key: u256 = 0x123456789ABCDEF;
    const storage_value: u256 = 0xFEDCBA987654321;

    // Initially storage should be zero
    try testing.expectEqual(@as(u256, 0), try db.get_storage(test_address, storage_key));

    // Set storage value
    try db.set_storage(test_address, storage_key, storage_value);
    try testing.expectEqual(storage_value, try db.get_storage(test_address, storage_key));
}

test "Database transient storage operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const test_address = [_]u8{0x56} ++ @as([19]u8, @splat(0));
    const storage_key: u256 = 0x987654321;
    const storage_value: u256 = 0x123456789;

    // Initially transient storage should be zero
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(test_address, storage_key));

    // Set transient storage value
    try db.set_transient_storage(test_address, storage_key, storage_value);
    try testing.expectEqual(storage_value, try db.get_transient_storage(test_address, storage_key));
}

test "Database code operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const test_code = "608060405234801561001057600080fd5b50";
    const test_bytes = try allocator.alloc(u8, test_code.len / 2);
    defer allocator.free(test_bytes);
    _ = try std.fmt.hexToBytes(test_bytes, test_code);

    // Store code and get hash
    const code_hash = try db.set_code(test_bytes);

    // Verify code can be retrieved by hash
    const retrieved_code = try db.get_code(code_hash);
    try testing.expectEqualSlices(u8, test_bytes, retrieved_code);

    // Test with account having this code
    const test_address = [_]u8{0x78} ++ @as([19]u8, @splat(0));
    const account = Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    };

    try db.set_account(test_address, account);

    // Get code by address should work
    const code_by_addr = try db.get_code_by_address(test_address);
    try testing.expectEqualSlices(u8, test_bytes, code_by_addr);
}

test "Database code storage operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const test_address = [_]u8{0x78} ++ @as([19]u8, @splat(0));
    const test_code = [_]u8{ 0x60, 0x80, 0x60, 0x40, 0x52 }; // Simple bytecode

    // Test code storage
    const code_hash = try db.set_code(&test_code);
    const retrieved_code = try db.get_code(code_hash);
    try testing.expectEqualSlices(u8, &test_code, retrieved_code);

    // Test code by address - should fail for non-existent account
    try testing.expectError(Database.Error.AccountNotFound, db.get_code_by_address(test_address));

    // Create account with code hash
    const test_account = Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(test_address, test_account);

    // Now code by address should work
    const code_by_address = try db.get_code_by_address(test_address);
    try testing.expectEqualSlices(u8, &test_code, code_by_address);
}

test "Database code operations - missing code" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const invalid_hash = @as([32]u8, @splat(0xFF));
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(invalid_hash));

    const test_address = [_]u8{0x99} ++ @as([19]u8, @splat(0));
    try testing.expectError(Database.Error.AccountNotFound, db.get_code_by_address(test_address));
}

test "Database delete account operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const test_address = [_]u8{0x99} ++ @as([19]u8, @splat(0));
    const test_account = Account{
        .balance = 500,
        .nonce = 3,
        .code_hash = @as([32]u8, @splat(0x11)),
        .storage_root = @as([32]u8, @splat(0x22)),
    };

    // Create account
    try db.set_account(test_address, test_account);
    try testing.expect(db.account_exists(test_address));

    // Delete account
    try db.delete_account(test_address);
    try testing.expect(!db.account_exists(test_address));
    try testing.expectEqual(@as(?Account, null), try db.get_account(test_address));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(test_address));
}

test "Database account operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x02} ++ @as([19]u8, @splat(0));

    // Initially no accounts exist
    try testing.expect(!db.account_exists(addr1));
    try testing.expect(!db.account_exists(addr2));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(addr1));

    // Create account
    const account1 = Account{
        .balance = 1000,
        .nonce = 5,
        .code_hash = @as([32]u8, @splat(0xAA)),
        .storage_root = @as([32]u8, @splat(0xBB)),
    };

    try db.set_account(addr1, account1);
    try testing.expect(db.account_exists(addr1));
    try testing.expectEqual(@as(u256, 1000), try db.get_balance(addr1));

    // Delete account
    try db.delete_account(addr1);
    try testing.expect(!db.account_exists(addr1));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(addr1));
}

test "Database snapshot operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x02} ++ @as([19]u8, @splat(0));
    const storage_key: u256 = 42;

    // Initial state
    const account1 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr1, account1);
    try db.set_storage(addr1, storage_key, 999);

    // Create snapshot
    const snapshot_id = try db.create_snapshot();

    // Make changes
    const account2 = Account{
        .balance = 200,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(1)),
        .storage_root = @as([32]u8, @splat(1)),
    };
    try db.set_account(addr1, account2);
    try db.set_account(addr2, account2);
    try db.set_storage(addr1, storage_key, 777);

    // Verify changes are present
    const retrieved = (try db.get_account(addr1)).?;
    try testing.expectEqual(@as(u256, 200), retrieved.balance);
    try testing.expectEqual(@as(u64, 2), retrieved.nonce);
    try testing.expect(db.account_exists(addr2));
    try testing.expectEqual(@as(u256, 777), try db.get_storage(addr1, storage_key));

    // Revert to snapshot
    try db.revert_to_snapshot(snapshot_id);

    // Verify state is reverted
    const reverted = (try db.get_account(addr1)).?;
    try testing.expectEqual(@as(u256, 100), reverted.balance);
    try testing.expectEqual(@as(u64, 1), reverted.nonce);
    try testing.expect(!db.account_exists(addr2));
    try testing.expectEqual(@as(u256, 999), try db.get_storage(addr1, storage_key));
}

test "Database snapshot operations - invalid snapshot" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Try to revert to non-existent snapshot
    try testing.expectError(Database.Error.SnapshotNotFound, db.revert_to_snapshot(999));
    try testing.expectError(Database.Error.SnapshotNotFound, db.commit_snapshot(999));
}

test "Database multiple snapshots" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));

    // Initial state
    const initial_account = Account{
        .balance = 100,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, initial_account);

    // First snapshot
    const snapshot1 = try db.create_snapshot();
    const account1 = Account{
        .balance = 200,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account1);

    // Second snapshot
    const snapshot2 = try db.create_snapshot();
    const account2 = Account{
        .balance = 300,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account2);

    // Verify final state
    try testing.expectEqual(@as(u256, 300), try db.get_balance(addr));

    // Revert to snapshot2
    try db.revert_to_snapshot(snapshot2);
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));

    // Revert to snapshot1
    try db.revert_to_snapshot(snapshot1);
    try testing.expectEqual(@as(u256, 100), try db.get_balance(addr));
}

test "Database commit snapshot" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));

    // Initial state
    const account = Account{
        .balance = 100,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account);

    // Create snapshot and make changes
    const snapshot_id = try db.create_snapshot();
    const new_account = Account{
        .balance = 200,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, new_account);

    // Commit snapshot (discard it)
    try db.commit_snapshot(snapshot_id);

    // Changes should remain
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));

    // Cannot revert to committed snapshot
    try testing.expectError(Database.Error.SnapshotNotFound, db.revert_to_snapshot(snapshot_id));
}

test "Database state root operations - empty state" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Empty state should return known empty trie hash
    const EMPTY_TRIE_ROOT = [_]u8{
        0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
        0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
        0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
        0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
    };

    const root1 = try db.get_state_root();
    try testing.expectEqualSlices(u8, &EMPTY_TRIE_ROOT, &root1);

    // Commit changes (should return same empty trie hash)
    const root2 = try db.commit_changes();
    try testing.expectEqualSlices(u8, &EMPTY_TRIE_ROOT, &root2);
}

test "Database state root operations - single account" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Add one account
    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0xAA)),
        .storage_root = @as([32]u8, @splat(0xBB)),
    };
    try db.set_account(addr, account);

    // State root should be deterministic and non-empty
    const root = try db.get_state_root();
    const EMPTY_TRIE_ROOT = [_]u8{
        0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
        0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
        0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
        0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
    };
    try testing.expect(!std.mem.eql(u8, &root, &EMPTY_TRIE_ROOT));
}

test "Database state root operations - multiple accounts" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Add multiple accounts
    const addr1 = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x02} ++ @as([19]u8, @splat(0));
    const addr3 = [_]u8{0x03} ++ @as([19]u8, @splat(0));

    const account1 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0xAA)),
        .storage_root = @as([32]u8, @splat(0xBB)),
    };
    const account2 = Account{
        .balance = 200,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(0xCC)),
        .storage_root = @as([32]u8, @splat(0xDD)),
    };
    const account3 = Account{
        .balance = 300,
        .nonce = 3,
        .code_hash = @as([32]u8, @splat(0xEE)),
        .storage_root = @as([32]u8, @splat(0xFF)),
    };

    try db.set_account(addr1, account1);
    try db.set_account(addr2, account2);
    try db.set_account(addr3, account3);

    // State root should be deterministic
    const root1 = try db.get_state_root();
    const root2 = try db.get_state_root();
    try testing.expectEqualSlices(u8, &root1, &root2);
}

test "Database state root operations - deterministic" {
    const allocator = testing.allocator;
    var db1 = Database.init(allocator);
    defer db1.deinit();
    var db2 = Database.init(allocator);
    defer db2.deinit();

    // Add same accounts in different order
    const addr1 = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x02} ++ @as([19]u8, @splat(0));
    const account1 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    const account2 = Account{
        .balance = 200,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    // DB1: Insert addr1, then addr2
    try db1.set_account(addr1, account1);
    try db1.set_account(addr2, account2);

    // DB2: Insert addr2, then addr1
    try db2.set_account(addr2, account2);
    try db2.set_account(addr1, account1);

    // State roots should be identical (deterministic)
    const root1 = try db1.get_state_root();
    const root2 = try db2.get_state_root();
    try testing.expectEqualSlices(u8, &root1, &root2);
}

test "Database state root operations - state changes" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const account1 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    // Initial state
    try db.set_account(addr, account1);
    const root1 = try db.get_state_root();

    // Modify account
    const account2 = Account{
        .balance = 200,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account2);
    const root2 = try db.get_state_root();

    // State root should change
    try testing.expect(!std.mem.eql(u8, &root1, &root2));

    // Revert to original account
    try db.set_account(addr, account1);
    const root3 = try db.get_state_root();

    // State root should match original
    try testing.expectEqualSlices(u8, &root1, &root3);
}

test "Database state root - account with storage" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    var account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account);
    const empty_storage = try db.get_state_root();

    // The state root follows the account's slots.
    try db.set_storage(addr, 1, 1);
    const one_slot = try db.get_state_root();
    try testing.expect(!std.mem.eql(u8, &empty_storage, &one_slot));
    try db.set_storage(addr, 1, 2);
    const changed_slot = try db.get_state_root();
    try testing.expect(!std.mem.eql(u8, &one_slot, &changed_slot));

    // A zero slot is not in the storage trie.
    try db.set_storage(addr, 1, 0);
    try testing.expectEqualSlices(u8, &empty_storage, &(try db.get_state_root()));

    // The storage root is computed from the slots; the cached field is ignored.
    account.storage_root = @as([32]u8, @splat(0x22));
    try db.set_account(addr, account);
    try testing.expectEqualSlices(u8, &empty_storage, &(try db.get_state_root()));
}

test "Database state root - balance changes" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));

    // Zero balance
    const account1 = Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account1);
    const root1 = try db.get_state_root();

    // Small balance
    const account2 = Account{
        .balance = 1,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account2);
    const root2 = try db.get_state_root();

    // Large balance
    const account3 = Account{
        .balance = std.math.maxInt(u256),
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account3);
    const root3 = try db.get_state_root();

    // All roots should be different
    try testing.expect(!std.mem.eql(u8, &root1, &root2));
    try testing.expect(!std.mem.eql(u8, &root1, &root3));
    try testing.expect(!std.mem.eql(u8, &root2, &root3));
}

test "Database state root - nonce changes" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));

    // Nonce 0
    const account1 = Account{
        .balance = 100,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account1);
    const root1 = try db.get_state_root();

    // Nonce 1
    const account2 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account2);
    const root2 = try db.get_state_root();

    // Nonce max
    const account3 = Account{
        .balance = 100,
        .nonce = std.math.maxInt(u64),
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account3);
    const root3 = try db.get_state_root();

    // All roots should be different
    try testing.expect(!std.mem.eql(u8, &root1, &root2));
    try testing.expect(!std.mem.eql(u8, &root1, &root3));
    try testing.expect(!std.mem.eql(u8, &root2, &root3));
}

test "Database state root - code hash changes" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));

    // Empty code hash
    const account1 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account1);
    const root1 = try db.get_state_root();

    // Code hash 1
    const account2 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0xAA)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account2);
    const root2 = try db.get_state_root();

    // Code hash 2
    const account3 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0xBB)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account3);
    const root3 = try db.get_state_root();

    // All roots should be different
    try testing.expect(!std.mem.eql(u8, &root1, &root2));
    try testing.expect(!std.mem.eql(u8, &root1, &root3));
    try testing.expect(!std.mem.eql(u8, &root2, &root3));
}

test "Database state root - account deletion" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    // Initial empty state
    const EMPTY_TRIE_ROOT = [_]u8{
        0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
        0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
        0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
        0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
    };
    const empty_root = try db.get_state_root();
    try testing.expectEqualSlices(u8, &EMPTY_TRIE_ROOT, &empty_root);

    // Add account
    try db.set_account(addr, account);
    const root_with_account = try db.get_state_root();
    try testing.expect(!std.mem.eql(u8, &empty_root, &root_with_account));

    // Delete account
    try db.delete_account(addr);
    const root_after_delete = try db.get_state_root();

    // Should return to empty state root
    try testing.expectEqualSlices(u8, &EMPTY_TRIE_ROOT, &root_after_delete);
}

test "Database state root - large number of accounts" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Add 100 accounts
    for (0..100) |i| {
        var addr: [20]u8 = @as([20]u8, @splat(0));
        addr[19] = @intCast(i & 0xFF);
        const account = Account{
            .balance = @intCast(i * 1000),
            .nonce = @intCast(i),
            .code_hash = @as([32]u8, @splat(0)),
            .storage_root = @as([32]u8, @splat(0)),
        };
        try db.set_account(addr, account);
    }

    // Calculate state root
    const root = try db.get_state_root();

    // Should be deterministic
    const root2 = try db.get_state_root();
    try testing.expectEqualSlices(u8, &root, &root2);

    // Should not be empty
    const EMPTY_TRIE_ROOT = [_]u8{
        0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
        0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
        0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
        0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
    };
    try testing.expect(!std.mem.eql(u8, &root, &EMPTY_TRIE_ROOT));
}

test "Database state root - commit_changes" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    try db.set_account(addr, account);

    // commit_changes should return same root as get_state_root
    const root1 = try db.get_state_root();
    const root2 = try db.commit_changes();
    try testing.expectEqualSlices(u8, &root1, &root2);
}

test "Database state root - address collision" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Two accounts with similar addresses
    const addr1 = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x02} ++ @as([19]u8, @splat(0));

    const account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    // Add both accounts
    try db.set_account(addr1, account);
    try db.set_account(addr2, account);

    const root = try db.get_state_root();

    // Remove one account
    try db.delete_account(addr2);
    const root_after = try db.get_state_root();

    // Roots should be different
    try testing.expect(!std.mem.eql(u8, &root, &root_after));
}

test "Database state root - zero values" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x01} ++ @as([19]u8, @splat(0));

    // Account with all zero values
    const account = Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    try db.set_account(addr, account);
    const root = try db.get_state_root();

    // Should still compute a valid root (not empty trie root)
    const EMPTY_TRIE_ROOT = [_]u8{
        0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
        0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
        0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
        0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
    };
    try testing.expect(!std.mem.eql(u8, &root, &EMPTY_TRIE_ROOT));
}

test "Database snapshot operations - detailed" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0xA1} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0xA2} ++ @as([19]u8, @splat(0));

    const account1 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0x11)),
        .storage_root = @as([32]u8, @splat(0x22)),
    };

    // Set initial state
    try db.set_account(addr1, account1);
    try db.set_storage(addr1, 0x123, 0xABC);

    // Create snapshot
    const snapshot_id = try db.create_snapshot();
    try testing.expectEqual(@as(u64, 1), snapshot_id);

    // Modify state after snapshot
    const account2 = Account{
        .balance = 200,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(0x33)),
        .storage_root = @as([32]u8, @splat(0x44)),
    };
    try db.set_account(addr2, account2);
    try db.set_storage(addr1, 0x123, 0xDEF);

    // Verify modified state
    try testing.expect(db.account_exists(addr2));
    try testing.expectEqual(@as(u256, 0xDEF), try db.get_storage(addr1, 0x123));

    // Revert to snapshot
    try db.revert_to_snapshot(snapshot_id);

    // Verify original state restored
    try testing.expect(!db.account_exists(addr2));
    try testing.expectEqual(@as(u256, 0xABC), try db.get_storage(addr1, 0x123));
    const restored_account = (try db.get_account(addr1)).?;
    try testing.expectEqual(account1.balance, restored_account.balance);
}

test "Database commit snapshot operations - detailed" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0xB1} ++ @as([19]u8, @splat(0));
    const account1 = Account{
        .balance = 300,
        .nonce = 5,
        .code_hash = @as([32]u8, @splat(0x55)),
        .storage_root = @as([32]u8, @splat(0x66)),
    };

    try db.set_account(addr1, account1);

    // Create snapshot
    const snapshot_id = try db.create_snapshot();

    // Modify state
    try db.set_storage(addr1, 0x456, 0x789);

    // Commit snapshot (discard without reverting)
    try db.commit_snapshot(snapshot_id);

    // State should remain modified
    try testing.expectEqual(@as(u256, 0x789), try db.get_storage(addr1, 0x456));

    // Cannot revert to committed snapshot
    try testing.expectError(Database.Error.SnapshotNotFound, db.revert_to_snapshot(snapshot_id));
}

test "Database multiple snapshots - detailed" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0xC1} ++ @as([19]u8, @splat(0));

    // Initial state
    try db.set_storage(addr1, 0x100, 0x200);

    // Snapshot 1
    const snap1 = try db.create_snapshot();
    try db.set_storage(addr1, 0x100, 0x300);

    // Snapshot 2
    const snap2 = try db.create_snapshot();
    try db.set_storage(addr1, 0x100, 0x400);

    // Verify final state
    try testing.expectEqual(@as(u256, 0x400), try db.get_storage(addr1, 0x100));

    // Revert to snapshot 2
    try db.revert_to_snapshot(snap2);
    try testing.expectEqual(@as(u256, 0x300), try db.get_storage(addr1, 0x100));

    // Revert to snapshot 1
    try db.revert_to_snapshot(snap1);
    try testing.expectEqual(@as(u256, 0x200), try db.get_storage(addr1, 0x100));

    // Cannot revert to non-existent snapshot
    try testing.expectError(Database.Error.SnapshotNotFound, db.revert_to_snapshot(snap2));
}

test "Database storage key collision handling" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x02} ++ @as([19]u8, @splat(0));
    const key: u256 = 42;

    // Set storage for different addresses with same key
    try db.set_storage(addr1, key, 100);
    try db.set_storage(addr2, key, 200);

    // Should be independent
    try testing.expectEqual(@as(u256, 100), try db.get_storage(addr1, key));
    try testing.expectEqual(@as(u256, 200), try db.get_storage(addr2, key));

    // Same for transient storage
    try db.set_transient_storage(addr1, key, 300);
    try db.set_transient_storage(addr2, key, 400);

    try testing.expectEqual(@as(u256, 300), try db.get_transient_storage(addr1, key));
    try testing.expectEqual(@as(u256, 400), try db.get_transient_storage(addr2, key));
}

test "Database error cases" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const non_existent_hash = @as([32]u8, @splat(0xFF));

    // Code not found error
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(non_existent_hash));

    // Account not found for code by address
    const non_existent_addr = [_]u8{0xEE} ++ @as([19]u8, @splat(0));
    try testing.expectError(Database.Error.AccountNotFound, db.get_code_by_address(non_existent_addr));

    // Snapshot not found
    try testing.expectError(Database.Error.SnapshotNotFound, db.revert_to_snapshot(999));
    try testing.expectError(Database.Error.SnapshotNotFound, db.commit_snapshot(999));
}

test "Database zero address handling" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const zero_address = @as([20]u8, @splat(0));
    const account = Account{
        .balance = 1000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    // Should handle zero address like any other address
    try db.set_account(zero_address, account);
    try testing.expect(db.account_exists(zero_address));
    try testing.expectEqual(@as(u256, 1000), try db.get_balance(zero_address));

    // Storage operations with zero address
    try db.set_storage(zero_address, 0, 42);
    try testing.expectEqual(@as(u256, 42), try db.get_storage(zero_address, 0));
}

test "Database large values" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = @as([20]u8, @splat(0xFF));
    const large_value: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF;
    const large_key: u256 = 0x123456789ABCDEF123456789ABCDEF123456789ABCDEF123456789ABCDEF1234;

    // Test with maximum values
    const account = Account{
        .balance = large_value,
        .nonce = std.math.maxInt(u64),
        .code_hash = @as([32]u8, @splat(0xFF)),
        .storage_root = @as([32]u8, @splat(0xFF)),
    };

    try db.set_account(addr, account);
    try db.set_storage(addr, large_key, large_value);
    try db.set_transient_storage(addr, large_key, large_value);

    // Verify large values are stored correctly
    const retrieved = (try db.get_account(addr)).?;
    try testing.expectEqual(large_value, retrieved.balance);
    try testing.expectEqual(std.math.maxInt(u64), retrieved.nonce);
    try testing.expectEqual(large_value, try db.get_storage(addr, large_key));
    try testing.expectEqual(large_value, try db.get_transient_storage(addr, large_key));
}

test "Database max values" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const max_address = @as([20]u8, @splat(0xFF));
    const max_u256 = std.math.maxInt(u256);
    const max_nonce = std.math.maxInt(u64);

    const max_account = Account{
        .balance = max_u256,
        .nonce = max_nonce,
        .code_hash = @as([32]u8, @splat(0xFF)),
        .storage_root = @as([32]u8, @splat(0xFF)),
    };

    // Test maximum values
    try db.set_account(max_address, max_account);
    try testing.expectEqual(max_u256, try db.get_balance(max_address));

    // Storage with max values
    try db.set_storage(max_address, max_u256, max_u256);
    try testing.expectEqual(max_u256, try db.get_storage(max_address, max_u256));

    // Transient storage with max values
    try db.set_transient_storage(max_address, max_u256, max_u256);
    try testing.expectEqual(max_u256, try db.get_transient_storage(max_address, max_u256));
}

test "Database hash map stress test" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Test many accounts
    const num_accounts = 1000;
    for (0..num_accounts) |i| {
        var addr: [20]u8 = @as([20]u8, @splat(0));
        addr[16] = @intCast(std.math.shr(usize, i, 24) & 0xFF);
        addr[17] = @intCast(std.math.shr(usize, i, 16) & 0xFF);
        addr[18] = @intCast(std.math.shr(usize, i, 8) & 0xFF);
        addr[19] = @intCast(i & 0xFF);

        const account = Account{
            .balance = @intCast(i),
            .nonce = @intCast(i % 1000),
            .code_hash = @as([32]u8, @splat(@intCast(i & 0xFF))),
            .storage_root = @as([32]u8, @splat(@intCast((i + 1) & 0xFF))),
        };

        try db.set_account(addr, account);
    }

    // Verify all accounts
    for (0..num_accounts) |i| {
        var addr: [20]u8 = @as([20]u8, @splat(0));
        addr[16] = @intCast(std.math.shr(usize, i, 24) & 0xFF);
        addr[17] = @intCast(std.math.shr(usize, i, 16) & 0xFF);
        addr[18] = @intCast(std.math.shr(usize, i, 8) & 0xFF);
        addr[19] = @intCast(i & 0xFF);

        try testing.expect(db.account_exists(addr));
        try testing.expectEqual(@as(u256, @intCast(i)), try db.get_balance(addr));
    }
}

test "Database storage isolation between addresses" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0x11} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x22} ++ @as([19]u8, @splat(0));
    const storage_key: u256 = 42;

    // Set same storage key for different addresses
    try db.set_storage(addr1, storage_key, 100);
    try db.set_storage(addr2, storage_key, 200);

    // Verify isolation
    try testing.expectEqual(@as(u256, 100), try db.get_storage(addr1, storage_key));
    try testing.expectEqual(@as(u256, 200), try db.get_storage(addr2, storage_key));

    // Test transient storage isolation
    try db.set_transient_storage(addr1, storage_key, 300);
    try db.set_transient_storage(addr2, storage_key, 400);

    try testing.expectEqual(@as(u256, 300), try db.get_transient_storage(addr1, storage_key));
    try testing.expectEqual(@as(u256, 400), try db.get_transient_storage(addr2, storage_key));
}

test "Database storage key collision resistance" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Test keys that might cause hash collisions
    const addr = [_]u8{0x33} ++ @as([19]u8, @splat(0));
    const keys = [_]u256{ 0, 1, 0x100, 0x10000, 0x100000000, std.math.maxInt(u256) };

    // Set different values for each key
    for (keys, 0..) |key, i| {
        try db.set_storage(addr, key, @intCast(i + 1000));
    }

    // Verify each key has correct value
    for (keys, 0..) |key, i| {
        try testing.expectEqual(@as(u256, @intCast(i + 1000)), try db.get_storage(addr, key));
    }
}

test "Database overwrite operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x44} ++ @as([19]u8, @splat(0));
    const storage_key: u256 = 777;

    const account1 = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0x11)),
        .storage_root = @as([32]u8, @splat(0x22)),
    };

    const account2 = Account{
        .balance = 200,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(0x33)),
        .storage_root = @as([32]u8, @splat(0x44)),
    };

    // Set initial account and storage
    try db.set_account(addr, account1);
    try db.set_storage(addr, storage_key, 111);
    try db.set_transient_storage(addr, storage_key, 222);

    // Verify initial values
    try testing.expectEqual(@as(u256, 100), try db.get_balance(addr));
    try testing.expectEqual(@as(u256, 111), try db.get_storage(addr, storage_key));
    try testing.expectEqual(@as(u256, 222), try db.get_transient_storage(addr, storage_key));

    // Overwrite values
    try db.set_account(addr, account2);
    try db.set_storage(addr, storage_key, 333);
    try db.set_transient_storage(addr, storage_key, 444);

    // Verify overwritten values
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));
    try testing.expectEqual(@as(u256, 333), try db.get_storage(addr, storage_key));
    try testing.expectEqual(@as(u256, 444), try db.get_transient_storage(addr, storage_key));
}

test "Database empty code hash handling" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const empty_code = [_]u8{};
    const code_hash = try db.set_code(&empty_code);

    // Empty code should still have a hash
    try testing.expect(code_hash.len == 32);

    const retrieved_code = try db.get_code(code_hash);
    try testing.expectEqualSlices(u8, &empty_code, retrieved_code);
}

test "Database large code storage" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Create large bytecode (24KB - EIP-170 limit)
    const large_code_size = 24576;
    const large_code = try allocator.alloc(u8, large_code_size);
    defer allocator.free(large_code);

    // Fill with pattern
    for (large_code, 0..) |*byte, i| {
        byte.* = @intCast(i % 256);
    }

    const code_hash = try db.set_code(large_code);
    const retrieved_code = try db.get_code(code_hash);
    try testing.expectEqualSlices(u8, large_code, retrieved_code);
}

test "Database empty code handling" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Store empty code
    const empty_code: []const u8 = &.{};
    const code_hash = try db.set_code(empty_code);

    // Should be able to retrieve empty code
    const retrieved = try db.get_code(code_hash);
    try testing.expectEqual(@as(usize, 0), retrieved.len);
}

test "Database validation function" {
    // Test compile-time validation
    validate_database_implementation(Database);

    // This would fail to compile if Database was missing required methods
    // validate_database_implementation(struct {}); // Uncomment to test failure
}

test "EIP-7702: Database delegation operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const eoa_address = [_]u8{0x01} ++ @as([19]u8, @splat(0));
    const contract_address = [_]u8{0x02} ++ @as([19]u8, @splat(0));
    const contract_code = [_]u8{ 0x60, 0x80, 0x60, 0x40, 0x52 }; // Simple bytecode

    // Store contract code
    const code_hash = try db.set_code(&contract_code);
    const contract_account = Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
        .delegated_address = null,
    };
    try db.set_account(contract_address, contract_account);

    // Set delegation from EOA to contract
    try db.set_delegation(eoa_address, contract_address);

    // Check delegation was set
    try testing.expect(try db.has_delegation(eoa_address));

    // Get code for EOA should return contract's code via delegation
    const eoa_code = try db.get_code_by_address(eoa_address);
    try testing.expectEqualSlices(u8, &contract_code, eoa_code);

    // Clear delegation
    try db.clear_delegation(eoa_address);
    try testing.expect(!(try db.has_delegation(eoa_address)));

    // The EOA account still exists, so its code is empty rather than missing.
    try testing.expectEqual(@as(usize, 0), (try db.get_code_by_address(eoa_address)).len);
    // An address with no account at all is the AccountNotFound case.
    const missing_address = [_]u8{0x09} ++ @as([19]u8, @splat(0));
    try testing.expectError(Database.Error.AccountNotFound, db.get_code_by_address(missing_address));
}

test "EIP-7702: Cannot set delegation on contract" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const contract_address = [_]u8{0x03} ++ @as([19]u8, @splat(0));
    const delegate_address = [_]u8{0x04} ++ @as([19]u8, @splat(0));

    // Create a contract account (has code)
    const code_hash = try db.set_code(&[_]u8{0x60});
    const contract_account = Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
        .delegated_address = null,
    };
    try db.set_account(contract_address, contract_account);

    // Try to set delegation on contract - should fail
    try testing.expectError(Database.Error.InvalidAddress, db.set_delegation(contract_address, delegate_address));
}

test "EIP-7702: Delegation chain resolution" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const eoa1_address = [_]u8{0x05} ++ @as([19]u8, @splat(0));
    const eoa2_address = [_]u8{0x06} ++ @as([19]u8, @splat(0));
    const contract_address = [_]u8{0x07} ++ @as([19]u8, @splat(0));
    const contract_code = [_]u8{ 0x60, 0xFF }; // PUSH1 0xFF

    // Store contract code
    const code_hash = try db.set_code(&contract_code);
    const contract_account = Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
        .delegated_address = null,
    };
    try db.set_account(contract_address, contract_account);

    // EOA1 delegates to EOA2
    try db.set_delegation(eoa1_address, eoa2_address);

    // EOA2 delegates to contract
    try db.set_delegation(eoa2_address, contract_address);

    // EIP-7702 follows a delegation exactly once. EOA1 resolves to EOA2, whose own
    // stored code is empty; the chain to the contract is not followed.
    const eoa1_code = try db.get_code_by_address(eoa1_address);
    try testing.expectEqual(@as(usize, 0), eoa1_code.len);

    // One hop does reach the contract.
    const eoa2_code = try db.get_code_by_address(eoa2_address);
    try testing.expectEqualSlices(u8, &contract_code, eoa2_code);
}

test "Database validation test" {
    // Compile-time validation should pass for Database type
    validate_database_implementation(Database);
}

test "Database state persistence across operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr1 = [_]u8{0x55} ++ @as([19]u8, @splat(0));
    const addr2 = [_]u8{0x66} ++ @as([19]u8, @splat(0));

    // Complex sequence of operations
    try db.set_storage(addr1, 1, 100);
    try db.set_transient_storage(addr1, 1, 200);

    _ = try db.create_snapshot(); // snapshot1 - used for state setup

    try db.set_storage(addr2, 1, 300);
    try db.set_transient_storage(addr2, 1, 400);

    const snapshot2 = try db.create_snapshot();

    try db.set_storage(addr1, 2, 500);

    // Verify intermediate state
    try testing.expectEqual(@as(u256, 100), try db.get_storage(addr1, 1));
    try testing.expectEqual(@as(u256, 200), try db.get_transient_storage(addr1, 1));
    try testing.expectEqual(@as(u256, 300), try db.get_storage(addr2, 1));
    try testing.expectEqual(@as(u256, 400), try db.get_transient_storage(addr2, 1));
    try testing.expectEqual(@as(u256, 500), try db.get_storage(addr1, 2));

    // Revert to snapshot2
    try db.revert_to_snapshot(snapshot2);
    try testing.expectEqual(@as(u256, 100), try db.get_storage(addr1, 1));
    try testing.expectEqual(@as(u256, 300), try db.get_storage(addr2, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(addr1, 2)); // Should be zero after revert

    // Note: transient storage behavior during snapshots might need clarification
    // as EIP-1153 specifies transient storage is cleared between transactions
}

// =============================================================================
// Tests for New Interface Methods
// =============================================================================

test "Database get_balance and set_balance" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xAA} ++ @as([19]u8, @splat(0));

    // Initially zero balance
    try testing.expectEqual(@as(u256, 0), try db.get_balance(addr));

    // Set balance on non-existent account (should create account)
    try db.set_balance(addr, 1000);
    try testing.expectEqual(@as(u256, 1000), try db.get_balance(addr));

    // Update balance
    try db.set_balance(addr, 2000);
    try testing.expectEqual(@as(u256, 2000), try db.get_balance(addr));

    // Set balance to zero
    try db.set_balance(addr, 0);
    try testing.expectEqual(@as(u256, 0), try db.get_balance(addr));
}

test "Database get_nonce and set_nonce" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xBB} ++ @as([19]u8, @splat(0));

    // Initially zero nonce
    try testing.expectEqual(@as(u64, 0), try db.get_nonce(addr));

    // Set nonce on non-existent account (should create account)
    try db.set_nonce(addr, 5);
    try testing.expectEqual(@as(u64, 5), try db.get_nonce(addr));

    // Update nonce
    try db.set_nonce(addr, 10);
    try testing.expectEqual(@as(u64, 10), try db.get_nonce(addr));

    // Set nonce to max value
    try db.set_nonce(addr, std.math.maxInt(u64));
    try testing.expectEqual(std.math.maxInt(u64), try db.get_nonce(addr));
}

test "Database get_code_hash" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xCC} ++ @as([19]u8, @splat(0));

    // Non-existent account returns zero code hash
    const zero_hash = try db.get_code_hash(addr);
    try testing.expectEqualSlices(u8, &ZERO_CODE_HASH, &zero_hash);

    // Create account with code
    const test_code = [_]u8{ 0x60, 0x01, 0x60, 0x02 };
    const code_hash = try db.set_code(&test_code);
    const account = Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account);

    // Get code hash should return the account's code hash
    const retrieved_hash = try db.get_code_hash(addr);
    try testing.expectEqualSlices(u8, &code_hash, &retrieved_hash);
}

test "Database is_empty" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xDD} ++ @as([19]u8, @splat(0));

    // Non-existent account is considered empty
    try testing.expect(try db.is_empty(addr));

    // Account with zero balance but non-zero nonce is not empty
    try db.set_nonce(addr, 1);
    try testing.expect(!(try db.is_empty(addr)));

    // Reset to zero nonce
    var account = (try db.get_account(addr)).?;
    account.nonce = 0;
    try db.set_account(addr, account);
    try testing.expect(try db.is_empty(addr));

    // Account with balance is not empty
    try db.set_balance(addr, 100);
    try testing.expect(!(try db.is_empty(addr)));

    // Reset to zero balance
    try db.set_balance(addr, 0);
    try testing.expect(try db.is_empty(addr));

    // Account with code is not empty
    const code_hash = try db.set_code(&[_]u8{0x60});
    account = (try db.get_account(addr)).?;
    account.code_hash = code_hash;
    try db.set_account(addr, account);
    try testing.expect(!(try db.is_empty(addr)));
}

test "Database transaction management - begin and commit" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xEE} ++ @as([19]u8, @splat(0));

    // Set initial state
    try db.set_balance(addr, 100);

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Make changes within transaction
    try db.set_balance(addr, 200);
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));

    // Commit transaction
    try db.commit_transaction(tx_id);

    // Changes should persist
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));
}

test "Database transaction management - begin and rollback" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xFF} ++ @as([19]u8, @splat(0));

    // Set initial state
    try db.set_balance(addr, 100);

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Make changes within transaction
    try db.set_balance(addr, 200);
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));

    // Rollback transaction
    try db.rollback_transaction(tx_id);

    // Changes should be reverted
    try testing.expectEqual(@as(u256, 100), try db.get_balance(addr));
}

test "Database transaction management - nested transactions" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x11} ++ @as([19]u8, @splat(0));

    // Initial state
    try db.set_balance(addr, 100);

    // First transaction
    const tx1 = try db.begin_transaction();
    try db.set_balance(addr, 200);

    // Second transaction (nested)
    const tx2 = try db.begin_transaction();
    try db.set_balance(addr, 300);

    // Rollback inner transaction
    try db.rollback_transaction(tx2);
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));

    // Commit outer transaction
    try db.commit_transaction(tx1);
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));
}

test "Database set_balance preserves other account fields" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x22} ++ @as([19]u8, @splat(0));

    // Create account with nonce and code
    const code_hash = try db.set_code(&[_]u8{ 0x60, 0x01 });
    const account = Account{
        .balance = 1000,
        .nonce = 5,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0xAB)),
    };
    try db.set_account(addr, account);

    // Set balance
    try db.set_balance(addr, 2000);

    // Verify other fields are preserved
    const retrieved = (try db.get_account(addr)).?;
    try testing.expectEqual(@as(u256, 2000), retrieved.balance);
    try testing.expectEqual(@as(u64, 5), retrieved.nonce);
    try testing.expectEqualSlices(u8, &code_hash, &retrieved.code_hash);
    try testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0xAB))), &retrieved.storage_root);
}

test "Database set_nonce preserves other account fields" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x33} ++ @as([19]u8, @splat(0));

    // Create account with balance and code
    const code_hash = try db.set_code(&[_]u8{ 0x60, 0x02 });
    const account = Account{
        .balance = 1000,
        .nonce = 5,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0xCD)),
    };
    try db.set_account(addr, account);

    // Set nonce
    try db.set_nonce(addr, 10);

    // Verify other fields are preserved
    const retrieved = (try db.get_account(addr)).?;
    try testing.expectEqual(@as(u256, 1000), retrieved.balance);
    try testing.expectEqual(@as(u64, 10), retrieved.nonce);
    try testing.expectEqualSlices(u8, &code_hash, &retrieved.code_hash);
    try testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0xCD))), &retrieved.storage_root);
}

test "Database get_balance with overlay" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x44} ++ @as([19]u8, @splat(0));

    // Set base balance
    try db.set_balance(addr, 100);

    // Begin ephemeral view
    try db.begin_ephemeral_view();

    // Set balance in overlay
    try db.set_balance(addr, 200);
    try testing.expectEqual(@as(u256, 200), try db.get_balance(addr));

    // Discard ephemeral view
    db.discard_ephemeral_view();

    // Should revert to base balance
    try testing.expectEqual(@as(u256, 100), try db.get_balance(addr));
}

test "Database get_nonce with overlay" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x55} ++ @as([19]u8, @splat(0));

    // Set base nonce
    try db.set_nonce(addr, 5);

    // Begin ephemeral view
    try db.begin_ephemeral_view();

    // Set nonce in overlay
    try db.set_nonce(addr, 10);
    try testing.expectEqual(@as(u64, 10), try db.get_nonce(addr));

    // Discard ephemeral view
    db.discard_ephemeral_view();

    // Should revert to base nonce
    try testing.expectEqual(@as(u64, 5), try db.get_nonce(addr));
}

test "Database is_empty after deletion" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x66} ++ @as([19]u8, @splat(0));

    // Create non-empty account
    try db.set_balance(addr, 1000);
    try testing.expect(!(try db.is_empty(addr)));

    // Delete account
    try db.delete_account(addr);

    // Should now be empty (non-existent)
    try testing.expect(try db.is_empty(addr));
}

test "Database transaction with storage operations" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x77} ++ @as([19]u8, @splat(0));
    const key: u256 = 42;

    // Set initial storage
    try db.set_storage(addr, key, 100);

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Modify storage
    try db.set_storage(addr, key, 200);
    try testing.expectEqual(@as(u256, 200), try db.get_storage(addr, key));

    // Rollback transaction
    try db.rollback_transaction(tx_id);

    // Storage should be reverted
    try testing.expectEqual(@as(u256, 100), try db.get_storage(addr, key));
}

test "Database get_code_hash with zero code" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0x88} ++ @as([19]u8, @splat(0));

    // Create account with explicit zero code hash
    const account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = ZERO_CODE_HASH,
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account);

    // Get code hash should return zero hash
    const hash = try db.get_code_hash(addr);
    try testing.expectEqualSlices(u8, &ZERO_CODE_HASH, &hash);
}

test "Database transaction error handling - invalid snapshot" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    // Try to commit non-existent transaction
    try testing.expectError(Database.Error.SnapshotNotFound, db.commit_transaction(999));

    // Try to rollback non-existent transaction
    try testing.expectError(Database.Error.SnapshotNotFound, db.rollback_transaction(999));
}

test "Database transaction - account write commits" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xCC} ++ @as([19]u8, @splat(0));
    const initial_account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    // Set initial state
    try db.set_account(addr, initial_account);

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Modify account
    const modified_account = Account{
        .balance = 200,
        .nonce = 2,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, modified_account);

    // Should see modified value
    const retrieved = (try db.get_account(addr)).?;
    try testing.expectEqual(@as(u256, 200), retrieved.balance);

    // Commit transaction
    try db.commit_transaction(tx_id);

    // Value should persist after commit
    const final = (try db.get_account(addr)).?;
    try testing.expectEqual(@as(u256, 200), final.balance);
}

test "Database transaction - rollback discards many changes" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xDD} ++ @as([19]u8, @splat(0));
    const initial_account = Account{
        .balance = 1000,
        .nonce = 5,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };

    try db.set_account(addr, initial_account);

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Make many changes
    for (0..100) |i| {
        const account = Account{
            .balance = @intCast(i * 100),
            .nonce = @intCast(i),
            .code_hash = @as([32]u8, @splat(0)),
            .storage_root = @as([32]u8, @splat(0)),
        };
        try db.set_account(addr, account);
        try db.set_storage(addr, @intCast(i), @intCast(i * 10));
    }

    // Rollback
    try db.rollback_transaction(tx_id);

    // Original values should be restored
    const restored = (try db.get_account(addr)).?;
    try testing.expectEqual(@as(u256, 1000), restored.balance);
    try testing.expectEqual(@as(u64, 5), restored.nonce);
}

test "Database transaction - storage write commits" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xEE} ++ @as([19]u8, @splat(0));
    const key: u256 = 0x12345;
    const initial_value: u256 = 100;
    const modified_value: u256 = 200;

    // Set initial storage
    try db.set_storage(addr, key, initial_value);

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Modify storage
    try db.set_storage(addr, key, modified_value);

    // Should see modified value
    try testing.expectEqual(modified_value, try db.get_storage(addr, key));

    // Commit
    try db.commit_transaction(tx_id);

    // Value should persist
    try testing.expectEqual(modified_value, try db.get_storage(addr, key));
}

test "Database transaction - code write commits" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const test_code = [_]u8{ 0x60, 0x80, 0x60, 0x40, 0x52 }; // Simple bytecode

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Store code
    const code_hash = try db.set_code(&test_code);

    // Should retrieve it inside the transaction
    const retrieved = try db.get_code(code_hash);
    try testing.expectEqualSlices(u8, &test_code, retrieved);

    // Commit
    try db.commit_transaction(tx_id);

    // Code should persist
    const final = try db.get_code(code_hash);
    try testing.expectEqualSlices(u8, &test_code, final);
}

test "Database transaction - account deletion commits" {
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const addr = [_]u8{0xBB} ++ @as([19]u8, @splat(0));

    // Create initial account
    const account = Account{
        .balance = 100,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(addr, account);

    // Begin transaction
    const tx_id = try db.begin_transaction();

    // Delete account
    try db.delete_account(addr);

    // Should not exist inside the transaction
    try testing.expect(!db.account_exists(addr));

    // Commit
    try db.commit_transaction(tx_id);

    // Account should stay deleted
    try testing.expect(!db.account_exists(addr));
}

test "Database snapshot is O(1): it records a position, not a copy of the state" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    var i: u64 = 0;
    while (i < 1000) : (i += 1) {
        var address = @as([20]u8, @splat(0));
        std.mem.writeInt(u64, address[0..8], i, .big);
        try db.set_account(address, Account.zero());
        try db.set_storage(address, i, i + 1);
    }

    const snapshot = try db.create_snapshot();
    try testing.expectEqual(@as(usize, 1), db.snapshot_depth());
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());

    const address = @as([20]u8, @splat(0xAA));
    try db.set_storage(address, 1, 2);
    try testing.expectEqual(@as(usize, 1), db.undo_log.len());

    try db.revert_to_snapshot(snapshot);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 1));
    try testing.expectEqual(@as(usize, 1000), db.storage.count());
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
}

test "Database revert restores accounts, deletions, storage, transient storage and code" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const kept = @as([20]u8, @splat(0x01));
    const deleted = @as([20]u8, @splat(0x02));
    const created = @as([20]u8, @splat(0x03));
    var kept_account = Account.zero();
    kept_account.balance = 100;
    try db.set_account(kept, kept_account);
    var deleted_account = Account.zero();
    deleted_account.nonce = 7;
    try db.set_account(deleted, deleted_account);
    try db.set_storage(kept, 1, 11);
    try db.set_transient_storage(kept, 1, 21);

    const snapshot = try db.create_snapshot();

    kept_account.balance = 5;
    try db.set_account(kept, kept_account);
    try db.delete_account(deleted);
    try db.set_account(created, Account.zero());
    try db.set_storage(kept, 1, 0);
    try db.set_storage(kept, 2, 12);
    try db.set_transient_storage(kept, 1, 22);
    try db.set_transient_storage(kept, 2, 23);
    const code_hash = try db.set_code(&[_]u8{ 0x60, 0x00 });
    try testing.expect(!(try db.has_storage(deleted)));

    try db.revert_to_snapshot(snapshot);

    try testing.expectEqual(@as(u256, 100), (try db.get_account(kept)).?.balance);
    try testing.expectEqual(@as(u64, 7), (try db.get_account(deleted)).?.nonce);
    try testing.expect(!db.account_exists(created));
    try testing.expectEqual(@as(u256, 11), try db.get_storage(kept, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(kept, 2));
    try testing.expect(!db.storage.contains(.{ .address = kept, .key = 2 }));
    try testing.expectEqual(@as(u256, 21), try db.get_transient_storage(kept, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(kept, 2));
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(code_hash));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "Database revert never allocates" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var db = Database.init(failing.allocator());
    defer db.deinit();

    var i: u8 = 0;
    while (i < 64) : (i += 1) {
        const address = @as([20]u8, @splat(i));
        var account = Account.zero();
        account.nonce = i;
        try db.set_account(address, account);
        try db.set_storage(address, i, @as(u256, i) + 1);
    }

    const snapshot = try db.create_snapshot();
    i = 0;
    while (i < 64) : (i += 1) {
        const address = @as([20]u8, @splat(i));
        try db.delete_account(address);
        try db.set_storage(address, i, 0);
        try db.set_transient_storage(address, i, 9);
    }

    // Every allocation from here on fails; the rollback must still complete.
    failing.fail_index = failing.alloc_index;
    try db.revert_to_snapshot(snapshot);

    i = 0;
    while (i < 64) : (i += 1) {
        const address = @as([20]u8, @splat(i));
        try testing.expectEqual(@as(u64, i), (try db.get_account(address)).?.nonce);
        try testing.expectEqual(@as(u256, i) + 1, try db.get_storage(address, i));
        try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(address, i));
        try testing.expect(try db.has_storage(address));
    }
}

test "Database failed write under a snapshot leaves state and undo log unchanged" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var db = Database.init(failing.allocator());
    defer db.deinit();

    const address = @as([20]u8, @splat(0x10));
    try db.set_storage(address, 1, 1);
    const snapshot = try db.create_snapshot();

    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(@as(?Database.Error, null), db.failure);
    try testing.expectError(Database.Error.OutOfMemory, db.set_storage(address, 1, 2));
    try testing.expectEqual(@as(u256, 1), try db.get_storage(address, 1));
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
    // The failure stays readable after the caller has handled the error.
    try testing.expectEqual(@as(?Database.Error, Database.Error.OutOfMemory), db.failure);

    failing.fail_index = std.math.maxInt(usize);
    try db.revert_to_snapshot(snapshot);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(address, 1));
}

test "Database nested snapshots: inner commit stays undoable by the outer revert" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x20));
    try db.set_storage(address, 1, 1);

    const outer = try db.create_snapshot();
    try db.set_storage(address, 1, 2);
    const inner = try db.create_snapshot();
    try db.set_storage(address, 1, 3);
    try db.commit_snapshot(inner);
    try testing.expectEqual(@as(u256, 3), try db.get_storage(address, 1));

    const failed = try db.create_snapshot();
    try db.set_storage(address, 1, 4);
    try db.revert_to_snapshot(failed);
    try testing.expectEqual(@as(u256, 3), try db.get_storage(address, 1));

    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(address, 1));
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
}

test "Database revert_to_depth closes leaked snapshots" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x21));
    const depth = db.snapshot_depth();
    _ = try db.create_snapshot();
    try db.set_storage(address, 1, 1);
    _ = try db.create_snapshot();
    try db.set_storage(address, 1, 2);

    db.revert_to_depth(depth);
    try testing.expectEqual(depth, db.snapshot_depth());
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 1));
    // Reverting to a depth that is already reached changes nothing.
    db.revert_to_depth(depth);
    try testing.expectEqual(depth, db.snapshot_depth());
}

test "Database overlay: revert rolls back overlay writes, tombstones and transient storage" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x30));
    var account = Account.zero();
    account.balance = 50;
    try db.set_account(address, account);
    try db.set_storage(address, 1, 10);
    try db.set_transient_storage(address, 1, 70);

    try db.begin_ephemeral_view();
    try db.set_storage(address, 1, 11);
    try db.set_transient_storage(address, 1, 71);

    const snapshot = try db.create_snapshot();
    try db.set_storage(address, 1, 12);
    try db.set_storage(address, 2, 13);
    try db.set_transient_storage(address, 1, 72);
    try db.delete_account(address);
    try testing.expect(!db.account_exists(address));
    try testing.expectEqual(@as(?Account, null), try db.get_account(address));
    try db.revert_to_snapshot(snapshot);

    // The view is back to its state before the snapshot, not to base state.
    try testing.expectEqual(@as(u256, 11), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 2));
    try testing.expectEqual(@as(u256, 71), try db.get_transient_storage(address, 1));
    try testing.expectEqual(@as(u256, 50), (try db.get_account(address)).?.balance);

    db.discard_ephemeral_view();
    // Base state never changed.
    try testing.expectEqual(@as(u256, 10), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 70), try db.get_transient_storage(address, 1));
    try testing.expectEqual(@as(u256, 50), (try db.get_account(address)).?.balance);
}

test "Database overlay: discarding the view under an open snapshot drops its undo entries" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x31));
    try db.set_storage(address, 1, 10);

    const snapshot = try db.create_snapshot();
    try db.begin_ephemeral_view();
    try db.set_storage(address, 1, 11);
    db.discard_ephemeral_view();
    try db.set_storage(address, 1, 12);

    try db.revert_to_snapshot(snapshot);
    try testing.expectEqual(@as(u256, 10), try db.get_storage(address, 1));
    try testing.expectEqual(@as(usize, 0), db.overlay_storage.count());
}

test "Database has_storage: storage root, non-zero slots, and layers" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const empty = @as([20]u8, @splat(0x40));
    const rooted = @as([20]u8, @splat(0x41));
    const slotted = @as([20]u8, @splat(0x42));

    try db.set_account(empty, Account.zero());
    try testing.expect(!(try db.has_storage(empty)));

    var empty_root = Account.zero();
    empty_root.storage_root = EMPTY_STORAGE_ROOT;
    try db.set_account(empty, empty_root);
    try testing.expect(!(try db.has_storage(empty)));

    var rooted_account = Account.zero();
    rooted_account.storage_root = @as([32]u8, @splat(0x77));
    try db.set_account(rooted, rooted_account);
    try testing.expect(try db.has_storage(rooted));

    // Storage without an account entry still counts.
    try db.set_storage(slotted, 5, 0);
    try testing.expect(!(try db.has_storage(slotted)));
    try db.set_storage(slotted, 5, 1);
    try db.set_storage(slotted, 6, 1);
    try testing.expect(try db.has_storage(slotted));
    try db.set_storage(slotted, 5, 0);
    try testing.expect(try db.has_storage(slotted));
    try db.set_storage(slotted, 6, 0);
    try testing.expect(!(try db.has_storage(slotted)));

    // A view that zeroes the only slot hides the storage; one that adds a slot shows it.
    try db.set_storage(slotted, 6, 9);
    try db.begin_ephemeral_view();
    try db.set_storage(slotted, 6, 0);
    try testing.expect(!(try db.has_storage(slotted)));
    try db.set_storage(empty, 1, 1);
    try testing.expect(try db.has_storage(empty));
    db.discard_ephemeral_view();
    try testing.expect(try db.has_storage(slotted));
    try testing.expect(!(try db.has_storage(empty)));
}

test "Database transaction: enclosing snapshot undoes a committed transaction" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x50));
    try db.set_storage(address, 1, 1);

    const outer = try db.create_snapshot();
    const tx = try db.begin_transaction();
    try db.set_storage(address, 1, 2);
    var account = Account.zero();
    account.nonce = 3;
    try db.set_account(address, account);
    try db.commit_transaction(tx);
    try testing.expectEqual(@as(u256, 2), try db.get_storage(address, 1));
    try testing.expect(db.account_exists(address));

    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(address, 1));
    try testing.expect(!db.account_exists(address));
}

test {
    _ = @import("slot_store.zig");
    _ = @import("undo_log.zig");
    _ = @import("database_undo_test.zig");
    _ = @import("database_undo_oom_test.zig");
    _ = @import("database_proxy.zig");
}

test "Database clear_account_storage zeroes only that account and is undone by revert" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const doomed = @as([20]u8, @splat(0x60));
    const neighbour = @as([20]u8, @splat(0x61));
    try db.set_storage(doomed, 1, 11);
    try db.set_storage(doomed, 2, 22);
    try db.set_storage(doomed, 3, 0);
    try db.set_storage(neighbour, 1, 99);

    const snapshot = try db.create_snapshot();
    try db.clear_account_storage(doomed);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(doomed, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(doomed, 2));
    try testing.expect(!(try db.has_storage(doomed)));
    try testing.expectEqual(@as(u256, 99), try db.get_storage(neighbour, 1));
    // One undo entry per non-zero slot of the account: the cost does not depend
    // on the rest of the database.
    try testing.expectEqual(@as(usize, 2), db.undo_log.len());

    try db.revert_to_snapshot(snapshot);
    try testing.expectEqual(@as(u256, 11), try db.get_storage(doomed, 1));
    try testing.expectEqual(@as(u256, 22), try db.get_storage(doomed, 2));
    try testing.expect(try db.has_storage(doomed));
}

test "Database delete_account removes the account's storage and revert restores both" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var db = Database.init(failing.allocator());
    defer db.deinit();

    const address = @as([20]u8, @splat(0x62));
    var account = Account.zero();
    account.nonce = 7;
    try db.set_account(address, account);
    try db.set_storage(address, 1, 11);
    try db.set_storage(address, 2, 22);

    const snapshot = try db.create_snapshot();
    try db.delete_account(address);
    try testing.expect(!db.account_exists(address));
    try testing.expect(!(try db.has_storage(address)));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 1));

    // An account recreated at the address starts with empty storage.
    try db.set_account(address, Account.zero());
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 2));

    // The rollback restores account and storage without allocating.
    failing.fail_index = failing.alloc_index;
    try db.revert_to_snapshot(snapshot);
    try testing.expectEqual(@as(u64, 7), (try db.get_account(address)).?.nonce);
    try testing.expectEqual(@as(u256, 11), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 22), try db.get_storage(address, 2));
}

test "Database delete_account without a snapshot leaves no slot behind" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x63));
    try db.set_balance(address, 1);
    var key: u256 = 0;
    while (key < 100) : (key += 1) try db.set_storage(address, key, key + 1);

    try db.delete_account(address);
    try testing.expectEqual(@as(usize, 0), db.storage.nonZeroCount(address));
    var slots = db.storage.iterator();
    while (slots.next()) |slot| try testing.expectEqual(@as(u256, 0), slot.value_ptr.*);
}

test "Database overlay: delete_account hides base storage and never writes it" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x64));
    try db.set_balance(address, 5);
    try db.set_storage(address, 1, 11);
    try db.set_storage(address, 2, 22);

    try db.begin_ephemeral_view();
    try db.set_storage(address, 2, 23);
    try db.set_storage(address, 3, 33);

    const snapshot = try db.create_snapshot();
    try db.delete_account(address);
    try testing.expect(!db.account_exists(address));
    try testing.expect(!(try db.has_storage(address)));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 3));

    // Reverting inside the view brings back the view's own state.
    try db.revert_to_snapshot(snapshot);
    try testing.expectEqual(@as(u256, 11), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 23), try db.get_storage(address, 2));
    try testing.expectEqual(@as(u256, 33), try db.get_storage(address, 3));
    try testing.expect(try db.has_storage(address));

    try db.delete_account(address);
    db.discard_ephemeral_view();
    // Base state never changed.
    try testing.expectEqual(@as(u256, 5), try db.get_balance(address));
    try testing.expectEqual(@as(u256, 11), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 22), try db.get_storage(address, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 3));
}

test "EIP-7702: set_account stores raw designator code as a delegation" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const eoa = @as([20]u8, @splat(0x70));
    const delegate = @as([20]u8, @splat(0x71));
    const designator = DELEGATION_PREFIX ++ delegate;

    var account = Account.zero();
    account.nonce = 1;
    account.code_hash = try db.set_code(&designator);
    try db.set_account(eoa, account);

    const stored = (try db.get_account(eoa)).?;
    try testing.expectEqualSlices(u8, &delegate, &stored.delegated_address.?.bytes);
    try testing.expectEqualSlices(u8, &ZERO_CODE_HASH, &stored.code_hash);
    try testing.expectEqual(@as(u64, 1), stored.nonce);
    try testing.expect(try db.has_delegation(eoa));
    try testing.expectEqualSlices(u8, &delegate, &stored.get_effective_code_address().?.bytes);

    // The same account as `set_delegation` produces.
    const other = @as([20]u8, @splat(0x72));
    try db.set_delegation(other, delegate);
    try testing.expectEqual((try db.get_account(other)).?.delegated_address, stored.delegated_address);
}

test "EIP-7702: set_account clears a delegation when non-designator code is set" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x73));
    const delegate = @as([20]u8, @splat(0x74));
    try db.set_delegation(address, delegate);

    var account = (try db.get_account(address)).?;
    account.code_hash = try db.set_code(&[_]u8{ 0x60, 0x00 });
    try db.set_account(address, account);

    const stored = (try db.get_account(address)).?;
    try testing.expectEqual(@as(?primitives.Address.Address, null), stored.delegated_address);
    try testing.expect(Account.is_code_hash_present(stored.code_hash));
}

test "EIP-7702: only exact designators are normalized" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const delegate = @as([20]u8, @splat(0x75));
    const short = (DELEGATION_PREFIX ++ delegate)[0..22];
    const long = DELEGATION_PREFIX ++ delegate ++ [_]u8{0x00};
    const wrong_prefix = [_]u8{ 0xef, 0x01, 0x01 } ++ delegate;

    for ([_][]const u8{ short, &long, &wrong_prefix }, 0..) |code, index| {
        const address = @as([20]u8, @splat(@intCast(0x80 + index)));
        var account = Account.zero();
        account.code_hash = try db.set_code(code);
        try db.set_account(address, account);
        const stored = (try db.get_account(address)).?;
        try testing.expectEqual(@as(?primitives.Address.Address, null), stored.delegated_address);
        try testing.expectEqualSlices(u8, code, try db.get_code(stored.code_hash));
    }
}

test "EIP-7702: designator normalization applies inside an ephemeral view" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const eoa = @as([20]u8, @splat(0x76));
    const delegate = @as([20]u8, @splat(0x77));
    const designator = DELEGATION_PREFIX ++ delegate;

    try db.begin_ephemeral_view();
    var account = Account.zero();
    account.code_hash = try db.set_code(&designator);
    try db.set_account(eoa, account);
    try testing.expectEqualSlices(u8, &delegate, &(try db.get_account(eoa)).?.delegated_address.?.bytes);
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(?Account, null), try db.get_account(eoa));
}

test "Database commit_to_depth keeps writes and leaves them undoable by outer snapshots" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x78));
    try db.set_storage(address, 1, 1);

    const outer = try db.create_snapshot();
    const depth = db.snapshot_depth();
    _ = try db.create_snapshot();
    try db.set_storage(address, 1, 2);
    _ = try db.create_snapshot();
    try db.set_storage(address, 1, 3);

    db.commit_to_depth(depth);
    try testing.expectEqual(depth, db.snapshot_depth());
    try testing.expectEqual(@as(u256, 3), try db.get_storage(address, 1));
    // Committing to a depth that is already reached changes nothing.
    db.commit_to_depth(depth);
    try testing.expectEqual(depth, db.snapshot_depth());

    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(address, 1));

    // With no snapshot left the undo log is empty.
    _ = try db.create_snapshot();
    try db.set_storage(address, 1, 4);
    db.commit_to_depth(0);
    try testing.expectEqual(@as(usize, 0), db.undo_log.len());
    try testing.expectEqual(@as(u256, 4), try db.get_storage(address, 1));
}

test "W3-4: a nested ephemeral view keeps the outer view's writes and drops only its own" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x4A));
    const other = @as([20]u8, @splat(0x4B));
    try db.set_account(address, Account.zero());
    try db.set_storage(address, 1, 10);

    try db.begin_ephemeral_view();
    try testing.expectEqual(@as(usize, 1), db.ephemeral_view_depth());
    try db.set_storage(address, 1, 11);
    try db.set_storage(address, 2, 22);
    try db.set_balance(address, 500);
    const outer_code = try db.set_code(&[_]u8{ 0x60, 0x01, 0x00 });

    try db.begin_ephemeral_view();
    try testing.expectEqual(@as(usize, 2), db.ephemeral_view_depth());
    // The nested view reads through to the outer view.
    try testing.expectEqual(@as(u256, 11), try db.get_storage(address, 1));
    try db.set_storage(address, 1, 111);
    try db.set_storage(address, 3, 333);
    try db.set_balance(address, 9);
    try db.set_account(other, Account.zero());
    try db.delete_account(address);
    const inner_code = try db.set_code(&[_]u8{ 0x60, 0x02, 0x00 });
    try testing.expect(!db.account_exists(address));
    db.discard_ephemeral_view();

    // The outer view is still open and holds exactly what it wrote.
    try testing.expectEqual(@as(usize, 1), db.ephemeral_view_depth());
    try testing.expect(db.overlay_active);
    try testing.expectEqual(@as(u256, 11), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 22), try db.get_storage(address, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 3));
    try testing.expectEqual(@as(u256, 500), try db.get_balance(address));
    try testing.expect(!db.account_exists(other));
    try testing.expectEqual(@as(usize, 3), (try db.get_code(outer_code)).len);
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(inner_code));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());

    db.discard_ephemeral_view();
    try testing.expectEqual(@as(usize, 0), db.ephemeral_view_depth());
    try testing.expectEqual(@as(u256, 10), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(address));
    try testing.expect(db.overlayIsClean());
}

test "W3-4: nested ephemeral views are LIFO three levels deep" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x4C));
    try db.begin_ephemeral_view();
    try db.set_storage(address, 0, 1);
    try db.begin_ephemeral_view();
    try db.set_storage(address, 0, 2);
    try db.begin_ephemeral_view();
    try db.set_storage(address, 0, 3);
    try testing.expectEqual(@as(usize, 3), db.ephemeral_view_depth());

    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 2), try db.get_storage(address, 0));
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 1), try db.get_storage(address, 0));
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address, 0));
    // A discard without an open view is a no-op.
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(usize, 0), db.ephemeral_view_depth());
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "W3-4: a nested view restores the outer view's transient slots after a transient clear" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x4D));
    try db.begin_ephemeral_view();
    try db.set_transient_storage(address, 1, 100);
    try db.set_transient_storage(address, 2, 200);

    // A transaction run in the nested view writes transient slots and clears
    // them all when it ends.
    try db.begin_ephemeral_view();
    try db.set_transient_storage(address, 1, 101);
    try db.set_transient_storage(address, 3, 300);
    db.clear_transient_storage();
    try db.set_transient_storage(address, 4, 400);
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(address, 1));
    db.discard_ephemeral_view();

    try testing.expectEqual(@as(u256, 100), try db.get_transient_storage(address, 1));
    try testing.expectEqual(@as(u256, 200), try db.get_transient_storage(address, 2));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(address, 3));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(address, 4));

    // A nested view that starts without transient slots leaves none behind.
    db.clear_transient_storage();
    try db.begin_ephemeral_view();
    try db.set_transient_storage(address, 5, 500);
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(address, 5));
    db.discard_ephemeral_view();
}

test "W3-4: a snapshot opened in the outer view still reverts outer writes after a nested view" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const address = @as([20]u8, @splat(0x4E));
    try db.begin_ephemeral_view();
    try db.set_storage(address, 1, 1);
    const snapshot = try db.create_snapshot();
    try db.set_storage(address, 1, 2);
    try db.set_transient_storage(address, 7, 70);

    try db.begin_ephemeral_view();
    try db.set_storage(address, 1, 3);
    db.clear_transient_storage();
    db.discard_ephemeral_view();
    try testing.expectEqual(@as(u256, 2), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 70), try db.get_transient_storage(address, 7));

    try db.revert_to_snapshot(snapshot);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(address, 1));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(address, 7));
    db.discard_ephemeral_view();
}

test "W3-4: a nested view that cannot be opened leaves the outer view intact and leaks nothing" {
    const address = @as([20]u8, @splat(0x4F));
    var fail_index: usize = 0;
    var failures: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
        var db = Database.init(failing.allocator());
        defer db.deinit();

        try db.begin_ephemeral_view();
        try db.set_storage(address, 1, 11);
        try db.set_transient_storage(address, 2, 22);

        failing.fail_index = failing.alloc_index + fail_index;
        const opened = db.begin_ephemeral_view();
        failing.fail_index = std.math.maxInt(usize);
        if (opened) |_| {
            try testing.expectEqual(@as(usize, 2), db.ephemeral_view_depth());
            db.discard_ephemeral_view();
        } else |err| {
            try testing.expectEqual(Database.Error.OutOfMemory, err);
            failures += 1;
        }
        try testing.expectEqual(@as(usize, 1), db.ephemeral_view_depth());
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
        try testing.expectEqual(@as(u256, 11), try db.get_storage(address, 1));
        try testing.expectEqual(@as(u256, 22), try db.get_transient_storage(address, 2));
        db.discard_ephemeral_view();
        if (opened) |_| break else |_| {}
    }
    try testing.expect(failures >= 2);
}

test "account code cache invalidates on deletion, code rollback and overlay writes" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const address: [20]u8 = @splat(0xa1);
    var account = Account.zero();
    const start = db.snapshot_depth();
    _ = try db.create_snapshot();
    account.code_hash = try db.set_code(&.{0x5b});
    try db.set_account(address, account);
    db.rememberCode(address, account.code_hash, try db.get_code(account.code_hash));
    try testing.expect(db.cachedCode(address) != null);

    try db.begin_ephemeral_view();
    try db.delete_account(address);
    try testing.expect(db.cachedCode(address) == null);
    var overlay = Account.zero();
    overlay.code_hash = try db.set_code(&.{0x00});
    try db.set_account(address, overlay);
    db.rememberCode(address, overlay.code_hash, try db.get_code(overlay.code_hash));
    try testing.expect(db.cachedCode(address) == null);
    db.discard_ephemeral_view();

    db.rememberCode(address, account.code_hash, try db.get_code(account.code_hash));
    db.revert_to_depth(start);
    try testing.expect(db.cachedCode(address) == null);
    try testing.expectError(error.CodeNotFound, db.get_code(account.code_hash));
}

test "inline overlay single-account fast path, tombstone, spill, and snapshot revert" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const addr1: [20]u8 = @splat(0x11);
    const addr2: [20]u8 = @splat(0x22);
    var base1 = Account.zero();
    base1.balance = 100;
    base1.nonce = 1;
    try db.set_account(addr1, base1);

    try db.begin_ephemeral_view();
    // Single-account update stays inline without touching overlay_accounts map.
    var updated1 = base1;
    updated1.balance = 90;
    updated1.nonce = 2;
    try db.set_account(addr1, updated1);
    try testing.expect(db.overlay_single_active);
    try testing.expect(!db.overlay_single_spilled);
    try testing.expectEqual(@as(u256, 90), (try db.get_account(addr1)).?.balance);
    try testing.expectEqual(@as(u64, 2), (try db.get_account(addr1)).?.nonce);

    // Snapshot inside inline state reverts in-place update and deletion tombstone.
    const snap_inline = try db.create_snapshot();
    try db.delete_account(addr1);
    try testing.expect(!db.overlay_single_spilled);
    try testing.expect(!db.account_exists(addr1));
    try testing.expectEqual(@as(?Account, null), try db.get_account(addr1));
    try db.revert_to_snapshot(snap_inline);
    try testing.expect(db.account_exists(addr1));
    try testing.expectEqual(@as(u256, 90), (try db.get_account(addr1)).?.balance);

    // Second distinct address spills into overlay_accounts, and snapshot reverts across spill.
    const snap_spill = try db.create_snapshot();
    var acc2 = Account.zero();
    acc2.balance = 50;
    try db.set_account(addr2, acc2);
    try testing.expect(db.overlay_single_spilled);
    try testing.expectEqual(@as(u256, 90), (try db.get_account(addr1)).?.balance);
    try testing.expectEqual(@as(u256, 50), (try db.get_account(addr2)).?.balance);

    try db.revert_to_snapshot(snap_spill);
    try testing.expectEqual(@as(u256, 90), (try db.get_account(addr1)).?.balance);
    try testing.expectEqual(@as(?Account, null), try db.get_account(addr2));

    // Discarding view restores base state and resets inline overlay state.
    db.discard_ephemeral_view();
    try testing.expect(!db.overlay_single_active);
    try testing.expect(!db.overlay_single_spilled);
    try testing.expectEqual(@as(u256, 100), (try db.get_account(addr1)).?.balance);
    try testing.expectEqual(@as(u64, 1), (try db.get_account(addr1)).?.nonce);
}

test "read_storage_entry_hashed caches base slot as read-only under overlay and isolates writes" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const addr: [20]u8 = @splat(0x71);
    const key: u256 = 0x1234;
    const h = slot_hash.hash(addr, key);

    try db.set_storage(addr, key, 42);
    const base_entry = db.read_storage_entry_hashed(addr, key, h);
    try testing.expectEqual(@as(u256, 42), base_entry.value);
    try testing.expect(base_entry.slot_ptr != null);
    try testing.expect(base_entry.writable);

    // Under an ephemeral overlay, base slot returns non-null pointer with writable = false.
    try db.begin_ephemeral_view();
    const ro_entry = db.read_storage_entry_hashed(addr, key, h);
    try testing.expectEqual(@as(u256, 42), ro_entry.value);
    try testing.expect(ro_entry.slot_ptr != null);
    try testing.expect(!ro_entry.writable);

    // Writing through set_storage_hashed_ptr allocates into overlay and becomes writable = true.
    const ov_ptr = try db.set_storage_hashed_ptr(addr, key, h, 99);
    try testing.expect(ov_ptr != ro_entry.slot_ptr.?);
    const rw_entry = db.read_storage_entry_hashed(addr, key, h);
    try testing.expectEqual(@as(u256, 99), rw_entry.value);
    try testing.expectEqual(ov_ptr, rw_entry.slot_ptr.?);
    try testing.expect(rw_entry.writable);

    // Discarding view bumps storage_epoch and leaves base storage untouched at 42.
    const ep_before = db.storage_epoch;
    db.discard_ephemeral_view();
    try testing.expect(db.storage_epoch != ep_before);
    try testing.expect(db.storage_epoch >= 1);
    try testing.expectEqual(@as(u256, 42), db.read_storage(addr, key));
}

test "overlay inline transient storage, spill, zero-shadowing, and undo_epoch preservation" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const addr: [20]u8 = @splat(0x82);

    // Pre-populate a base transient slot before opening ephemeral view.
    try db.set_transient_storage(addr, 100, 777);

    try db.begin_ephemeral_view();
    // Writing 0 over a non-zero base transient slot MUST shadow base in overlay.
    try db.set_transient_storage(addr, 100, 0);
    try testing.expect(!db.overlay_transient_spilled);
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 100));

    // Fill remaining 7 inline overlay slots (total 8 inline, zero HashMap spill).
    for (1..8) |i| {
        try db.set_transient_storage(addr, i, i * 10);
    }
    try testing.expect(!db.overlay_transient_spilled);
    try testing.expectEqual(@as(u8, 8), db.overlay_transient_inline_len);

    // Snapshot revert inside inline overlay transient slots.
    const snap1 = try db.create_snapshot();
    // No-op write must NOT forge undo_epoch; subsequent mutating write MUST revert cleanly.
    try db.set_transient_storage(addr, 1, 10);
    try db.set_transient_storage(addr, 1, 999);
    try testing.expectEqual(@as(u256, 999), try db.get_transient_storage(addr, 1));
    try db.revert_to_snapshot(snap1);
    try testing.expectEqual(@as(u256, 10), try db.get_transient_storage(addr, 1));

    // 9th distinct slot spills to overlay_transient HashMap cleanly.
    try db.set_transient_storage(addr, 8, 80);
    try testing.expect(db.overlay_transient_spilled);
    for (1..9) |i| {
        try testing.expectEqual(@as(u256, i * 10), try db.get_transient_storage(addr, i));
    }

    // Nested snapshot after spill: TLOAD miss then TSTORE preserves undo_epoch and reverts exact value.
    const snap2 = try db.create_snapshot();
    db.bumpTransientEpoch(); // Force cache miss on next TLOAD
    try testing.expectEqual(@as(u256, 80), try db.get_transient_storage(addr, 8));
    try db.set_transient_storage(addr, 8, 888);
    try db.set_transient_storage(addr, 8, 889);
    try db.revert_to_snapshot(snap2);
    try testing.expectEqual(@as(u256, 80), try db.get_transient_storage(addr, 8));

    // Discarding view restores base transient storage and resets overlay inline flags.
    db.discard_ephemeral_view();
    try testing.expect(!db.overlay_transient_spilled);
    try testing.expectEqual(@as(u8, 0), db.overlay_transient_inline_len);
    try testing.expectEqual(@as(u256, 777), try db.get_transient_storage(addr, 100));
    try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr, 1));
}

test "TransientInlineStore SoA packs tags into one 64B cache line, handles swap-remove revert and tag collisions" {
    try testing.expectEqual(@as(usize, 0), @offsetOf(Database.TransientInlineStore, "tags") % 64);
    try testing.expectEqual(@as(usize, 64), @sizeOf(@FieldType(Database.TransientInlineStore, "tags")));

    var db = Database.init(testing.allocator);
    defer db.deinit();
    const addr_a: [20]u8 = @splat(0xA1);
    const addr_b: [20]u8 = @splat(0xB2);

    // Fill 4 base slots, take snapshot, add 4 more (full 8 inline slots), revert middle & tail.
    for (0..4) |i| try db.set_transient_storage(addr_a, i + 1, (i + 1) * 111);
    const snap = try db.create_snapshot();
    for (4..8) |i| try db.set_transient_storage(addr_b, i + 1, (i + 1) * 222);
    try testing.expectEqual(@as(u8, 8), db.transient_inline_len);
    try testing.expect(!db.transient_spilled);

    // Force tag-collision scenario in TransientInlineStore.find: matching tag with different key/addr must NOT hit.
    const t0 = db.transient_inline.tags[0];
    try testing.expectEqual(@as(?usize, null), db.transient_inline.find(db.transient_inline_len, t0, addr_b, 1));
    try testing.expectEqual(@as(?usize, null), db.transient_inline.find(db.transient_inline_len, t0, addr_a, 999));
    try testing.expectEqual(@as(?usize, 0), db.transient_inline.find(db.transient_inline_len, t0, addr_a, 1));

    // Revert removes slots 4..7 via swap-remove and preserves slots 0..3 with exact tags and values.
    try db.revert_to_snapshot(snap);
    try testing.expectEqual(@as(u8, 4), db.transient_inline_len);
    db.bumpTransientEpoch(); // Force cache miss so every read exercises SoA tag scan.
    for (0..4) |i| {
        try testing.expectEqual(@as(u256, (i + 1) * 111), try db.get_transient_storage(addr_a, i + 1));
    }
    for (4..8) |i| {
        try testing.expectEqual(@as(u256, 0), try db.get_transient_storage(addr_b, i + 1));
    }
}

test "Database set_code_borrowed registers padded code without copying and refuses inside snapshots/overlays" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const raw = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    var padded: [raw.len + Database.code_pad_len]u8 = @splat(0);
    @memcpy(padded[0..raw.len], &raw);
    const slice: [:0]const u8 = padded[0..raw.len :0];

    const hash = try db.set_code_borrowed(slice);
    const fetched = try db.get_code(hash);
    try testing.expectEqual(@intFromPtr(slice.ptr), @intFromPtr(fetched.ptr));
    try testing.expectEqualSlices(u8, &raw, fetched);
    // Subsequent set_code for identical bytes deduplicates without allocating in code_pool.
    const dup_hash = try db.set_code(&raw);
    try testing.expectEqual(hash, dup_hash);
    try testing.expect(db.code_pool.slabs == null);

    // Refused while a snapshot or ephemeral view is open.
    const snap = try db.create_snapshot();
    try testing.expectError(Database.Error.WriteProtection, db.set_code_borrowed(slice));
    try db.commit_snapshot(snap);
    try db.begin_ephemeral_view();
    try testing.expectError(Database.Error.WriteProtection, db.set_code_borrowed(slice));
    db.discard_ephemeral_view();
}

test "Database set_code_hashed_slice stores code, registers EIP-7702 designator, and rolls back snapshots" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const target: [20]u8 = @as([19]u8, @splat(0)) ++ [_]u8{0x77};
    const designator = [_]u8{ 0xef, 0x01, 0x00 } ++ target;
    var des_hash: [32]u8 = undefined;
    keccak_fast.keccak256Bytes(&designator, &des_hash);

    const stored = try db.set_code_hashed_slice(des_hash, &designator);
    try testing.expectEqualSlices(u8, &designator, stored);
    try testing.expectEqualSlices(u8, &target, &db.delegation_targets.get(des_hash).?);

    const code = [_]u8{ 0x60, 0x2a, 0x00 };
    var code_hash: [32]u8 = undefined;
    keccak_fast.keccak256Bytes(&code, &code_hash);
    const snap = try db.create_snapshot();
    _ = try db.set_code_hashed_slice(code_hash, &code);
    try testing.expectEqualSlices(u8, &code, try db.get_code(code_hash));
    try db.revert_to_snapshot(snap);
    try testing.expectError(Database.Error.CodeNotFound, db.get_code(code_hash));
}

test "Database Wave 5: apply_plain_eoa_tx matches sequential reference across all aliasing cases and 2-way hot_code" {
    // 1. 2-way set-associative hot_code keeps two colliding addresses resident simultaneously.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        const a1: [20]u8 = [_]u8{0x01} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x00};
        const a2: [20]u8 = [_]u8{0x81} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x00}; // same lower 7 bits of codeIndex
        const c1 = [_]u8{ 0x60, 0x01, 0x00 };
        const c2 = [_]u8{ 0x60, 0x02, 0x00 };
        const h1 = try db.set_code(&c1);
        const h2 = try db.set_code(&c2);
        db.rememberCode(a1, h1, &c1);
        db.rememberCode(a2, h2, &c2);
        try testing.expectEqualSlices(u8, &c1, db.cachedCode(a1).?.bytes);
        try testing.expectEqualSlices(u8, &c2, db.cachedCode(a2).?.bytes);
    }

    // 2. Differential seeded test of apply_plain_eoa_tx across all 5 aliasing patterns,
    //    empty-account pruning, overflow rejection, and contract-code rejection.
    const a_from: [20]u8 = [_]u8{0xAA} ++ @as([19]u8, @splat(0));
    const a_to: [20]u8 = [_]u8{0xBB} ++ @as([19]u8, @splat(0));
    const a_cb: [20]u8 = [_]u8{0xCC} ++ @as([19]u8, @splat(0));
    const combos = [_][3][20]u8{
        .{ a_from, a_to, a_cb }, // all distinct
        .{ a_from, a_from, a_cb }, // from == to
        .{ a_from, a_to, a_from }, // from == coinbase
        .{ a_from, a_to, a_to }, // to == coinbase
        .{ a_from, a_from, a_from }, // from == to == coinbase
    };
    var prng = std.Random.DefaultPrng.init(0x5761_7665_3035_4442); // seed: "Wave05DB"
    const rng = prng.random();
    for (combos) |addrs| {
        const from = addrs[0];
        const to = addrs[1];
        const cb = addrs[2];
        for (0..8) |case_i| {
            var db_opt = Database.init(testing.allocator);
            defer db_opt.deinit();
            var db_ref = Database.init(testing.allocator);
            defer db_ref.deinit();

            const gas_fee: u256 = if (case_i % 2 == 0) 21_000 * 10 else 0;
            const cb_fee: u256 = if (case_i % 4 < 2) gas_fee / 2 else 0;
            const val: u256 = if (case_i % 3 == 0) 0 else rng.int(u64);
            const init_from: u256 = gas_fee + val + rng.int(u32);
            const to_pre_empty = (case_i == 0 or case_i == 3);
            const cb_pre_empty = (case_i == 0 or case_i == 2);

            for ([_]*Database{ &db_opt, &db_ref }) |db| {
                try db.set_account(from, .{ .balance = init_from, .nonce = 7, .code_hash = ZERO_CODE_HASH, .storage_root = EMPTY_STORAGE_ROOT });
                if (!std.mem.eql(u8, &to, &from) and to_pre_empty) {
                    try db.set_account(to, Account.zero());
                } else if (!std.mem.eql(u8, &to, &from) and case_i % 2 == 1) {
                    try db.set_account(to, .{ .balance = 123, .nonce = 1, .code_hash = ZERO_CODE_HASH, .storage_root = EMPTY_STORAGE_ROOT });
                }
                if (!std.mem.eql(u8, &cb, &from) and !std.mem.eql(u8, &cb, &to) and cb_pre_empty) {
                    try db.set_account(cb, Account.zero());
                }
            }

            // Fast path on db_opt
            const applied = try db_opt.apply_plain_eoa_tx(from, to, cb, gas_fee, val, 8, cb_fee);
            try testing.expect(applied);

            // Sequential reference on db_ref
            var f_acc = (try db_ref.get_account(from)) orelse Account.zero();
            f_acc.balance -= gas_fee;
            f_acc.nonce = 8;
            try db_ref.set_account(from, f_acc);
            if (val > 0 and !std.mem.eql(u8, &from, &to)) {
                var fa2 = (try db_ref.get_account(from)).?;
                fa2.balance -= val;
                try db_ref.set_account(from, fa2);
                var ta2 = (try db_ref.get_account(to)) orelse Account.zero();
                ta2.balance += val;
                try db_ref.set_account(to, ta2);
            }
            if (cb_fee > 0) {
                var ca2 = (try db_ref.get_account(cb)) orelse Account.zero();
                ca2.balance += cb_fee;
                try db_ref.set_account(cb, ca2);
            }
            if (try db_ref.get_account(to)) |ta_end| {
                if (ta_end.is_empty()) try db_ref.delete_account(to);
            }
            if (try db_ref.get_account(cb)) |ca_end| {
                if (ca_end.is_empty()) try db_ref.delete_account(cb);
            }

            for ([_][20]u8{ from, to, cb }) |addr| {
                try testing.expectEqual(try db_ref.get_account(addr), try db_opt.get_account(addr));
            }
        }
    }

    // 3. Overflow rejection leaves state completely untouched.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(a_from, .{ .balance = 1_000_000, .nonce = 1, .code_hash = ZERO_CODE_HASH, .storage_root = EMPTY_STORAGE_ROOT });
        try db.set_account(a_to, .{ .balance = std.math.maxInt(u256), .nonce = 0, .code_hash = ZERO_CODE_HASH, .storage_root = EMPTY_STORAGE_ROOT });
        const applied = try db.apply_plain_eoa_tx(a_from, a_to, a_cb, 21_000, 1, 2, 0);
        try testing.expect(!applied);
        try testing.expectEqual(@as(u64, 1), (try db.get_account(a_from)).?.nonce);
        try testing.expectEqual(@as(u256, 1_000_000), (try db.get_account(a_from)).?.balance);
    }
}

test "Database Wave 7: ABA-free snapshot_epoch, storage-only revert epoch, and overlay absent write" {
    var db = Database.init(testing.allocator);
    defer db.deinit();

    const addr: [20]u8 = @splat(0x42);
    try db.set_storage(addr, 1, 100);
    const s0 = try db.create_snapshot();
    const ep_s0 = db.snapshot_epoch;

    // 1. Zero-write child commit restores parent snapshot_epoch (ABA-free).
    _ = try db.create_snapshot();
    try testing.expect(db.snapshot_epoch != ep_s0);
    db.commit_to_depth(1);
    try testing.expectEqual(ep_s0, db.snapshot_epoch);

    // 2. Mutating child commit keeps child epoch, and parent revert rolls back child's write.
    _ = try db.create_snapshot();
    const ep_s1 = db.snapshot_epoch;
    const h1 = slot_hash.hash(addr, 1);
    const re = db.read_storage_entry_hashed(addr, 1, h1);
    try testing.expect(re.writable and re.slot_ptr != null);
    try testing.expect(db.try_update_slot_fast(addr, 1, h1, re.slot_ptr.?, 100, 200));
    db.commit_to_depth(1);
    try testing.expectEqual(ep_s1, db.snapshot_epoch);
    try testing.expectEqual(@as(u256, 200), db.read_storage_hashed(addr, 1, h1));

    // 3. Non-storage child revert does NOT bump storage_epoch.
    const st_ep_before = db.storage_epoch;
    _ = try db.create_snapshot();
    try db.set_account(addr, .{ .balance = 999, .nonce = 1, .code_hash = ZERO_CODE_HASH, .storage_root = EMPTY_STORAGE_ROOT });
    db.revert_to_depth(1);
    try testing.expectEqual(st_ep_before, db.storage_epoch);

    // 4. Reverting s0 DOES bump storage_epoch and restores slot 1 to 100.
    try db.revert_to_snapshot(s0);
    try testing.expect(db.storage_epoch != st_ep_before);
    try testing.expectEqual(@as(u256, 100), db.read_storage_hashed(addr, 1, h1));

    // 5. Overlay write on base-present slot via set_absent_storage_hashed_ptr works cleanly.
    try db.begin_ephemeral_view();
    defer db.discard_ephemeral_view();
    const re_ov = db.read_storage_entry_hashed(addr, 1, h1);
    try testing.expectEqual(@as(u256, 100), re_ov.value);
    try testing.expect(!re_ov.writable);
    const ov_ptr = try db.set_absent_storage_hashed_ptr(addr, 1, h1, 300);
    try testing.expectEqual(@as(u256, 300), ov_ptr.*);
    try testing.expectEqual(@as(u256, 300), db.read_storage_hashed(addr, 1, h1));
}

test "Database Wave 8: hot_code 2-way invalidation and hot_accounts epoch fuzz" {
    // 1. Way-specific hot_code invalidation & balance-only undo preservation.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();

        // Find two distinct addresses that map to the exact same 9-bit hot_code set.
        const a0: [20]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
        const set_idx = Database.codeSetIndex(a0);
        var a1 = a0;
        a1[0] = 0xAA; // differs only in upper [0..8] so codeSetIndex(a1) == set_idx
        try testing.expectEqual(set_idx, Database.codeSetIndex(a1));

        const c0 = [_]u8{ 0x60, 0x01, 0x00 };
        const c1 = [_]u8{ 0x60, 0x02, 0x00 };
        const h0 = try db.set_code(&c0);
        const h1 = try db.set_code(&c1);
        try db.set_account(a0, .{ .balance = 10, .nonce = 1, .code_hash = h0, .storage_root = EMPTY_STORAGE_ROOT });
        try db.set_account(a1, .{ .balance = 20, .nonce = 1, .code_hash = h1, .storage_root = EMPTY_STORAGE_ROOT });
        db.rememberCode(a0, h0, &c0);
        db.rememberCode(a1, h1, &c1);
        try testing.expect(db.cachedCode(a0) != null);
        try testing.expect(db.cachedCode(a1) != null);

        // Balance-only mutation & revert must preserve both hot_code entries.
        const snap = try db.create_snapshot();
        try testing.expect(try db.credit_balance(a0, 50));
        try db.revert_to_snapshot(snap);
        try testing.expect(db.cachedCode(a0) != null);
        try testing.expect(db.cachedCode(a1) != null);

        // Deleting a0 invalidates ONLY a0 while preserving a1 in the same 2-way set.
        try db.delete_account(a0);
        try testing.expect(db.cachedCode(a0) == null);
        const hit1 = db.cachedCode(a1) orelse return error.TestUnexpectedResult;
        try testing.expectEqualSlices(u8, &.{ 0x60, 0x02, 0x00 }, hit1.bytes);
    }

    // 2. Seeded differential fuzz of hot_accounts across rehashes, credit/debit, delete, revert & overlay.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();

        const N = 64;
        var addrs: [N][20]u8 = undefined;
        var ref_present: [N]bool = @splat(false);
        var ref_bal: [N]u256 = @splat(0);
        var ref_nonce: [N]u64 = @splat(0);
        for (&addrs, 0..) |*a, i| {
            @memset(a, 0);
            a[19] = @intCast(i + 1);
            a[12] = @intCast((i * 37) & 0xFF);
        }

        var prng = std.Random.DefaultPrng.init(0x5761_7665_385F_4442);
        const rng = prng.random();
        for (0..512) |step| {
            const idx = rng.uintLessThan(usize, N);
            const op = rng.uintLessThan(u8, 6);
            switch (op) {
                0 => {
                    const delta: u256 = rng.int(u32);
                    try testing.expect(try db.credit_balance(addrs[idx], delta));
                    ref_present[idx] = true;
                    ref_bal[idx] += delta;
                },
                1 => {
                    const debit: u256 = @min(ref_bal[idx], rng.int(u32));
                    const next_n = ref_nonce[idx] + 1;
                    try db.debit_and_bump_nonce(addrs[idx], debit, next_n);
                    ref_present[idx] = true;
                    ref_bal[idx] -= debit;
                    ref_nonce[idx] = next_n;
                },
                2 => {
                    try db.delete_account(addrs[idx]);
                    ref_present[idx] = false;
                    ref_bal[idx] = 0;
                    ref_nonce[idx] = 0;
                },
                3 => {
                    // Snapshot, mutate, and revert; verify hot_accounts reflects pre-snapshot state.
                    const snap = try db.create_snapshot();
                    try testing.expect(try db.credit_balance(addrs[idx], 777));
                    try db.revert_to_snapshot(snap);
                },
                4 => {
                    // Force map growth with ephemeral unique accounts to exercise bumpAccountsEpoch.
                    var extra: [20]u8 = @splat(0);
                    std.mem.writeInt(u64, extra[0..8], step + 1000, .little);
                    try db.set_account(extra, .{ .balance = 1, .nonce = 1, .code_hash = ZERO_CODE_HASH, .storage_root = EMPTY_STORAGE_ROOT });
                },
                else => {
                    try db.begin_ephemeral_view();
                    try testing.expect(try db.credit_balance(addrs[idx], 999));
                    const ov_acc = (try db.get_account(addrs[idx])).?;
                    try testing.expectEqual(ref_bal[idx] + 999, ov_acc.balance);
                    db.discard_ephemeral_view();
                },
            }
            const got = try db.get_account(addrs[idx]);
            if (ref_present[idx]) {
                try testing.expect(got != null);
                try testing.expectEqual(ref_bal[idx], got.?.balance);
                try testing.expectEqual(ref_nonce[idx], got.?.nonce);
            } else {
                try testing.expect(got == null);
            }
        }
    }
}
