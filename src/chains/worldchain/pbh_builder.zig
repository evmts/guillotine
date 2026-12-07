//! PBH block-building policy: World ID root window, verified blockspace and nullifier spending.
//!
//! Port of `worldcoin/world-chain`:
//! - `crates/pool/src/root.rs` (`RootProvider`): a World ID root stays valid for seven
//!   days after the last block that observed it in `WorldID._latestRoot` (slot 1).
//! - `crates/builder/src/execution_context.rs` (`execute_best_transactions`,
//!   `spend_nullifiers_tx`): PBH transactions fill at most
//!   `verified_blockspace_capacity` percent of the block gas limit (default 70), a
//!   nullifier hash is used once per block, and the builder ends the block with
//!   `spendNullifierHashes`, for which it reserves `100,000 + 20,000 * n` gas.
//!
//! Not modeled: the builder's data-availability size limits, which are node
//! configuration rather than chain rules.

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

/// `WorldID._latestRoot` storage slot (`WorldIDBridge`).
pub const LATEST_ROOT_SLOT: u256 = 1;
/// Seconds a root stays valid after the last block that observed it.
pub const ROOT_EXPIRATION_WINDOW: u64 = 60 * 60 * 24 * 7;
/// Default `--pbh.verified-blockspace-capacity` in percent.
pub const DEFAULT_VERIFIED_BLOCKSPACE_CAPACITY: u8 = 70;
/// Gas the builder reserves per spent nullifier hash.
pub const COLD_SSTORE_GAS: u64 = 20_000;
/// Fixed gas the builder reserves for the `spendNullifierHashes` transaction.
pub const FIXED_GAS: u64 = 100_000;

/// Gas limit of a `spendNullifierHashes` transaction over `count` hashes (`dyn_gas_limit`).
pub fn dynGasLimit(count: u64) u64 {
    return FIXED_GAS +| count *| COLD_SSTORE_GAS;
}

/// Valid World ID roots keyed by the timestamp of the last block that observed them.
pub const RootCache = struct {
    valid: std.AutoArrayHashMapUnmanaged(u256, u64) = .empty,
    latest_valid_timestamp: u64 = 0,

    pub fn deinit(self: *RootCache, allocator: std.mem.Allocator) void {
        self.valid.deinit(allocator);
        self.* = .{};
    }

    /// `on_new_block`: record the root a block at `timestamp` holds in `_latestRoot`
    /// (null when the slot is empty), then drop roots outside the window.
    pub fn observe(self: *RootCache, allocator: std.mem.Allocator, root: ?u256, timestamp: u64) !void {
        if (root) |value| try self.valid.put(allocator, value, timestamp);
        self.latest_valid_timestamp = timestamp;
        self.prune();
    }

    fn prune(self: *RootCache) void {
        if (self.latest_valid_timestamp <= ROOT_EXPIRATION_WINDOW) return;
        const oldest = self.latest_valid_timestamp - ROOT_EXPIRATION_WINDOW;
        var index = self.valid.count();
        while (index > 0) {
            index -= 1;
            if (self.valid.values()[index] < oldest) self.valid.swapRemoveAt(index);
        }
    }

    pub fn contains(self: *const RootCache, root: u256) bool {
        return self.valid.contains(root);
    }

    pub fn count(self: *const RootCache) usize {
        return self.valid.count();
    }
};

/// Why the builder skips a PBH transaction.
pub const Rejection = enum {
    /// It does not fit in the verified blockspace.
    verified_gas_limit,
    /// One of its nullifier hashes was already used in this block.
    duplicate_nullifier,
};

pub const Admission = union(enum) {
    admitted,
    rejected: Rejection,
};

pub const BlockSpaceError = error{
    /// The capacity is a percentage above 100.
    InvalidCapacity,
    /// Reserving nullifier-spend gas would take the block gas limit below zero.
    BlockGasExhausted,
    /// Cumulative gas used does not fit in 64 bits.
    GasOverflow,
};

