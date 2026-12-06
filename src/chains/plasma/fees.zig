//! Plasma XPL fee settlement for the standard and the sponsored zero-fee lane.
//!
//! Plasma's execution layer is Reth with unmodified EIP-1559 accounting:
//! - Upfront deduction: `gas_limit * effective_gas_price`
//! - Base fee `base_fee * gas_used` is burned
//! - Priority fee `(effective_gas_price - base_fee) * gas_used` goes to the block beneficiary
//! - Unused gas `(gas_limit - gas_used) * effective_gas_price` returns to the fee payer
//!
//! The lanes differ only in who the fee payer is. A standard transaction charges
//! the sender. A sponsored USDT0 transfer charges the paymaster account (on
//! mainnet, the Plasma Foundation relayer), so the sender's XPL charge is exactly
//! zero (`BaseFeeSink.sponsored_zero`).
//!
//! Exact wei conservation holds in both lanes:
//! `base_fee_burned + beneficiary_credit + payer_refund == upfront_gas_cost` and
//! `user_charge + paymaster_charge == base_fee_burned + beneficiary_credit`.

const std = @import("std");
const chain_spec = @import("../chain_spec.zig");

pub const BaseFeeSink = chain_spec.BaseFeeSink;

pub const FeeError = error{
    GasUsedExceedsLimit,
    GasPriceBelowBaseFee,
    FeeOverflow,
};

/// Fee lane of one Plasma transaction.
pub const Lane = enum {
    /// The sender pays the EIP-1559 XPL base fee and priority fee.
    standard,
    /// The paymaster pays; the sender is charged zero XPL.
    sponsored_zero,

    /// `ChainSpec` sink tag of this lane. The base fee is burned in both.
    pub fn sink(self: Lane) BaseFeeSink {
        return switch (self) {
            .standard => .burn,
            .sponsored_zero => .sponsored_zero,
        };
    }
};

/// Exact wei distribution for one Plasma transaction.
pub const Settlement = struct {
    lane: Lane,
    /// `gas_limit * effective_gas_price`, taken from the fee payer before execution.
    upfront_gas_cost: u256,
    base_fee_burned: u256,
    beneficiary_credit: u256,
    /// Unused gas returned to the fee payer.
    payer_refund: u256,
    /// Net XPL the sender pays for gas. Zero in the sponsored lane.
    user_charge: u256,
    /// Net XPL the paymaster pays for gas. Zero in the standard lane.
    paymaster_charge: u256,

    /// Net XPL the fee payer loses: `upfront_gas_cost - payer_refund`.
    pub fn totalCharge(self: Settlement) u256 {
        return self.base_fee_burned + self.beneficiary_credit;
    }
};

fn mulFee(gas: u64, price: u256) FeeError!u256 {
    return std.math.mul(u256, @as(u256, gas), price) catch return error.FeeOverflow;
}

/// Compute the EIP-1559 settlement of `lane` for one executed transaction.
pub fn settle(
    lane: Lane,
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    effective_gas_price: u256,
) FeeError!Settlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (effective_gas_price < base_fee) return error.GasPriceBelowBaseFee;

    const upfront = try mulFee(gas_limit, effective_gas_price);
    const burned = try mulFee(gas_used, base_fee);
    const tip = try mulFee(gas_used, effective_gas_price - base_fee);
    const refund = try mulFee(gas_limit - gas_used, effective_gas_price);
    const charge = burned + tip;

    return .{
        .lane = lane,
        .upfront_gas_cost = upfront,
        .base_fee_burned = burned,
        .beneficiary_credit = tip,
        .payer_refund = refund,
        .user_charge = if (lane == .standard) charge else 0,
        .paymaster_charge = if (lane == .sponsored_zero) charge else 0,
    };
}

const testing = std.testing;

test "Plasma standard lane charges the sender base fee plus tip with exact wei conservation" {
    const s = try settle(.standard, 100_000, 21_000, 10_000_000_000, 12_000_000_000);
    try testing.expectEqual(@as(u256, 21_000 * 10_000_000_000), s.base_fee_burned);
    try testing.expectEqual(@as(u256, 21_000 * 2_000_000_000), s.beneficiary_credit);
    try testing.expectEqual(@as(u256, 79_000 * 12_000_000_000), s.payer_refund);
    try testing.expectEqual(s.upfront_gas_cost, s.base_fee_burned + s.beneficiary_credit + s.payer_refund);
    try testing.expectEqual(s.totalCharge(), s.user_charge);
    try testing.expectEqual(@as(u256, 0), s.paymaster_charge);
    try testing.expect(Lane.standard.sink() == .burn);
}

test "Plasma sponsored lane charges the paymaster and the sender exactly zero" {
    const s = try settle(.sponsored_zero, 80_000, 51_234, 7, 9);
    try testing.expectEqual(@as(u256, 0), s.user_charge);
    try testing.expectEqual(@as(u256, 51_234 * 9), s.paymaster_charge);
    try testing.expectEqual(s.upfront_gas_cost - s.payer_refund, s.paymaster_charge);
    try testing.expect(Lane.sponsored_zero.sink() == .sponsored_zero);
}

test "Plasma fee settlement rejects inconsistent gas and overflowing fees" {
    try testing.expectError(error.GasUsedExceedsLimit, settle(.standard, 21_000, 21_001, 1, 1));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(.standard, 21_000, 21_000, 2, 1));
    try testing.expectError(error.FeeOverflow, settle(.sponsored_zero, 21_000, 21_000, 0, std.math.maxInt(u256)));
}
