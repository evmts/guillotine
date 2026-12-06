//! HyperEVM fee settlement: base fee and priority fee are both burned.
//!
//! Hyperliquid docs, "HyperEVM": "Base fees are burned as usual, implemented in the standard
//! way where the burned fees are removed from the total EVM supply. Unlike most other EVM
//! chains, priority fees are also burned because the HyperEVM uses HyperBFT consensus. The
//! burned priority fees are sent to the zero address's EVM balance."
//!
//! Every live header carries `miner = 0x0000000000000000000000000000000000000000`, so the
//! standard EIP-1559 settlement with the zero address as coinbase reproduces this exactly:
//! - Upfront deduction: `gas_limit * effective_gas_price`
//! - Base fee `base_fee * gas_used` -> removed from supply
//! - Priority fee `(effective_gas_price - base_fee) * gas_used` -> zero address balance
//! - Unused gas `(gas_limit - gas_used) * effective_gas_price` -> refunded to the sender
//!
//! Wei conservation: `base_fee_burned + zero_address_credit + sender_refund == upfront`.

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

/// Recipient of burned priority fees and `COINBASE` of every HyperEVM block.
pub const PRIORITY_FEE_SINK: Address = primitives.ZERO_ADDRESS;

pub const FeeError = error{
    GasUsedExceedsLimit,
    GasPriceBelowBaseFee,
    FeeOverflow,
};

/// Exact wei distribution for one HyperEVM user transaction.
pub const Settlement = struct {
    upfront_gas_cost: u256,
    /// Removed from the total EVM supply.
    base_fee_burned: u256,
    /// Credited to the zero address (burned, but still counted in EVM balances).
    zero_address_credit: u256,
    sender_refund: u256,
};

fn mulFee(gas: u64, price: u256) FeeError!u256 {
    return std.math.mul(u256, @as(u256, gas), price) catch error.FeeOverflow;
}

/// Compute the HyperEVM EIP-1559 fee settlement.
pub fn settle(
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    effective_gas_price: u256,
) FeeError!Settlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (effective_gas_price < base_fee) return error.GasPriceBelowBaseFee;
    return .{
        .upfront_gas_cost = try mulFee(gas_limit, effective_gas_price),
        .base_fee_burned = try mulFee(gas_used, base_fee),
        .zero_address_credit = try mulFee(gas_used, effective_gas_price - base_fee),
        .sender_refund = try mulFee(gas_limit - gas_used, effective_gas_price),
    };
}

const testing = std.testing;

test "HyperEvm fee settlement burns base fee and credits priority fee to the zero address" {
    const s = try settle(100_000, 21_000, 100_000_000, 150_000_000);
    try testing.expectEqual(@as(u256, 100_000 * 150_000_000), s.upfront_gas_cost);
    try testing.expectEqual(@as(u256, 21_000 * 100_000_000), s.base_fee_burned);
    try testing.expectEqual(@as(u256, 21_000 * 50_000_000), s.zero_address_credit);
    try testing.expectEqual(@as(u256, 79_000 * 150_000_000), s.sender_refund);
    try testing.expectEqual(s.upfront_gas_cost, s.base_fee_burned + s.zero_address_credit + s.sender_refund);
    try testing.expect(PRIORITY_FEE_SINK.equals(primitives.ZERO_ADDRESS));
}

test "HyperEvm fee settlement rejects invalid gas and price tuples" {
    try testing.expectError(error.GasUsedExceedsLimit, settle(21_000, 21_001, 1, 1));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(21_000, 21_000, 2, 1));
    try testing.expectError(error.FeeOverflow, settle(21_000, 21_000, 0, std.math.maxInt(u256)));
    const zero_tip = try settle(21_000, 21_000, 100_000_000, 100_000_000);
    try testing.expectEqual(@as(u256, 0), zero_tip.zero_address_credit);
    try testing.expectEqual(@as(u256, 0), zero_tip.sender_refund);
}
