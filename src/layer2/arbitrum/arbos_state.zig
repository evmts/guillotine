//! Deterministic ArbOS state model with call-level snapshot/rollback journal.
//!
//! Tracks L1/L2 pricing state, block numbers and hashes, ArbAddressTable registry,
//! ArbRetryableTx ticket lifecycle, L2->L1 outbox sends, aggregator configuration,
//! and ArbStatistics counters. Every mutating operation appends an undo entry while
//! a snapshot is open so reverted EVM calls roll back ArbOS state atomically.

const std = @import("std");
const invariant = @import("../invariant.zig");
const primitives = @import("voltaire");
const Address = primitives.Address;
const chain_config = @import("chain_config.zig");
const abi = @import("abi.zig");
const types = @import("arbos_types.zig");

pub const ArbitrumConfig = chain_config.ArbitrumConfig;
pub const ArbOsVersion = chain_config.ArbOsVersion;

pub const RetryableStatus = types.RetryableStatus;
pub const RetryableTicket = types.RetryableTicket;
pub const L2ToL1Send = types.L2ToL1Send;
pub const BlockStatistics = types.BlockStatistics;
pub const ScheduledRedeem = types.ScheduledRedeem;
pub const PreferredAggregator = types.PreferredAggregator;

const RetryableMetaBackup = struct {
    ticket_id: [32]u8,
    timeout: u64,
    status: RetryableStatus,
    redeem_attempts: u64,
    prev_redeem_nonce: u64,
};

const ScalarBackup = struct {
    l1_base_fee_estimate: u256,
    l1_block_number: u64,
    l2_block_number: u64,
    timestamp: u64,
    l2_base_fee: u256,
    gas_backlog: u64,
    storage_gas_available: u256,
    stats: BlockStatistics,
};

const UndoEntry = union(enum) {
    address_table_pop,
    l2_to_l1_pop,
    scheduled_redeem_pop,
    scheduled_redeem_push_front: ScheduledRedeem,
    retryable_remove: [32]u8,
    retryable_restore: RetryableMetaBackup,
    donated_retry_gas_restore: u64,
    scalars_restore: ScalarBackup,
};

pub const ArbOsError = error{
    OutOfMemory,
    TicketAlreadyExists,
    NoTicketWithID,
    KeepaliveTooEarly,
    UnauthorizedCancel,
    IndexOutOfBounds,
    AddressNotRegistered,
};

