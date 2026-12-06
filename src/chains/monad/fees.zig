//! Monad gas schedule constants and fee settlement.
//!
//! Source: `category-labs/monad` `category/vm/evm/traits.hpp` (`MonadTraits`),
//! `category/execution/monad/monad_transaction_gas.cpp` (`compute_gas_refund`) and
//! `category/execution/ethereum/execute_transaction.cpp` (`execute_final`).
//!
//! Monad executes blocks after consensus orders them, so a transaction pays for the
//! gas it reserves, not the gas it uses (`charges_gas_limit`, MONAD_ONE+):
//! - Upfront deduction: `gas_limit * effective_gas_price`
//! - `compute_gas_refund` is 0: the sender gets nothing back
//! - Receipt `gas_used` is `gas_limit`
//! - Priority fee `(effective_gas_price - base_fee) * gas_limit` -> block beneficiary
//! - Base fee `base_fee * gas_limit` is burned
//!
//! Exact wei conservation: `base_fee_burned + beneficiary_credit == upfront_gas_cost`.

const std = @import("std");
const invariant = @import("../../internal/invariant.zig");
const hardforks = @import("hardforks.zig");

pub const MonadRevision = hardforks.MonadRevision;

/// EIP-2929 warm access cost; Monad does not change it.
pub const WARM_ACCESS_COST: u64 = 100;
/// EIP-2929 cold account access cost before pricing version 1.
pub const ETH_COLD_ACCOUNT_ACCESS_COST: u64 = 2_600;
/// EIP-2929 cold storage access cost before pricing version 1.
pub const ETH_COLD_SLOAD_COST: u64 = 2_100;
/// `MonadTraits::cold_account_cost` (10_000) plus the warm cost, from MONAD_SEVEN.
pub const MONAD_COLD_ACCOUNT_ACCESS_COST: u64 = 10_100;
/// `MonadTraits::cold_storage_cost` (8_000) plus the warm cost, from MONAD_SEVEN.
pub const MONAD_COLD_SLOAD_COST: u64 = 8_100;

/// Total gas of a cold account access (BALANCE, EXTCODE*, CALL*, SELFDESTRUCT beneficiary).
pub fn coldAccountAccessCost(rev: MonadRevision) u64 {
    return if (rev.pricingVersion() >= 1) MONAD_COLD_ACCOUNT_ACCESS_COST else ETH_COLD_ACCOUNT_ACCESS_COST;
}

/// Total gas of a cold storage slot access (SLOAD, and the SSTORE cold surcharge).
pub fn coldSloadCost(rev: MonadRevision) u64 {
    return if (rev.pricingVersion() >= 1) MONAD_COLD_SLOAD_COST else ETH_COLD_SLOAD_COST;
}

pub const FeeError = error{
    GasUsedExceedsLimit,
    GasPriceBelowBaseFee,
    FeeOverflow,
};

/// Exact wei distribution of one Monad user transaction.
pub const Settlement = struct {
    /// Gas the receipt reports and the sender pays for.
    gas_billed: u64,
    upfront_gas_cost: u256,
    base_fee_burned: u256,
    beneficiary_credit: u256,
    sender_refund: u256,
};

/// Settle a transaction that reserved `gas_limit` and used `gas_used` under `rev`.
pub fn settle(
    rev: MonadRevision,
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    effective_gas_price: u256,
) FeeError!Settlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (effective_gas_price < base_fee) return error.GasPriceBelowBaseFee;

    const billed: u64 = if (rev.chargesGasLimit()) gas_limit else gas_used;
    const upfront = std.math.mul(u256, gas_limit, effective_gas_price) catch return error.FeeOverflow;
    const burned = std.math.mul(u256, billed, base_fee) catch return error.FeeOverflow;
    const tip = std.math.mul(u256, billed, effective_gas_price - base_fee) catch return error.FeeOverflow;
    const refund = std.math.mul(u256, gas_limit - billed, effective_gas_price) catch return error.FeeOverflow;
    invariant.assert(
        billed >= gas_used and billed <= gas_limit,
        "monad.fees.settle: gas_billed outside [gas_used, gas_limit]",
    );
    invariant.assert(burned +| tip +| refund == upfront, "monad.fees.settle: wei conservation violated");
    return .{
        .gas_billed = billed,
        .upfront_gas_cost = upfront,
        .base_fee_burned = burned,
        .beneficiary_credit = tip,
        .sender_refund = refund,
    };
}

const testing = std.testing;

test "Monad fees: pricing version 1 reprices cold access from MONAD_SEVEN" {
    try testing.expectEqual(@as(u64, 2_600), coldAccountAccessCost(.MONAD_SIX));
    try testing.expectEqual(@as(u64, 2_100), coldSloadCost(.MONAD_SIX));
    try testing.expectEqual(@as(u64, 10_100), coldAccountAccessCost(.MONAD_SEVEN));
    try testing.expectEqual(@as(u64, 8_100), coldSloadCost(.MONAD_SEVEN));
    try testing.expectEqual(@as(u64, 10_100), coldAccountAccessCost(.MONAD_TEN));
    try testing.expectEqual(@as(u64, 8_100), coldSloadCost(.MONAD_TEN));
}

test "Monad fees: the sender pays for the gas limit and gets no refund" {
    const s = try settle(.MONAD_EIGHT, 100_000, 21_000, 100_000_000_000, 102_000_000_000);
    try testing.expectEqual(@as(u64, 100_000), s.gas_billed);
    try testing.expectEqual(@as(u256, 100_000 * 102_000_000_000), s.upfront_gas_cost);
    try testing.expectEqual(@as(u256, 100_000 * 100_000_000_000), s.base_fee_burned);
    try testing.expectEqual(@as(u256, 100_000 * 2_000_000_000), s.beneficiary_credit);
    try testing.expectEqual(@as(u256, 0), s.sender_refund);
    try testing.expectEqual(s.upfront_gas_cost, s.base_fee_burned + s.beneficiary_credit + s.sender_refund);

    // MONAD_ZERO still refunds unused gas like Ethereum.
    const legacy = try settle(.MONAD_ZERO, 100_000, 21_000, 10, 15);
    try testing.expectEqual(@as(u64, 21_000), legacy.gas_billed);
    try testing.expectEqual(@as(u256, 79_000 * 15), legacy.sender_refund);
    try testing.expectEqual(
        legacy.upfront_gas_cost,
        legacy.base_fee_burned + legacy.beneficiary_credit + legacy.sender_refund,
    );

    try testing.expectError(error.GasUsedExceedsLimit, settle(.MONAD_EIGHT, 1, 2, 1, 1));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(.MONAD_EIGHT, 2, 1, 2, 1));
    try testing.expectError(
        error.FeeOverflow,
        settle(.MONAD_EIGHT, std.math.maxInt(u64), 0, 0, std.math.maxInt(u256)),
    );
}
