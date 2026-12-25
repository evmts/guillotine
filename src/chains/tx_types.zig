//! Shared transaction, block, receipt, and fee-settlement types for `ChainHost`.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`).

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const chain_spec = evm.chains.chain_spec;
pub const BaseFeeSink = chain_spec.BaseFeeSink;
pub const GasAccountingModel = chain_spec.GasAccountingModel;
pub const Address = primitives.Address;
pub const Authorization = primitives.Authorization.Authorization;

pub const fee_market_decimal_scale = 1_000_000_000_000_000_000;

pub const ACCESS_LIST_ADDRESS_COST: u64 = 2_400;
pub const ACCESS_LIST_STORAGE_KEY_COST: u64 = 1_900;
pub const AUTHORIZATION_COST: u64 = 25_000;

/// One EIP-2930 access list entry.
pub const AccessListEntry = struct {
    address: Address,
    storage_keys: []const u256 = &.{},
};

/// Block header fields observed by EVM opcodes and fee settlement.
pub const Block = struct {
    chain_id: u64,
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    coinbase: Address,
    base_fee: u256,
    /// Header difficulty. Opcode `0x44` reads it before the Merge, and at every fork on a
    /// chain whose spec sets `prevrandao_is_difficulty`.
    difficulty: u256 = 0,
    prev_randao: [32]u8 = @splat(0),
    blob_base_fee: u256 = 0,
    excess_blob_gas: u64 = 0,
    block_hashes: []const [32]u8 = &.{},
    /// Optional per-block base-fee sink override (e.g. Polygon BurntContract changes by block).
    base_fee_sink_override: ?BaseFeeSink = null,
    /// Optional priority-fee recipient other than `coinbase` (e.g. BSC credits every
    /// transaction fee to Parlia's `SystemAddress` while `COINBASE` stays the validator).
    fee_recipient_override: ?Address = null,
    /// Minimum billed fraction of the transaction gas limit for Ethermint (18 decimal places).
    min_gas_multiplier: u64 = 0,
    /// Whether Ethermint charges pre-refund gas (Titan and later).
    bill_pre_refund_gas: bool = false,
};

/// Fee fields of a user transaction.
pub const Fee = union(enum) {
    legacy: u256,
    dynamic: struct {
        max_fee_per_gas: u256,
        max_priority_fee_per_gas: u256,
    },

    pub fn cap(self: Fee) u256 {
        return switch (self) {
            .legacy => |price| price,
            .dynamic => |d| d.max_fee_per_gas,
        };
    }

    pub fn effectiveGasPrice(
        self: Fee,
        base_fee: u256,
    ) error{ GasPriceBelowBaseFee, PriorityFeeGreaterThanMaxFee }!u256 {
        return switch (self) {
            .legacy => |price| {
                if (price < base_fee) return error.GasPriceBelowBaseFee;
                return price;
            },
            .dynamic => |d| {
                if (d.max_priority_fee_per_gas > d.max_fee_per_gas) {
                    return error.PriorityFeeGreaterThanMaxFee;
                }
                if (d.max_fee_per_gas < base_fee) return error.GasPriceBelowBaseFee;
                const effective = @min(d.max_fee_per_gas, base_fee +| d.max_priority_fee_per_gas);
                evm.invariant.assert(
                    effective >= base_fee and effective <= d.max_fee_per_gas,
                    "chains Fee.effectiveGasPrice: price outside [base_fee, max_fee]",
                );
                return effective;
            },
        };
    }
};

/// Transaction type byte.
pub const TxKind = enum(u8) {
    legacy = 0x00,
    eip2930 = 0x01,
    eip1559 = 0x02,
    eip4844 = 0x03,
    eip7702 = 0x04,
};

/// User transaction envelope executed by `ChainHost`.
pub const Transaction = struct {
    kind: TxKind = .eip1559,
    sender: Address,
    to: ?Address = null,
    nonce: u64 = 0,
    gas_limit: u64,
    fee: Fee = .{ .dynamic = .{ .max_fee_per_gas = 0, .max_priority_fee_per_gas = 0 } },
    value: u256 = 0,
    input: []const u8 = &.{},
    access_list: []const AccessListEntry = &.{},
    authorization_list: []const Authorization = &.{},
    blob_hashes: []const [32]u8 = &.{},
    max_fee_per_blob_gas: ?u256 = null,
};