/// State of ArbOS across blocks and transactions on an Arbitrum L2 chain.
pub const ArbOsState = struct {
    allocator: std.mem.Allocator,
    config: ArbitrumConfig,

    // Block & L1 context
    l2_block_number: u64 = 1,
    l1_block_number: u64 = 1,
    timestamp: u64 = 1_700_000_000,
    block_hashes: std.AutoHashMapUnmanaged(u64, [32]u8) = .empty,

    // Pricing & gas accounting parameters
    l1_base_fee_estimate: u256 = 20_000_000_000, // 20 gwei default
    l1_base_fee_inertia: u64 = 10,
    l1_reward_rate: u64 = 0,
    l1_reward_recipient: Address = chain_config.L1_PRICER_FUNDS_POOL_ADDRESS,
    l2_base_fee: u256 = 100_000_000, // 0.1 gwei default
    min_l2_base_fee: u256 = 10_000_000, // 0.01 gwei floor
    speed_limit_per_second: u64 = 7_000_000,
    gas_pool_max: u64 = 32_000_000,
    max_tx_gas_limit: u64 = 32_000_000,
    /// Nitro `GasBacklog`: gas used beyond what the speed limit has drained.
    gas_backlog: u64 = 0,
    /// Nitro `PricingInertia` (initial value 102).
    pricing_inertia: u64 = 102,
    /// Nitro `BacklogTolerance` in seconds of speed limit (initial value 10).
    backlog_tolerance: u64 = 10,
    storage_gas_available: u256 = 0,
    /// Nitro Brotli compression level for L1 poster data pricing (0 on Arbitrum One/Nova).
    brotli_compression_level: u32 = 0,

    // Per-transaction execution context
    current_tx_l1_gas_fees: u256 = 0,
    current_redeemer: Address = Address.fromU256(0),
    tx_caller_aliased: bool = false,
    in_system_tx: bool = false,
    active_retry_ticket: ?[32]u8 = null,
    current_tx_donated_retry_gas: u64 = 0,

    /// Batch poster / aggregator configuration (ArbAggregator).
    aggregators: types.AggregatorTable = .{},
    /// Nitro `NetworkFeeAccount`: receives L2 execution fees and retryable submission
    /// fees. Set by the chain owner; zero until configured.
    network_fee_account: Address = Address.fromU256(0),

    // ArbAddressTable storage
    address_list: std.ArrayList(Address) = .empty,
    address_index: std.AutoHashMapUnmanaged([20]u8, u64) = .empty,

    // ArbRetryableTx storage
    retryables: std.AutoHashMapUnmanaged([32]u8, RetryableTicket) = .empty,
    redeem_nonce: u64 = 0,
    /// Redeems scheduled by `ArbRetryableTx.redeem`, in order. The transaction host
    /// drains them and runs one retry (0x68) transaction each.
    scheduled_redeems: std.ArrayList(ScheduledRedeem) = .empty,

    // L2 -> L1 outbox
    l2_to_l1_sends: std.ArrayList(L2ToL1Send) = .empty,

    // ArbStatistics counters
    stats: BlockStatistics = .{},

    // Call-frame undo journal
    undo_log: std.ArrayList(UndoEntry) = .empty,
    snapshot_marks: std.ArrayList(usize) = .empty,

    pub fn init(allocator: std.mem.Allocator, config: ArbitrumConfig) ArbOsState {
        const min_base = config.chain.minL2BaseFee();
        const max_block_gas = config.chain.maxPerBlockGasLimit();
        return .{
            .allocator = allocator,
            .config = config,
            .min_l2_base_fee = min_base,
            .l2_base_fee = min_base * 10,
            .speed_limit_per_second = config.chain.speedLimitPerSecond(),
            .gas_pool_max = max_block_gas,
            .max_tx_gas_limit = config.chain.maxTxGasLimit(),
        };
    }

    pub fn deinit(self: *ArbOsState) void {
        self.block_hashes.deinit(self.allocator);
        self.aggregators.deinit(self.allocator);
        self.address_list.deinit(self.allocator);
        self.address_index.deinit(self.allocator);
        var ticket_it = self.retryables.valueIterator();
        while (ticket_it.next()) |ticket| {
            if (ticket.call_data.len > 0) self.allocator.free(ticket.call_data);
        }
        self.retryables.deinit(self.allocator);
        self.scheduled_redeems.deinit(self.allocator);
        for (self.l2_to_l1_sends.items) |send| {
            if (send.data.len > 0) self.allocator.free(send.data);
        }
        self.l2_to_l1_sends.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        self.snapshot_marks.deinit(self.allocator);
    }

    /// Open a snapshot for a nested call or transaction boundary.
    pub fn snapshot(self: *ArbOsState) error{OutOfMemory}!usize {
        const mark = self.undo_log.items.len;
        try self.snapshot_marks.append(self.allocator, mark);
        invariant.assert(self.snapshot_marks.items.len > 0, "ArbOsState.snapshot: marks stack empty after append");
        return self.snapshot_marks.items.len - 1;
    }

    /// Commit snapshot `id` and any nested snapshots above it.
    pub fn commit(self: *ArbOsState, id: usize) void {
        if (id >= self.snapshot_marks.items.len) return;
        self.snapshot_marks.shrinkRetainingCapacity(id);
        if (self.snapshot_marks.items.len == 0) {
            self.undo_log.clearRetainingCapacity();
        }
        invariant.assert(self.snapshot_marks.items.len == id, "ArbOsState.commit: snapshot_marks length mismatch");
        invariant.assert(
            self.snapshot_marks.items.len > 0 or self.undo_log.items.len == 0,
            "ArbOsState.commit: undo_log non-empty at depth 0",
        );
    }

    /// Roll back all mutations recorded since snapshot `id` (infallible, zero allocations).
    pub fn rollback(self: *ArbOsState, id: usize) void {
        if (id >= self.snapshot_marks.items.len) return;
        const target_len = self.snapshot_marks.items[id];
        invariant.assert(target_len <= self.undo_log.items.len, "ArbOsState.rollback: target_len exceeds undo_log");
        while (self.undo_log.items.len > target_len) {
            const entry = self.undo_log.pop() orelse break;
            self.applyUndo(entry);
        }
        self.snapshot_marks.shrinkRetainingCapacity(id);
        if (self.snapshot_marks.items.len == 0) {
            self.undo_log.clearRetainingCapacity();
        }
        invariant.assert(
            self.undo_log.items.len == target_len or self.snapshot_marks.items.len == 0,
            "ArbOsState.rollback: undo_log not restored to target_len",
        );
    }

    fn applyUndo(self: *ArbOsState, entry: UndoEntry) void {
        switch (entry) {
            .address_table_pop => {
                if (self.address_list.pop()) |addr| {
                    _ = self.address_index.remove(addr.bytes);
                }
            },
            .l2_to_l1_pop => {
                if (self.l2_to_l1_sends.pop()) |send| {
                    if (send.data.len > 0) self.allocator.free(send.data);
                }
            },
            .scheduled_redeem_pop => _ = self.scheduled_redeems.pop(),
            .scheduled_redeem_push_front => |item| {
                // Capacity was already held by `scheduled_redeems` before popping.
                self.scheduled_redeems.insertAssumeCapacity(0, item);
            },
            .retryable_remove => |ticket_id| {
                if (self.retryables.fetchRemove(ticket_id)) |kv| {
                    if (kv.value.call_data.len > 0) self.allocator.free(kv.value.call_data);
                }
            },
            .retryable_restore => |backup| {
                if (self.retryables.getPtr(backup.ticket_id)) |ticket| {
                    ticket.timeout = backup.timeout;
                    ticket.status = backup.status;
                    ticket.redeem_attempts = backup.redeem_attempts;
                }
                self.redeem_nonce = backup.prev_redeem_nonce;
            },
            .donated_retry_gas_restore => |prev| self.current_tx_donated_retry_gas = prev,
            .scalars_restore => |backup| {
                self.l1_base_fee_estimate = backup.l1_base_fee_estimate;
                self.l1_block_number = backup.l1_block_number;
                self.l2_block_number = backup.l2_block_number;
                self.timestamp = backup.timestamp;
                self.l2_base_fee = backup.l2_base_fee;
                self.gas_backlog = backup.gas_backlog;
                self.storage_gas_available = backup.storage_gas_available;
                self.stats = backup.stats;
            },
        }
    }

    pub fn recordScalarUndo(self: *ArbOsState) error{OutOfMemory}!void {
        try self.recordUndo(.{ .scalars_restore = .{
            .l1_base_fee_estimate = self.l1_base_fee_estimate,
            .l1_block_number = self.l1_block_number,
            .l2_block_number = self.l2_block_number,
            .timestamp = self.timestamp,
            .l2_base_fee = self.l2_base_fee,
            .gas_backlog = self.gas_backlog,
            .storage_gas_available = self.storage_gas_available,
            .stats = self.stats,
        } });
    }

    pub fn addDonatedRetryGas(self: *ArbOsState, donated: u64) error{OutOfMemory}!void {
        if (donated == 0) return;
        try self.recordUndo(.{ .donated_retry_gas_restore = self.current_tx_donated_retry_gas });
        self.current_tx_donated_retry_gas +|= donated;
    }

    pub fn popScheduledRedeem(self: *ArbOsState) error{OutOfMemory}!?ScheduledRedeem {
        if (self.scheduled_redeems.items.len == 0) return null;
        try self.recordUndo(.{ .scheduled_redeem_push_front = self.scheduled_redeems.items[0] });
        return self.scheduled_redeems.orderedRemove(0);
    }

    fn recordTicketUndo(self: *ArbOsState, ticket: *const RetryableTicket) error{OutOfMemory}!void {
        try self.recordUndo(.{ .retryable_restore = .{
            .ticket_id = ticket.ticket_id,
            .timeout = ticket.timeout,
            .status = ticket.status,
            .redeem_attempts = ticket.redeem_attempts,
            .prev_redeem_nonce = self.redeem_nonce,
        } });
    }

    fn recordUndo(self: *ArbOsState, entry: UndoEntry) error{OutOfMemory}!void {
        if (self.snapshot_marks.items.len == 0) return;
        try self.undo_log.append(self.allocator, entry);
    }

    // -----------------------------------------------------------------------
    // Block Hashes
    // -----------------------------------------------------------------------

    pub fn setBlockHash(self: *ArbOsState, block_number: u64, hash: [32]u8) error{OutOfMemory}!void {
        try self.block_hashes.put(self.allocator, block_number, hash);
    }

    /// Look up an L2 block hash within the valid 256-block lookback window. Null when the
    /// block is out of the window or its hash was never recorded with `setBlockHash`:
    /// the caller (`ArbSys.arbBlockHash`) reverts rather than report an invented hash.
    pub fn getBlockHash(self: *const ArbOsState, block_number: u64) ?[32]u8 {
        if (block_number >= self.l2_block_number) return null;
        if (self.l2_block_number - block_number > 256) return null;
        return self.block_hashes.get(block_number);
    }

    // -----------------------------------------------------------------------
    // ArbAddressTable
    // -----------------------------------------------------------------------

    pub fn addressExists(self: *const ArbOsState, addr: Address) bool {
        return self.address_index.contains(addr.bytes);
    }

    pub fn lookupAddress(self: *const ArbOsState, addr: Address) ?u64 {
        return self.address_index.get(addr.bytes);
    }

    pub fn lookupAddressIndex(self: *const ArbOsState, index: u64) ?Address {
        const idx = std.math.cast(usize, index) orelse return null;
        if (idx >= self.address_list.items.len) return null;
        return self.address_list.items[idx];
    }

    pub fn addressTableSize(self: *const ArbOsState) u64 {
        return @intCast(self.address_list.items.len);
    }

    pub fn registerAddress(self: *ArbOsState, addr: Address) error{OutOfMemory}!u64 {
        if (self.address_index.get(addr.bytes)) |existing| return existing;
        const idx: u64 = @intCast(self.address_list.items.len);
        try self.address_list.ensureUnusedCapacity(self.allocator, 1);
        try self.address_index.ensureUnusedCapacity(self.allocator, 1);
        try self.recordUndo(.address_table_pop);
        self.address_list.appendAssumeCapacity(addr);
        self.address_index.putAssumeCapacity(addr.bytes, idx);
        invariant.assert(
            self.address_list.items.len == self.address_index.count(),
            "ArbOsState.registerAddress: address_list and address_index out of sync",
        );
        return idx;
    }

    // -----------------------------------------------------------------------
    // L2 -> L1 Outbox
    // -----------------------------------------------------------------------

    pub fn recordL2ToL1Send(
        self: *ArbOsState,
        caller: Address,
        destination: Address,
        callvalue: u256,
        data: []const u8,
    ) error{OutOfMemory}!L2ToL1Send {
        const position: u64 = @intCast(self.l2_to_l1_sends.items.len);
        const leaf_hash = types.l2ToL1LeafHash(
            caller,
            destination,
            self.l2_block_number,
            self.l1_block_number,
            self.timestamp,
            callvalue,
            data,
        );
        const owned_data: []const u8 = if (data.len > 0) try self.allocator.dupe(u8, data) else &.{};
        errdefer if (owned_data.len > 0) self.allocator.free(owned_data);
        try self.l2_to_l1_sends.ensureUnusedCapacity(self.allocator, 1);
        try self.recordUndo(.l2_to_l1_pop);
        const entry = L2ToL1Send{
            .position = position,
            .caller = caller,
            .destination = destination,
            .arb_block_num = self.l2_block_number,
            .eth_block_num = self.l1_block_number,
            .timestamp = self.timestamp,
            .callvalue = callvalue,
            .data = owned_data,
            .leaf_hash = leaf_hash,
        };
        self.l2_to_l1_sends.appendAssumeCapacity(entry);
        invariant.assert(
            self.l2_to_l1_sends.items.len == position + 1,
            "ArbOsState.recordL2ToL1Send: outbox length mismatch",
        );
        return entry;
    }

    // -----------------------------------------------------------------------
    // ArbRetryableTx Ticket Table
    // -----------------------------------------------------------------------

    pub fn submitRetryable(
        self: *ArbOsState,
        ticket_id: [32]u8,
        from: Address,
        to: ?Address,
        call_value: u256,
        call_data: []const u8,
        beneficiary: Address,
    ) ArbOsError!*const RetryableTicket {
        if (self.retryables.contains(ticket_id)) return error.TicketAlreadyExists;
        const owned: []const u8 = if (call_data.len > 0) try self.allocator.dupe(u8, call_data) else &.{};
        errdefer if (owned.len > 0) self.allocator.free(owned);
        try self.retryables.ensureUnusedCapacity(self.allocator, 1);
        try self.recordUndo(.{ .retryable_remove = ticket_id });
        const timeout = self.timestamp +| chain_config.RETRYABLE_LIFETIME_SECONDS;
        self.retryables.putAssumeCapacity(ticket_id, .{
            .ticket_id = ticket_id,
            .from = from,
            .to = to,
            .call_value = call_value,
            .call_data = owned,
            .beneficiary = beneficiary,
            .timeout = timeout,
            .status = .pending,
            .redeem_attempts = 0,
        });
        return self.retryables.getPtr(ticket_id) orelse return error.NoTicketWithID;
    }

    pub fn getActiveTicket(self: *const ArbOsState, ticket_id: [32]u8) ?*const RetryableTicket {
        const ticket = self.retryables.getPtr(ticket_id) orelse return null;
        if (ticket.status != .pending) return null;
        if (self.timestamp >= ticket.timeout) return null;
        return ticket;
    }

    pub fn keepaliveRetryable(self: *ArbOsState, ticket_id: [32]u8) ArbOsError!u64 {
        const ticket = self.retryables.getPtr(ticket_id) orelse return error.NoTicketWithID;
        if (ticket.status != .pending or self.timestamp >= ticket.timeout) return error.NoTicketWithID;
        const lifetime = chain_config.RETRYABLE_LIFETIME_SECONDS;
        const max_timeout = self.timestamp +| (2 * lifetime);
        const new_timeout = ticket.timeout +| lifetime;
        if (new_timeout > max_timeout) return error.KeepaliveTooEarly;
        try self.recordTicketUndo(ticket);
        ticket.timeout = new_timeout;
        return new_timeout;
    }

    /// Schedule a redeem attempt and return the retry transaction's hash. The ticket
    /// stays active: Nitro deletes it only when the retry transaction succeeds
    /// (`completeRetryable`).
    pub fn redeemRetryable(
        self: *ArbOsState,
        ticket_id: [32]u8,
        gas: u64,
        refund_to: Address,
    ) ArbOsError![32]u8 {
        const ticket = self.retryables.getPtr(ticket_id) orelse return error.NoTicketWithID;
        if (ticket.status != .pending or self.timestamp >= ticket.timeout) return error.NoTicketWithID;
        try self.scheduled_redeems.ensureUnusedCapacity(self.allocator, 1);
        try self.recordTicketUndo(ticket);
        try self.recordUndo(.scheduled_redeem_pop);
        const seq = self.redeem_nonce;
        self.redeem_nonce +%= 1;
        ticket.redeem_attempts += 1;
        var hash_input: [40]u8 = undefined;
        @memcpy(hash_input[0..32], &ticket_id);
        std.mem.writeInt(u64, hash_input[32..40], seq, .big);
        const retry_tx_hash = abi.keccak256(&hash_input);
        self.scheduled_redeems.appendAssumeCapacity(.{
            .ticket_id = ticket_id,
            .retry_tx_hash = retry_tx_hash,
            .gas = gas,
            .refund_to = refund_to,
        });
        return retry_tx_hash;
    }

    /// A retry transaction succeeded: the ticket is consumed (Nitro `DeleteRetryable`).
    pub fn completeRetryable(self: *ArbOsState, ticket_id: [32]u8) ArbOsError!void {
        const ticket = self.retryables.getPtr(ticket_id) orelse return error.NoTicketWithID;
        if (ticket.status != .pending) return error.NoTicketWithID;
        try self.recordTicketUndo(ticket);
        ticket.status = .redeemed;
    }

    pub fn cancelRetryable(self: *ArbOsState, ticket_id: [32]u8, caller: Address) ArbOsError!u256 {
        const ticket = self.retryables.getPtr(ticket_id) orelse return error.NoTicketWithID;
        if (ticket.status != .pending or self.timestamp >= ticket.timeout) return error.NoTicketWithID;
        if (!caller.equals(ticket.beneficiary)) return error.UnauthorizedCancel;
        try self.recordTicketUndo(ticket);
        ticket.status = .cancelled;
        return ticket.call_value;
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "ArbOsState address table register, lookup, and snapshot rollback" {
    var state = ArbOsState.init(testing.allocator, ArbitrumConfig.ARBITRUM_ONE);
    defer state.deinit();

    const alice = Address.fromU256(0xA11CE);
    const bob = Address.fromU256(0xB0B);

    const idx0 = try state.registerAddress(alice);
    try testing.expectEqual(@as(u64, 0), idx0);
    try testing.expect(state.addressExists(alice));
    try testing.expectEqual(@as(u64, 0), try state.registerAddress(alice)); // idempotent

    const snap = try state.snapshot();
    const idx1 = try state.registerAddress(bob);
    try testing.expectEqual(@as(u64, 1), idx1);
    try testing.expectEqual(@as(u64, 2), state.addressTableSize());

    state.rollback(snap);
    try testing.expectEqual(@as(u64, 1), state.addressTableSize());
    try testing.expect(!state.addressExists(bob));
    try testing.expect(state.lookupAddressIndex(0).?.equals(alice));
}

test "ArbOsState retryable lifecycle: submit, keepalive, redeem, cancel, rollback" {
    var state = ArbOsState.init(testing.allocator, ArbitrumConfig.ARBITRUM_SEPOLIA);
    defer state.deinit();

    const ticket_id: [32]u8 = @splat(0x42);
    const from = Address.fromU256(0x1111);
    const to = Address.fromU256(0x2222);
    const beneficiary = Address.fromU256(0x3333);

    const created = try state.submitRetryable(ticket_id, from, to, 500, "hello", beneficiary);
    const initial_timeout = created.timeout;
    try testing.expectEqual(state.timestamp + chain_config.RETRYABLE_LIFETIME_SECONDS, initial_timeout);

    // Nitro `Keepalive`: allowed while timeout <= now + lifetime, so a fresh ticket extends once.
    const extended = try state.keepaliveRetryable(ticket_id);
    try testing.expectEqual(initial_timeout + chain_config.RETRYABLE_LIFETIME_SECONDS, extended);
    // The timeout is now now + 2 * lifetime: a second keepalive is too far into the future.
    try testing.expectError(error.KeepaliveTooEarly, state.keepaliveRetryable(ticket_id));
    // One lifetime later the window opens again.
    state.timestamp += chain_config.RETRYABLE_LIFETIME_SECONDS;
    const again = try state.keepaliveRetryable(ticket_id);
    try testing.expectEqual(extended + chain_config.RETRYABLE_LIFETIME_SECONDS, again);

    // Unauthorized cancel rejected; snapshot + cancel + rollback restores active ticket.
    try testing.expectError(error.UnauthorizedCancel, state.cancelRetryable(ticket_id, from));
    const snap = try state.snapshot();
    const refund = try state.cancelRetryable(ticket_id, beneficiary);
    try testing.expectEqual(@as(u256, 500), refund);
    try testing.expect(state.getActiveTicket(ticket_id) == null);
    state.rollback(snap);
    try testing.expect(state.getActiveTicket(ticket_id) != null);

    // A redeem schedules a retry and keeps the ticket; a successful retry consumes it.
    const redeem_hash = try state.redeemRetryable(ticket_id, 50_000, beneficiary);
    try testing.expectEqual(@as(usize, 1), state.scheduled_redeems.items.len);
    try testing.expect(!std.mem.allEqual(u8, &redeem_hash, 0));
    try testing.expect(state.getActiveTicket(ticket_id) != null);
    try state.completeRetryable(ticket_id);
    try testing.expect(state.getActiveTicket(ticket_id) == null);
    try testing.expectError(error.NoTicketWithID, state.redeemRetryable(ticket_id, 50_000, beneficiary));
}
