//! Checked 256-bit arithmetic and the staking reward formulas.
//!
//! Mirrors `category/core/checked_math.{hpp,cpp}` (`checked_add` -> Overflow,
//! `checked_sub` -> Underflow, `checked_mul` -> Overflow, `checked_div` ->
//! DivisionByZero) and the anonymous helpers `checked_mul_div`, `calculate_rewards`,
//! `split_commission` in `category/execution/monad/staking/staking_contract.cpp`.

const std = @import("std");
const constants = @import("constants.zig");
const errors = @import("errors.zig");

const Revert = errors.Revert;

pub fn add(x: u256, y: u256) Revert!u256 {
    const r = @addWithOverflow(x, y);
    if (r[1] != 0) return error.MathOverflow;
    return r[0];
}

pub fn sub(x: u256, y: u256) Revert!u256 {
    const r = @subWithOverflow(x, y);
    if (r[1] != 0) return error.MathUnderflow;
    return r[0];
}

pub fn mul(x: u256, y: u256) Revert!u256 {
    const r = @mulWithOverflow(x, y);
    if (r[1] != 0) return error.MathOverflow;
    return r[0];
}

pub fn div(x: u256, y: u256) Revert!u256 {
    if (y == 0) return error.MathDivisionByZero;
    return x / y;
}

/// `checked_mul_div(x, y, z)` = `checked_div(checked_mul(x, y), z)`.
pub fn mulDiv(x: u256, y: u256, z: u256) Revert!u256 {
    return div(try mul(x, y), z);
}

/// `calculate_rewards(stake, current_acc, last_checked_acc)`.
pub fn calculateRewards(stake: u256, current_acc: u256, last_checked_acc: u256) Revert!u256 {
    const delta = try sub(current_acc, last_checked_acc);
    return mulDiv(delta, stake, constants.UNIT_BIAS);
}

pub const Split = struct {
    commission: u256,
    del_reward: u256,
};

/// `split_commission(reward, commission_rate)`.
pub fn splitCommission(reward: u256, commission_rate: u256) Revert!Split {
    const commission = try mulDiv(reward, commission_rate, constants.MON);
    const del_reward = try sub(reward, commission);
    return .{ .commission = commission, .del_reward = del_reward };
}

const testing = std.testing;

test "Monad staking: checked math errors match MathError" {
    const max = std.math.maxInt(u256);
    try testing.expectError(error.MathOverflow, add(max, 1));
    try testing.expectError(error.MathUnderflow, sub(0, 1));
    try testing.expectError(error.MathOverflow, mul(max, 2));
    try testing.expectError(error.MathDivisionByZero, div(1, 0));
    try testing.expectEqual(@as(u256, 6), try mulDiv(4, 3, 2));
    try testing.expectError(error.MathUnderflow, calculateRewards(1, 1, 2));
    // delta * stake / 1e36: 2e36 acc delta on 5 tokens = 10.
    try testing.expectEqual(@as(u256, 10), try calculateRewards(5, 2 * constants.UNIT_BIAS, 0));
    const split = try splitCommission(constants.MON, constants.MON / 10);
    try testing.expectEqual(constants.MON / 10, split.commission);
    try testing.expectEqual(constants.MON - constants.MON / 10, split.del_reward);
}