/// Gas and nullifier accounting of one block under construction.
pub const BlockSpace = struct {
    /// `capacity * block_gas_limit / 100`, fixed when the block opens.
    verified_gas_limit: u64,
    /// Block gas limit minus the gas reserved for `spendNullifierHashes`.
    effective_gas_limit: u64,
    cumulative_gas_used: u64 = 0,
    /// Nullifier hashes of this block's PBH transactions, in insertion order.
    spent: std.AutoArrayHashMapUnmanaged(u256, void) = .empty,

    pub fn init(block_gas_limit: u64, capacity_percent: u8) BlockSpaceError!BlockSpace {
        if (capacity_percent > 100) return error.InvalidCapacity;
        const verified: u128 = @as(u128, capacity_percent) * block_gas_limit / 100;
        return .{ .verified_gas_limit = @intCast(verified), .effective_gas_limit = block_gas_limit };
    }

    pub fn deinit(self: *BlockSpace, allocator: std.mem.Allocator) void {
        self.spent.deinit(allocator);
        self.spent = .empty;
    }

    /// True when a transaction with `tx_gas_limit` still fits under the effective gas limit.
    pub fn fits(self: *const BlockSpace, tx_gas_limit: u64) bool {
        return @as(u128, self.cumulative_gas_used) + tx_gas_limit <= self.effective_gas_limit;
    }

    /// Check a PBH transaction before execution. Hashes are recorded in order up to the
    /// first duplicate, as the builder's `HashSet::insert` short-circuit does, so a
    /// rejected transaction's earlier hashes still count as used in this block.
    pub fn admitPbh(
        self: *BlockSpace,
        allocator: std.mem.Allocator,
        tx_gas_limit: u64,
        nullifier_hashes: []const u256,
    ) error{OutOfMemory}!Admission {
        if (@as(u128, self.cumulative_gas_used) + tx_gas_limit > self.verified_gas_limit) {
            return .{ .rejected = .verified_gas_limit };
        }
        for (nullifier_hashes) |hash| {
            const slot = try self.spent.getOrPut(allocator, hash);
            if (slot.found_existing) return .{ .rejected = .duplicate_nullifier };
        }
        return .admitted;
    }

    /// After an admitted PBH transaction with `payload_count` payloads executes:
    /// reserve its share of the `spendNullifierHashes` gas. The fixed part is
    /// reserved when the set holds exactly this transaction's hashes.
    pub fn reserveSpendGas(self: *BlockSpace, payload_count: usize) BlockSpaceError!void {
        var reserve: u64 = COLD_SSTORE_GAS *| @as(u64, @intCast(payload_count));
        if (self.spent.count() == payload_count) reserve +|= FIXED_GAS;
        if (reserve > self.effective_gas_limit) return error.BlockGasExhausted;
        self.effective_gas_limit -= reserve;
    }

    /// Account the gas an included transaction used.
    pub fn commit(self: *BlockSpace, gas_used: u64) BlockSpaceError!void {
        self.cumulative_gas_used = std.math.add(u64, self.cumulative_gas_used, gas_used) catch {
            return error.GasOverflow;
        };
    }

    /// Nullifier hashes the builder must spend at the end of the block.
    pub fn spentHashes(self: *const BlockSpace) []const u256 {
        return self.spent.keys();
    }

    /// Roll back speculative nullifier insertions made for a transaction that failed to execute.
    pub fn rollbackSpentTo(self: *BlockSpace, prev_count: usize) void {
        if (prev_count < self.spent.count()) {
            self.spent.shrinkRetainingCapacity(prev_count);
        }
    }

    /// Gas limit of the block's `spendNullifierHashes` transaction, or null when none is due.
    pub fn spendGasLimit(self: *const BlockSpace) ?u64 {
        if (self.spent.count() == 0) return null;
        return dynGasLimit(self.spent.count());
    }
};

const testing = std.testing;

test "World ID root cache keeps roots for seven days after the last observation" {
    // world-chain `root.rs` `test_validate_root`.
    var cache = RootCache{};
    defer cache.deinit(testing.allocator);
    const t0: u64 = 1_000_000_000;
    try cache.observe(testing.allocator, 1, t0);
    try testing.expect(cache.contains(1));
    try cache.observe(testing.allocator, 2, t0 + 604_800 + 1);
    try testing.expect(cache.contains(2));
    try testing.expect(!cache.contains(1));
    try cache.observe(testing.allocator, 3, t0 + 604_800 + 604_800);
    try testing.expect(cache.contains(3));
    try testing.expect(cache.contains(2));
    try testing.expect(!cache.contains(1));
    try testing.expectEqual(@as(usize, 2), cache.count());
}

