//! Arc fee settlement: the whole fee goes to the block beneficiary; nothing is burned.
//!
//! Mirrors `circlefin/arc-node` v0.9.0 `crates/evm/src/handler.rs` `reward_beneficiary`:
//! "Redirect both base fee and priority fee to the specified beneficiary. This overrides
//! the default EIP-1559 behavior which burns the base fee."
//! - Upfront deduction: `gas_limit * effective_gas_price`
//! - `gas_used * effective_gas_price` -> `block.beneficiary` (base fee and priority fee)
//! - `(gas_limit - gas_used) * effective_gas_price` -> refunded to the sender
//!
//! The beneficiary is the proposing validator's fee recipient: it changes per block, must
//! be nonzero, and must not be blocklisted. There is no fixed treasury address. Fees are
//! paid in native USDC (18 decimals) and conserve exactly:
//! `beneficiary_credit + sender_refund == upfront_gas_cost`.

const std = @import("std");
const invariant = @import("../../internal/invariant.zig");

pub const FeeError = error{
    GasUsedExceedsLimit,
    GasPriceBelowBaseFee,
    FeeOverflow,
};

/// Exact native-wei distribution for one Arc user transaction.
pub const Settlement = struct {
    upfront_gas_cost: u256,
    /// `gas_used * base_fee`, part of `beneficiary_credit`.
    base_fee_part: u256,
    /// `gas_used * (effective_gas_price - base_fee)`, part of `beneficiary_credit`.
    priority_fee_part: u256,
    beneficiary_credit: u256,
    sender_refund: u256,
    /// Always zero: Arc removes no fee from supply.
    burned: u256 = 0,
};

fn mulFee(gas: u64, price: u256) FeeError!u256 {
    return std.math.mul(u256, @as(u256, gas), price) catch error.FeeOverflow;
}

/// Compute the Arc fee settlement.
pub fn settle(
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    effective_gas_price: u256,
) FeeError!Settlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (effective_gas_price < base_fee) return error.GasPriceBelowBaseFee;
    const base_part = try mulFee(gas_used, base_fee);
    const priority_part = try mulFee(gas_used, effective_gas_price - base_fee);
    const upfront = try mulFee(gas_limit, effective_gas_price);
    const beneficiary = try mulFee(gas_used, effective_gas_price);
    const refund = try mulFee(gas_limit - gas_used, effective_gas_price);
    invariant.assert(base_part +| priority_part == beneficiary, "arc.fees.settle: base + priority != beneficiary");
    invariant.assert(beneficiary +| refund == upfront, "arc.fees.settle: wei conservation violated");
    return .{
        .upfront_gas_cost = upfront,
        .base_fee_part = base_part,
        .priority_fee_part = priority_part,
        .beneficiary_credit = beneficiary,
        .sender_refund = refund,
    };
}

const testing = std.testing;

test "Arc fee settlement pays base and priority fee to the beneficiary" {
    const gwei: u256 = 1_000_000_000;
    const s = try settle(100_000, 21_000, 20 * gwei, 21 * gwei);
    try testing.expectEqual(@as(u256, 100_000) * 21 * gwei, s.upfront_gas_cost);
    try testing.expectEqual(@as(u256, 21_000) * 20 * gwei, s.base_fee_part);
    try testing.expectEqual(@as(u256, 21_000) * gwei, s.priority_fee_part);
    try testing.expectEqual(@as(u256, 21_000) * 21 * gwei, s.beneficiary_credit);
    try testing.expectEqual(s.base_fee_part + s.priority_fee_part, s.beneficiary_credit);
    try testing.expectEqual(@as(u256, 79_000) * 21 * gwei, s.sender_refund);
    try testing.expectEqual(s.upfront_gas_cost, s.beneficiary_credit + s.sender_refund);
    try testing.expectEqual(@as(u256, 0), s.burned);
    // A plain transfer at the 20 gwei floor costs 0.00042 USDC.
    const floor = try settle(21_000, 21_000, 20 * gwei, 20 * gwei);
    try testing.expectEqual(@as(u256, 420_000_000_000_000), floor.beneficiary_credit);
}

test "Arc fee settlement rejects invalid gas and price tuples" {
    try testing.expectError(error.GasUsedExceedsLimit, settle(21_000, 21_001, 1, 1));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(21_000, 21_000, 2, 1));
    try testing.expectError(error.FeeOverflow, settle(21_000, 21_000, 0, std.math.maxInt(u256)));
}
