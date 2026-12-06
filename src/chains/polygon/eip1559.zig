//! Polygon PoS (Bor) EIP-1559 base fee calculation and header verification.
//!
//! Mirrors `0xPolygon/bor` `consensus/misc/eip1559/eip1559.go`:
//! - Base fee change denominator: 8 (London) -> 16 (Delhi) -> 64 (Bhilai, PIP-58)
//! - Gas target: `gas_limit / 2` pre-Dandeli; `gas_limit * 65 / 100` Dandeli+ (PIP-75)
//! - Post-Lisovo (PIP-79): base fee delta capped to `max(1 wei, parent_base_fee * 5 / 100)`
//!   and header verification checks the ±5% boundary instead of strict formula equality.

const std = @import("std");
const hardforks = @import("hardforks.zig");

pub const BorSpecId = hardforks.BorSpecId;

/// Initial EIP-1559 base fee (1 gwei).
pub const INITIAL_BASE_FEE: u256 = 1_000_000_000;
/// Maximum allowed base fee change percentage per block post-Lisovo (5%).
pub const MAX_BASE_FEE_CHANGE_PERCENT: u64 = 5;

/// Parent block header fields used to derive the child block's base fee.
pub const ParentHeader = struct {
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    /// Optional producer-configured base fee floor (Bor `miner.baseFeeFloor`).
    base_fee_floor: ?u256 = null,
    /// Optional Lisovo+ override for `BaseFeeChangeDenominator` (must be > 0).
    custom_denominator: ?u64 = null,
    /// Optional Lisovo+ override for `TargetGasPercentage` (1..100).
    custom_target_pct: ?u64 = null,
};

pub const BaseFeeError = error{
    ZeroGasTarget,
    BaseFeeOverflow,
    BaseFeeMismatch,
    BaseFeeExceedsBoundary,
};

/// Bor `calcParentGasTarget`: `gas_limit * target_pct / 100` post-Dandeli, `gas_limit / 2` before.
pub fn calcParentGasTarget(spec: BorSpecId, parent: ParentHeader) u64 {
    if (spec.isAtLeast(.DANDELI)) {
        const pct: u64 = blk: {
            if (spec.isAtLeast(.LISOVO)) {
                if (parent.custom_target_pct) |custom| {
                    if (custom > 0 and custom <= 100) break :blk custom;
                }
            }
            break :blk spec.targetGasPercentage();
        };
        return @intCast((@as(u128, parent.gas_limit) * pct) / 100);
    }
    return parent.gas_limit / 2;
}

/// Bor `BaseFeeChangeDenominator` for `spec` with optional post-Lisovo runtime override.
pub fn effectiveDenominator(spec: BorSpecId, custom: ?u64) u64 {
    if (spec.isAtLeast(.LISOVO)) {
        if (custom) |val| {
            if (val > 0) return val;
        }
    }
    return spec.baseFeeChangeDenominator();
}

/// Largest per-block base fee step accepted post-Lisovo: `max(1, parent_base_fee * 5 / 100)`.
pub fn maxBaseFeeStep(parent_base_fee: u256) u256 {
    const step = (parent_base_fee / 100) * MAX_BASE_FEE_CHANGE_PERCENT +
        ((parent_base_fee % 100) * MAX_BASE_FEE_CHANGE_PERCENT) / 100;
    return if (step == 0) 1 else step;
}

/// Bor `applyBaseFeeFloor`: clamps computed base fee toward producer floor within `maxBaseFeeStep`.
pub fn applyBaseFeeFloor(parent_base_fee: u256, computed: u256, floor: ?u256) u256 {
    const f = floor orelse return computed;
    if (computed >= f) return computed;
    const ceiling = parent_base_fee +| maxBaseFeeStep(parent_base_fee);
    return @min(f, ceiling);
}

fn mulDivU256(a: u256, b: u64, div1: u64, div2: u64) BaseFeeError!u256 {
    const wide_prod: u512 = @as(u512, a) * @as(u512, b);
    const after_first = wide_prod / @as(u512, div1);
    const after_second = after_first / @as(u512, div2);
    return std.math.cast(u256, after_second) orelse error.BaseFeeOverflow;
}