test "World ID root cache refreshes a repeated root and ignores an empty slot" {
    // world-chain `root.rs` `test_repeated_root_is_stored_once_and_refreshes_expiration`.
    var cache = RootCache{};
    defer cache.deinit(testing.allocator);
    const t0: u64 = 1_000_000_000;
    try cache.observe(testing.allocator, 1, t0);
    try cache.observe(testing.allocator, 1, t0 + ROOT_EXPIRATION_WINDOW);
    try testing.expectEqual(@as(usize, 1), cache.count());
    try cache.observe(testing.allocator, 2, t0 + ROOT_EXPIRATION_WINDOW + 1);
    try testing.expect(cache.contains(1));
    try testing.expect(cache.contains(2));
    // A block that reads no root still advances the clock and expires old roots.
    try cache.observe(testing.allocator, null, t0 + 3 * ROOT_EXPIRATION_WINDOW);
    try testing.expectEqual(@as(usize, 0), cache.count());
    try testing.expectEqual(t0 + 3 * ROOT_EXPIRATION_WINDOW, cache.latest_valid_timestamp);
    // Before one full window has elapsed since the epoch nothing is pruned.
    var early = RootCache{};
    defer early.deinit(testing.allocator);
    try early.observe(testing.allocator, 9, 5);
    try early.observe(testing.allocator, null, ROOT_EXPIRATION_WINDOW);
    try testing.expect(early.contains(9));
}

test "Verified blockspace caps PBH gas at the capacity share of the block" {
    var space = try BlockSpace.init(100_000_000, DEFAULT_VERIFIED_BLOCKSPACE_CAPACITY);
    defer space.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 70_000_000), space.verified_gas_limit);
    try testing.expectEqual(Admission.admitted, try space.admitPbh(testing.allocator, 15_000_000, &.{ 1, 2 }));
    try space.reserveSpendGas(2);
    // First PBH transaction: fixed 100,000 plus 20,000 per payload.
    try testing.expectEqual(@as(u64, 100_000_000 - 140_000), space.effective_gas_limit);
    try space.commit(60_000_000);
    // 60M used + 15M limit exceeds the 70M verified share, though the block has room.
    try testing.expectEqual(
        Admission{ .rejected = .verified_gas_limit },
        try space.admitPbh(testing.allocator, 15_000_000, &.{3}),
    );
    try testing.expect(space.fits(15_000_000));
    try testing.expectEqual(Admission.admitted, try space.admitPbh(testing.allocator, 10_000_000, &.{3}));
    try space.reserveSpendGas(1);
    try testing.expectEqual(@as(u64, 100_000_000 - 160_000), space.effective_gas_limit);
    try testing.expectEqualSlices(u256, &.{ 1, 2, 3 }, space.spentHashes());
    try testing.expectEqual(@as(?u64, 160_000), space.spendGasLimit());
    try testing.expect(!space.fits(40_000_000));
    try testing.expect(space.fits(39_840_000));
    try testing.expectError(error.GasOverflow, space.commit(std.math.maxInt(u64)));
}

test "Verified blockspace rejects nullifier reuse inside a block" {
    var space = try BlockSpace.init(30_000_000, 100);
    defer space.deinit(testing.allocator);
    try testing.expect(space.spendGasLimit() == null);
    try testing.expectEqual(Admission.admitted, try space.admitPbh(testing.allocator, 1_000_000, &.{7}));
    try space.reserveSpendGas(1);
    // Hash 8 is recorded before the duplicate 7 stops the scan; 9 is never reached.
    try testing.expectEqual(
        Admission{ .rejected = .duplicate_nullifier },
        try space.admitPbh(testing.allocator, 1_000_000, &.{ 8, 7, 9 }),
    );
    try testing.expectEqualSlices(u256, &.{ 7, 8 }, space.spentHashes());
    try testing.expectEqual(@as(?u64, 140_000), space.spendGasLimit());

    try testing.expectError(error.InvalidCapacity, BlockSpace.init(30_000_000, 101));
    var closed = try BlockSpace.init(30_000_000, 0);
    defer closed.deinit(testing.allocator);
    try testing.expectEqual(
        Admission{ .rejected = .verified_gas_limit },
        try closed.admitPbh(testing.allocator, 21_000, &.{1}),
    );
    var tiny = try BlockSpace.init(110_000, 100);
    defer tiny.deinit(testing.allocator);
    try testing.expectEqual(Admission.admitted, try tiny.admitPbh(testing.allocator, 21_000, &.{1}));
    try testing.expectError(error.BlockGasExhausted, tiny.reserveSpendGas(1));
    try testing.expectEqual(@as(u64, 100_000), dynGasLimit(0));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), dynGasLimit(std.math.maxInt(u64)));
}
