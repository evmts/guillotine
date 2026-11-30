//! Value types of the ArbOS state model: retryable tickets, L2->L1 sends, block
//! statistics, the aggregator table, and the L2->L1 leaf hash.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const chain_config = @import("chain_config.zig");

pub const RetryableStatus = enum(u8) {
    pending,
    redeemed,
    cancelled,
};

pub const RetryableTicket = struct {
    ticket_id: [32]u8,
    from: Address,
    to: ?Address,
    call_value: u256,
    call_data: []const u8,
    beneficiary: Address,
    timeout: u64,
    status: RetryableStatus = .pending,
    redeem_attempts: u64 = 0,
};

pub const L2ToL1Send = struct {
    position: u64,
    caller: Address,
    destination: Address,
    arb_block_num: u64,
    eth_block_num: u64,
    timestamp: u64,
    callvalue: u256,
    data: []const u8,
    leaf_hash: [32]u8,
};

pub const BlockStatistics = struct {
    num_accounts: u64 = 0,
    total_storage_bytes: u64 = 0,
    total_gas_spent: u64 = 0,
    num_transactions: u64 = 0,
    num_contracts: u64 = 0,
};

/// Result of `ArbAggregator.getPreferredAggregator`.
pub const PreferredAggregator = struct { address: Address, is_default: bool };

/// A retry transaction requested through `ArbRetryableTx.redeem`.
pub const ScheduledRedeem = struct {
    ticket_id: [32]u8,
    retry_tx_hash: [32]u8,
    /// Gas donated by the redeemer.
    gas: u64,
    /// Receives the refund for gas the retry does not use.
    refund_to: Address,
};

/// Batch poster / aggregator configuration read by ArbAggregator.
pub const AggregatorTable = struct {
    default_aggregator: Address = chain_config.BATCH_POSTER_ADDRESS,
    default_fee_collector: Address = chain_config.L1_PRICER_FUNDS_POOL_ADDRESS,
    preferred: std.AutoHashMapUnmanaged([20]u8, Address) = .empty,
    collectors: std.AutoHashMapUnmanaged([20]u8, Address) = .empty,
    tx_base_fees: std.AutoHashMapUnmanaged([20]u8, u256) = .empty,

    pub fn deinit(self: *AggregatorTable, allocator: std.mem.Allocator) void {
        self.preferred.deinit(allocator);
        self.collectors.deinit(allocator);
        self.tx_base_fees.deinit(allocator);
    }

    pub fn setPreferred(self: *AggregatorTable, allocator: std.mem.Allocator, user: Address, agg: Address) !void {
        try self.preferred.put(allocator, user.bytes, agg);
    }

    pub fn getPreferred(self: *const AggregatorTable, user: Address) PreferredAggregator {
        const agg = self.preferred.get(user.bytes) orelse self.default_aggregator;
        return .{ .address = agg, .is_default = agg.equals(self.default_aggregator) };
    }

    pub fn setFeeCollector(self: *AggregatorTable, allocator: std.mem.Allocator, poster: Address, to: Address) !void {
        try self.collectors.put(allocator, poster.bytes, to);
    }

    pub fn getFeeCollector(self: *const AggregatorTable, poster: Address) Address {
        return self.collectors.get(poster.bytes) orelse self.default_fee_collector;
    }

    pub fn setTxBaseFee(self: *AggregatorTable, allocator: std.mem.Allocator, agg: Address, fee: u256) !void {
        try self.tx_base_fees.put(allocator, agg.bytes, fee);
    }

    pub fn getTxBaseFee(self: *const AggregatorTable, agg: Address) u256 {
        return self.tx_base_fees.get(agg.bytes) orelse 0;
    }
};

/// Nitro `ArbSys.SendTxToL1` leaf: keccak256 of the packed send fields.
pub fn l2ToL1LeafHash(
    caller: Address,
    destination: Address,
    arb_block_num: u64,
    eth_block_num: u64,
    timestamp: u64,
    callvalue: u256,
    data: []const u8,
) [32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    hasher.update(&caller.bytes);
    hasher.update(&destination.bytes);
    // Nitro `ArbSys.SendTxToL1` hashes every number as a 32-byte big-endian word.
    var word: [32]u8 = undefined;
    for ([_]u256{ arb_block_num, eth_block_num, timestamp, callvalue }) |number| {
        std.mem.writeInt(u256, &word, number, .big);
        hasher.update(&word);
    }
    hasher.update(data);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const ArbOsState = @import("arbos_state.zig").ArbOsState;

test "AggregatorTable defaults and overrides" {
    var table = AggregatorTable{};
    defer table.deinit(testing.allocator);
    const user = Address.fromU256(0xA11CE);
    const custom = Address.fromU256(0xA66);
    try testing.expect(table.getPreferred(user).is_default);
    try table.setPreferred(testing.allocator, user, custom);
    try testing.expect(table.getPreferred(user).address.equals(custom));
    try testing.expect(!table.getPreferred(user).is_default);
    try testing.expect(table.getFeeCollector(custom).equals(chain_config.L1_PRICER_FUNDS_POOL_ADDRESS));
    try table.setFeeCollector(testing.allocator, custom, user);
    try testing.expect(table.getFeeCollector(custom).equals(user));
    try testing.expectEqual(@as(u256, 0), table.getTxBaseFee(custom));
    try table.setTxBaseFee(testing.allocator, custom, 77);
    try testing.expectEqual(@as(u256, 77), table.getTxBaseFee(custom));
}

test "ArbOsState L2->L1 sends and block hash window" {
    var state = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer state.deinit();
    state.l2_block_number = 300;
    const h299: [32]u8 = @splat(0x99);
    try state.setBlockHash(299, h299);
    try testing.expectEqualSlices(u8, &h299, &state.getBlockHash(299).?);
    try testing.expect(state.getBlockHash(300) == null);
    try testing.expect(state.getBlockHash(298) == null); // in the window, never recorded
    const h44: [32]u8 = @splat(0x44);
    try state.setBlockHash(43, h44);
    try state.setBlockHash(44, h44);
    try testing.expect(state.getBlockHash(43) == null); // > 256 blocks old
    try testing.expectEqualSlices(u8, &h44, &state.getBlockHash(44).?); // exactly 256 blocks old

    const snap = try state.snapshot();
    const send = try state.recordL2ToL1Send(Address.fromU256(1), Address.fromU256(2), 1000, "msg");
    try testing.expectEqual(@as(u64, 0), send.position);
    try testing.expectEqual(@as(usize, 1), state.l2_to_l1_sends.items.len);
    state.rollback(snap);
    try testing.expectEqual(@as(usize, 0), state.l2_to_l1_sends.items.len);
}
