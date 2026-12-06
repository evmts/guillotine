//! Tempo base fee rules.
//!
//! Source: `tempoxyz/tempo` `crates/hardfork/src/constants.rs` (`gas` module) and
//! `crates/chainspec/src/spec.rs` (`next_block_base_fee`).
//! - T0: constant `10 gwei` (attodollars per gas).
//! - T1..T6: constant `20 gwei`.
//! - T7+ (TIP-1067): EIP-1559 with a 10M gas target, denominator 8, elasticity 1,
//!   clamped to `[0.6 gwei, 12 gwei]`.

const std = @import("std");
const hardforks = @import("hardforks.zig");

pub const TempoSpecId = hardforks.TempoSpecId;

pub const T0_BASE_FEE: u64 = 10_000_000_000;
pub const T1_BASE_FEE: u64 = 20_000_000_000;
pub const T7_BASE_FEE_CAP: u64 = 12_000_000_000;
pub const T7_BASE_FEE_FLOOR: u64 = T7_BASE_FEE_CAP / 20;
pub const T7_BASE_FEE_GAS_TARGET: u64 = 10_000_000;
pub const T7_BASE_FEE_MAX_CHANGE_DENOMINATOR: u64 = 8;

/// Parent block fields the T7 formula reads.
pub const ParentHeader = struct {
    gas_used: u64,
    base_fee: u64,
};

/// `tempo_t7_next_block_base_fee`: `BaseFeeParams::new(8, 1)` against a fixed 10M
/// target, clamped to the floor and cap.
pub fn nextDynamicBaseFee(parent: ParentHeader) u64 {
    const target = T7_BASE_FEE_GAS_TARGET;
    const base: u128 = parent.base_fee;
    const denom: u128 = @as(u128, target) * T7_BASE_FEE_MAX_CHANGE_DENOMINATOR;
    const next: u128 = if (parent.gas_used == target)
        base
    else if (parent.gas_used > target)
        base + @max(1, base * (parent.gas_used - target) / denom)
    else
        base -| base * (target - parent.gas_used) / denom;
    const bounded = @min(next, std.math.maxInt(u64));
    return std.math.clamp(@as(u64, @intCast(bounded)), T7_BASE_FEE_FLOOR, T7_BASE_FEE_CAP);
}

/// Base fee of a block under `spec`, given its parent.
pub fn baseFee(spec: TempoSpecId, parent: ParentHeader) u64 {
    if (spec.isAtLeast(.T7)) return nextDynamicBaseFee(parent);
    return if (spec.isAtLeast(.T1)) T1_BASE_FEE else T0_BASE_FEE;
}

pub const VerifyError = error{BaseFeeMismatch};

/// Check a header's base fee against the rule for `spec`.
pub fn verifyBaseFee(spec: TempoSpecId, parent: ParentHeader, header_base_fee: u64) VerifyError!void {
    if (baseFee(spec, parent) != header_base_fee) return error.BaseFeeMismatch;
}

const testing = std.testing;

test "Tempo base fee is constant before T7" {
    const parent = ParentHeader{ .gas_used = 400_000_000, .base_fee = 1 };
    try testing.expectEqual(T0_BASE_FEE, baseFee(.GENESIS, parent));
    try testing.expectEqual(T0_BASE_FEE, baseFee(.T0, parent));
    try testing.expectEqual(T1_BASE_FEE, baseFee(.T1, parent));
    try testing.expectEqual(T1_BASE_FEE, baseFee(.T6, parent));
    try verifyBaseFee(.T0, parent, 10_000_000_000);
    try testing.expectError(error.BaseFeeMismatch, verifyBaseFee(.T0, parent, 20_000_000_000));
}

test "TIP-1067 dynamic base fee matches the upstream vectors" {
    // tip1067_dynamic_base_fee_steady_state
    try testing.expectEqual(T7_BASE_FEE_CAP / 2, nextDynamicBaseFee(.{
        .gas_used = T7_BASE_FEE_GAS_TARGET,
        .base_fee = T7_BASE_FEE_CAP / 2,
    }));
    // tip1067_dynamic_base_fee_decays_to_floor
    var fee = T7_BASE_FEE_CAP;
    for (0..64) |_| fee = nextDynamicBaseFee(.{ .gas_used = 0, .base_fee = fee });
    try testing.expectEqual(T7_BASE_FEE_FLOOR, fee);
    try testing.expectEqual(T7_BASE_FEE_FLOOR, nextDynamicBaseFee(.{ .gas_used = 0, .base_fee = fee }));
    // tip1067_dynamic_base_fee_rises_to_cap
    fee = T7_BASE_FEE_FLOOR;
    for (0..16) |_| fee = nextDynamicBaseFee(.{ .gas_used = 500_000_000, .base_fee = fee });
    try testing.expectEqual(T7_BASE_FEE_CAP, fee);
    // tip1067_dynamic_base_fee_minimum_increase
    try testing.expectEqual(T7_BASE_FEE_FLOOR + 7, nextDynamicBaseFee(.{
        .gas_used = T7_BASE_FEE_GAS_TARGET + 1,
        .base_fee = T7_BASE_FEE_FLOOR,
    }));
    // tip1067_dynamic_base_fee_clamps_equal_branch
    try testing.expectEqual(T7_BASE_FEE_FLOOR, nextDynamicBaseFee(.{
        .gas_used = T7_BASE_FEE_GAS_TARGET,
        .base_fee = T7_BASE_FEE_FLOOR - 1,
    }));
    try testing.expectEqual(T7_BASE_FEE_CAP, nextDynamicBaseFee(.{
        .gas_used = T7_BASE_FEE_GAS_TARGET,
        .base_fee = T7_BASE_FEE_CAP + 1,
    }));
    try testing.expectEqual(nextDynamicBaseFee(.{ .gas_used = 1, .base_fee = 1_000_000_000 }), baseFee(.T7, .{
        .gas_used = 1,
        .base_fee = 1_000_000_000,
    }));
}