/// Detailed fee accounting and execution outcome returned by `ChainHost.execute`.
pub const ExecutionReceipt = struct {
    success: bool,
    gas_used: u64,
    gas_billed: u64,
    effective_gas_price: u256,
    base_fee_paid: u256,
    priority_fee_paid: u256,
    blob_fee_paid: u256 = 0,
    l1_fee_paid: u256 = 0,
    operator_fee_paid: u256 = 0,
    created_address: ?Address = null,
    output: []u8 = &.{},

    pub fn deinit(self: *ExecutionReceipt, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        self.output = &.{};
    }
};

/// Fee settlement breakdown verifying exact conservation:
/// `base_fee_paid + priority_fee_paid + refund == upfront_gas_cost`.
pub const FeeSettlement = struct {
    gas_billed: u64,
    base_fee_paid: u256,
    priority_fee_paid: u256,
    sender_refund: u256,
};

/// Compute exact fee settlement with overflow protection.
pub fn computeFeeSettlement(
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    effective_price: u256,
    accounting: GasAccountingModel,
) error{ GasUsedExceedsLimit, GasPriceBelowBaseFee, FeeOverflow }!FeeSettlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (effective_price < base_fee) return error.GasPriceBelowBaseFee;
    const billed: u64 = switch (accounting) {
        .gas_limit_upfront => gas_limit,
        .gas_used, .op_stack_l1_da, .arbitrum_2d, .cosmos_ethermint => gas_used,
    };
    const tip_per_gas = effective_price - base_fee;
    const base_paid = std.math.mul(u256, @as(u256, billed), base_fee) catch return error.FeeOverflow;
    const tip_paid = std.math.mul(u256, @as(u256, billed), tip_per_gas) catch return error.FeeOverflow;
    const refund_gas = gas_limit - billed;
    const refund = std.math.mul(u256, @as(u256, refund_gas), effective_price) catch return error.FeeOverflow;
    evm.invariant.assert(
        billed >= gas_used and billed <= gas_limit,
        "computeFeeSettlement: gas_billed outside [gas_used, gas_limit]",
    );
    evm.invariant.assert(
        @as(u512, base_paid) + tip_paid + refund == @as(u512, gas_limit) * effective_price,
        "computeFeeSettlement: wei conservation violated",
    );
    return .{
        .gas_billed = billed,
        .base_fee_paid = base_paid,
        .priority_fee_paid = tip_paid,
        .sender_refund = refund,
    };
}

/// Intrinsic gas for EIP-2930 access lists and EIP-7702 authorizations.
pub fn listIntrinsicGas(tx: Transaction) u128 {
    var gas: u128 = 0;
    for (tx.access_list) |entry| {
        gas +|= ACCESS_LIST_ADDRESS_COST;
        gas +|= @as(u128, ACCESS_LIST_STORAGE_KEY_COST) *| entry.storage_keys.len;
    }
    gas +|= @as(u128, AUTHORIZATION_COST) *| tx.authorization_list.len;
    return gas;
}

const testing = std.testing;

test "computeFeeSettlement conserves wei under gas_used and gas_limit_upfront" {
    const used = try computeFeeSettlement(100_000, 21_000, 10, 15, .gas_used);
    try testing.expectEqual(@as(u64, 21_000), used.gas_billed);
    try testing.expectEqual(@as(u256, 210_000), used.base_fee_paid);
    try testing.expectEqual(@as(u256, 105_000), used.priority_fee_paid);
    try testing.expectEqual(@as(u256, 79_000 * 15), used.sender_refund);
    try testing.expectEqual(
        @as(u256, 100_000 * 15),
        used.base_fee_paid + used.priority_fee_paid + used.sender_refund,
    );

    const upfront = try computeFeeSettlement(100_000, 21_000, 10, 15, .gas_limit_upfront);
    try testing.expectEqual(@as(u64, 100_000), upfront.gas_billed);
    try testing.expectEqual(@as(u256, 1_000_000), upfront.base_fee_paid);
    try testing.expectEqual(@as(u256, 500_000), upfront.priority_fee_paid);
    try testing.expectEqual(@as(u256, 0), upfront.sender_refund);
    try testing.expectEqual(
        @as(u256, 100_000 * 15),
        upfront.base_fee_paid + upfront.priority_fee_paid + upfront.sender_refund,
    );
}