/// Compute the child block's base fee under Bor's `CalcBaseFee`.
pub fn calcBaseFee(spec: BorSpecId, parent: ParentHeader) BaseFeeError!u256 {
    const target = calcParentGasTarget(spec, parent);
    if (target == 0) return error.ZeroGasTarget;

    var result: u256 = parent.base_fee;
    const denom = effectiveDenominator(spec, parent.custom_denominator);
    const cap_enabled = spec.isAtLeast(.LISOVO);
    const max_step = if (cap_enabled) maxBaseFeeStep(parent.base_fee) else 0;

    if (parent.gas_used > target) {
        const delta_gas = parent.gas_used - target;
        var delta = try mulDivU256(parent.base_fee, delta_gas, target, denom);
        if (cap_enabled and delta > max_step) delta = max_step;
        if (delta == 0) delta = 1;
        result = std.math.add(u256, parent.base_fee, delta) catch return error.BaseFeeOverflow;
    } else if (parent.gas_used < target) {
        const delta_gas = target - parent.gas_used;
        var delta = try mulDivU256(parent.base_fee, delta_gas, target, denom);
        if (cap_enabled and delta > max_step) delta = max_step;
        result = parent.base_fee -| delta;
    }

    return applyBaseFeeFloor(parent.base_fee, result, parent.base_fee_floor);
}

/// Verify child `child_base_fee` against `parent` under Bor's `VerifyEIP1559Header`:
/// strict formula pre-Lisovo, `±5%` (min 1 wei) boundary post-Lisovo.
pub fn verifyBaseFee(spec: BorSpecId, parent: ParentHeader, child_base_fee: u256) BaseFeeError!void {
    if (spec.isAtLeast(.LISOVO)) {
        const max_step = maxBaseFeeStep(parent.base_fee);
        const diff = if (child_base_fee >= parent.base_fee)
            child_base_fee - parent.base_fee
        else
            parent.base_fee - child_base_fee;
        if (diff > max_step) return error.BaseFeeExceedsBoundary;
        return;
    }
    const expected = try calcBaseFee(spec, parent);
    if (child_base_fee != expected) return error.BaseFeeMismatch;
}

const testing = std.testing;

test "Polygon EIP-1559 denominators: London 8, Delhi 16, Bhilai 64" {
    const parent = ParentHeader{
        .gas_limit = 30_000_000,
        .gas_used = 30_000_000, // 2x target (15M) -> +100% / denom
        .base_fee = 1_000_000_000,
    };
    try testing.expectEqual(@as(u256, 1_125_000_000), try calcBaseFee(.LONDON, parent));
    try testing.expectEqual(@as(u256, 1_062_500_000), try calcBaseFee(.DELHI, parent));
    try testing.expectEqual(@as(u256, 1_015_625_000), try calcBaseFee(.BHILAI, parent));
}

test "Polygon Dandeli 65% target and Lisovo 5% boundary cap" {
    const dandeli_parent = ParentHeader{
        .gas_limit = 60_000_000,
        .gas_used = 39_000_000, // exactly 65% of 60M
        .base_fee = 100_000_000_000,
    };
    try testing.expectEqual(@as(u64, 39_000_000), calcParentGasTarget(.DANDELI, dandeli_parent));
    try testing.expectEqual(@as(u256, 100_000_000_000), try calcBaseFee(.DANDELI, dandeli_parent));

    // Aggressive custom denominator (1) post-Lisovo is still capped at +5%.
    const extreme = ParentHeader{
        .gas_limit = 60_000_000,
        .gas_used = 60_000_000,
        .base_fee = 1_000_000_000,
        .custom_denominator = 1,
    };
    const next = try calcBaseFee(.LISOVO, extreme);
    try testing.expectEqual(@as(u256, 1_050_000_000), next);
    try verifyBaseFee(.LISOVO, extreme, next);
    try testing.expectError(error.BaseFeeExceedsBoundary, verifyBaseFee(.LISOVO, extreme, next + 1));

    // Very low base fee (< 20 wei) enforces minimum 1 wei cap.
    try testing.expectEqual(@as(u256, 1), maxBaseFeeStep(10));
    try testing.expectEqual(@as(u256, 11), try calcBaseFee(.LISOVO, .{
        .gas_limit = 60_000_000,
        .gas_used = 60_000_000,
        .base_fee = 10,
        .custom_denominator = 1,
    }));
}
