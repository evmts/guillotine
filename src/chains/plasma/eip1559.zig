//! Plasma EIP-1559 base fee calculation and header verification.
//!
//! Plasma runs stock Reth with Ethereum's parameters: elasticity multiplier 2,
//! base fee change denominator 8, initial base fee 1 gwei, and no minimum base
//! fee. Mainnet blocks 3,000,000..3,000,038 reproduce exactly under this formula,
//! and block 1 (empty genesis parent) is `875,000,000` wei.

const std = @import("std");

/// Genesis base fee (1 gwei, `0x3b9aca00`).
pub const INITIAL_BASE_FEE: u256 = 1_000_000_000;
/// Gas target is `gas_limit / ELASTICITY_MULTIPLIER`.
pub const ELASTICITY_MULTIPLIER: u64 = 2;
/// Largest per-block change is `1 / BASE_FEE_CHANGE_DENOMINATOR` of the parent base fee.
pub const BASE_FEE_CHANGE_DENOMINATOR: u64 = 8;

/// Parent block header fields used to derive the child block's base fee.
pub const ParentHeader = struct {
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
};

pub const BaseFeeError = error{
    ZeroGasTarget,
    GasUsedExceedsLimit,
    BaseFeeOverflow,
    BaseFeeMismatch,
};

/// Parent gas target: `gas_limit / 2`.
pub fn calcParentGasTarget(parent: ParentHeader) u64 {
    return parent.gas_limit / ELASTICITY_MULTIPLIER;
}

fn scaledDelta(base_fee: u256, gas_delta: u64, target: u64) BaseFeeError!u256 {
    const product: u512 = @as(u512, base_fee) * @as(u512, gas_delta);
    const quotient = product / @as(u512, target) / @as(u512, BASE_FEE_CHANGE_DENOMINATOR);
    return std.math.cast(u256, quotient) orelse error.BaseFeeOverflow;
}

/// Compute the child block's base fee (EIP-1559 `CalcBaseFee`).
pub fn calcBaseFee(parent: ParentHeader) BaseFeeError!u256 {
    if (parent.gas_used > parent.gas_limit) return error.GasUsedExceedsLimit;
    const target = calcParentGasTarget(parent);
    if (target == 0) return error.ZeroGasTarget;

    if (parent.gas_used == target) return parent.base_fee;
    if (parent.gas_used > target) {
        const delta = try scaledDelta(parent.base_fee, parent.gas_used - target, target);
        return std.math.add(u256, parent.base_fee, @max(delta, 1)) catch return error.BaseFeeOverflow;
    }
    const delta = try scaledDelta(parent.base_fee, target - parent.gas_used, target);
    return parent.base_fee -| delta;
}

/// Verify a child header's base fee against `parent` by strict formula equality.
pub fn verifyBaseFee(parent: ParentHeader, child_base_fee: u256) BaseFeeError!void {
    const expected = try calcBaseFee(parent);
    if (child_base_fee != expected) return error.BaseFeeMismatch;
}

const testing = std.testing;

test "Plasma base fee: mainnet block 1 falls from 1 gwei to 875,000,000 wei" {
    const genesis = ParentHeader{ .gas_limit = 36_000_000, .gas_used = 0, .base_fee = INITIAL_BASE_FEE };
    try testing.expectEqual(@as(u64, 18_000_000), calcParentGasTarget(genesis));
    try testing.expectEqual(@as(u256, 875_000_000), try calcBaseFee(genesis));
    try verifyBaseFee(genesis, 875_000_000);
    try testing.expectError(error.BaseFeeMismatch, verifyBaseFee(genesis, 875_000_001));
}

test "Plasma base fee moves at most 12.5% and holds at target" {
    const full = ParentHeader{ .gas_limit = 36_000_000, .gas_used = 36_000_000, .base_fee = 1_000_000_000 };
    try testing.expectEqual(@as(u256, 1_125_000_000), try calcBaseFee(full));
    const at_target = ParentHeader{ .gas_limit = 36_000_000, .gas_used = 18_000_000, .base_fee = 12_345 };
    try testing.expectEqual(@as(u256, 12_345), try calcBaseFee(at_target));
    // No minimum base fee: 7 wei stays at 7 (delta rounds to zero) and rises by at least 1 wei.
    const low_empty = ParentHeader{ .gas_limit = 36_000_000, .gas_used = 0, .base_fee = 7 };
    try testing.expectEqual(@as(u256, 7), try calcBaseFee(low_empty));
    const low_full = ParentHeader{ .gas_limit = 36_000_000, .gas_used = 36_000_000, .base_fee = 7 };
    try testing.expectEqual(@as(u256, 8), try calcBaseFee(low_full));
}

test "Plasma base fee rejects degenerate headers" {
    try testing.expectError(error.ZeroGasTarget, calcBaseFee(.{ .gas_limit = 1, .gas_used = 0, .base_fee = 1 }));
    const over = ParentHeader{ .gas_limit = 10, .gas_used = 11, .base_fee = 1 };
    try testing.expectError(error.GasUsedExceedsLimit, calcBaseFee(over));
    const huge = ParentHeader{ .gas_limit = 10, .gas_used = 10, .base_fee = std.math.maxInt(u256) };
    try testing.expectError(error.BaseFeeOverflow, calcBaseFee(huge));
}
