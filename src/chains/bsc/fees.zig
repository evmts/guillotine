//! BSC transaction fee settlement and BEP-95 block fee distribution.
//!
//! Transaction level (`bnb-chain/bsc` `core/state_transition.go`):
//! - Upfront deduction: `gas_limit * gas_price` (+ `blob_gas * blob_fee_cap` balance check)
//! - `gas_used * (gas_price - base_fee)` -> `SystemAddress` (never the header coinbase)
//! - `blob_gas_used * blob_base_fee` -> `SystemAddress` (Cancun onward; not burned)
//! - Unused gas `(gas_limit - gas_used) * gas_price` -> refunded to sender
//! - BEP-226: the base fee is always `0`, so nothing is burned at this level.
//!
//! Block level (`consensus/parlia/parlia.go` `distributeIncoming`, post-Kepler):
//! the whole `SystemAddress` balance moves to the coinbase and is sent as
//! `msg.value` of the zero-gas-price system transaction `BSCValidatorSet.deposit(validator)`.
//!
//! BEP-95 (`bnb-chain/bsc-genesis-contract` `BSCValidatorSet.deposit`, commit
//! `84641812a013eda1593e058aeed4dc116c7746eb`): the contract sends
//! `value * systemRewardRatio / 10000` to SystemReward and `value * burnRatio / 10000`
//! to `0x...dEaD`, and books the rest as validator income. Both ratios are
//! governance parameters; `BlockFeeRatios.INIT` holds the contract's initial values.

const std = @import("std");
const invariant = @import("../../internal/invariant.zig");
const primitives = @import("voltaire");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;

pub const FeeError = error{
    GasUsedExceedsLimit,
    GasPriceBelowBaseFee,
    FeeOverflow,
    RatioExceedsScale,
    ZeroTurnLength,
};

/// `BSCValidatorSet.BLOCK_FEES_RATIO_SCALE`.
pub const BLOCK_FEES_RATIO_SCALE: u256 = 10_000;
/// `BSCValidatorSet.INIT_BURN_RATIO` (10%).
pub const INIT_BURN_RATIO: u256 = 1_000;
/// `BSCValidatorSet.INIT_SYSTEM_REWARD_RATIO` (1/16).
pub const INIT_SYSTEM_REWARD_RATIO: u256 = 625;

/// Exact wei distribution for one BSC user transaction.
pub const Settlement = struct {
    upfront_gas_cost: u256,
    /// Execution fee credited to `SystemAddress`.
    system_address_credit: u256,
    /// Blob fee credited to `SystemAddress` (`blob_gas_used * blob_base_fee`).
    blob_fee_credit: u256,
    /// Base fee burned at transaction level; always `0` under BEP-226.
    base_fee_burned: u256,
    sender_refund: u256,
};

/// Compute the BSC fee settlement of one transaction.
pub fn settle(
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    gas_price: u256,
    blob_gas_used: u64,
    blob_base_fee: u256,
) FeeError!Settlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (gas_price < base_fee) return error.GasPriceBelowBaseFee;
    const upfront = std.math.mul(u256, @as(u256, gas_limit), gas_price) catch return error.FeeOverflow;
    const tip = std.math.mul(u256, @as(u256, gas_used), gas_price - base_fee) catch return error.FeeOverflow;
    const base = std.math.mul(u256, @as(u256, gas_used), base_fee) catch return error.FeeOverflow;
    const blob = std.math.mul(u256, @as(u256, blob_gas_used), blob_base_fee) catch return error.FeeOverflow;
    const refund = std.math.mul(u256, @as(u256, gas_limit - gas_used), gas_price) catch {
        return error.FeeOverflow;
    };
    invariant.assert(tip +| base +| refund == upfront, "bsc.fees.settle: wei conservation violated");
    return .{
        .upfront_gas_cost = upfront,
        .system_address_credit = tip,
        .blob_fee_credit = blob,
        .base_fee_burned = base,
        .sender_refund = refund,
    };
}

/// Governance-controlled fee ratios read by `BSCValidatorSet.deposit`.
pub const BlockFeeRatios = struct {
    /// `systemRewardBaseRatio`, out of 10000.
    system_reward_base: u256 = INIT_SYSTEM_REWARD_RATIO,
    /// `systemRewardAntiMEVRatio`, out of 10000.
    system_reward_anti_mev: u256 = 0,
    /// `burnRatio`, out of 10000.
    burn: u256 = INIT_BURN_RATIO,
    /// Parlia `turnLength` (consecutive blocks per validator).
    turn_length: u64 = 1,

    /// The contract's initial values: 6.25% SystemReward, 10% burn.
    pub const INIT = BlockFeeRatios{};
};

/// BEP-95 split of one block's fees inside `BSCValidatorSet.deposit`.
pub const BlockFeeSplit = struct {
    to_system_reward: u256,
    to_burn: u256,
    to_validator: u256,
};

/// Mirror `BSCValidatorSet.deposit` arithmetic for `value` wei deposited at `block_number`.
/// Returns `error.RatioExceedsScale` where the contract's SafeMath `sub` would revert.
pub fn splitBlockFees(value: u256, block_number: u64, ratios: BlockFeeRatios) FeeError!BlockFeeSplit {
    if (ratios.turn_length == 0) return error.ZeroTurnLength;
    var system_ratio = ratios.system_reward_base;
    if (ratios.turn_length > 1 and ratios.system_reward_anti_mev > 0) {
        const position: u256 = block_number % ratios.turn_length;
        const scaled = std.math.mul(u256, ratios.system_reward_anti_mev, position) catch {
            return error.FeeOverflow;
        };
        system_ratio = std.math.add(u256, system_ratio, scaled / (ratios.turn_length - 1)) catch {
            return error.FeeOverflow;
        };
    }
    var remaining = value;
    var to_system: u256 = 0;
    if (remaining > 0 and system_ratio > 0) {
        const product = std.math.mul(u256, value, system_ratio) catch return error.FeeOverflow;
        to_system = product / BLOCK_FEES_RATIO_SCALE;
        if (to_system > remaining) return error.RatioExceedsScale;
        remaining -= to_system;
    }
    var to_burn: u256 = 0;
    if (remaining > 0 and ratios.burn > 0) {
        const product = std.math.mul(u256, value, ratios.burn) catch return error.FeeOverflow;
        to_burn = product / BLOCK_FEES_RATIO_SCALE;
        if (to_burn > remaining) return error.RatioExceedsScale;
        remaining -= to_burn;
    }
    return .{ .to_system_reward = to_system, .to_burn = to_burn, .to_validator = remaining };
}

/// Recipient of the BEP-95 burn.
pub fn burnAddress() Address {
    return system_contracts.BURN_ADDRESS;
}

const testing = std.testing;

test "BSC fee settlement credits SystemAddress and conserves wei" {
    const s = try settle(100_000, 21_000, 0, 1_000_000_000, 0, 0);
    try testing.expectEqual(@as(u256, 100_000 * 1_000_000_000), s.upfront_gas_cost);
    try testing.expectEqual(@as(u256, 21_000 * 1_000_000_000), s.system_address_credit);
    try testing.expectEqual(@as(u256, 0), s.base_fee_burned);
    try testing.expectEqual(@as(u256, 79_000 * 1_000_000_000), s.sender_refund);
    try testing.expectEqual(s.upfront_gas_cost, s.system_address_credit + s.base_fee_burned + s.sender_refund);

    const blob = try settle(21_000, 21_000, 0, 5, 131_072, 1);
    try testing.expectEqual(@as(u256, 131_072), blob.blob_fee_credit);
    try testing.expectError(error.GasUsedExceedsLimit, settle(1, 2, 0, 1, 0, 0));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(2, 1, 5, 4, 0, 0));
    try testing.expectError(error.FeeOverflow, settle(2, 1, 0, std.math.maxInt(u256), 0, 0));
}

test "BEP-95 split burns 10% and sends 1/16 to SystemReward with the initial ratios" {
    const one_bnb: u256 = 1_000_000_000_000_000_000;
    const split = try splitBlockFees(one_bnb, 1, BlockFeeRatios.INIT);
    try testing.expectEqual(one_bnb / 16, split.to_system_reward);
    try testing.expectEqual(one_bnb / 10, split.to_burn);
    try testing.expectEqual(one_bnb, split.to_system_reward + split.to_burn + split.to_validator);

    // Rounding is toward zero per transfer, the validator keeps the remainder.
    const dust = try splitBlockFees(15, 1, BlockFeeRatios.INIT);
    try testing.expectEqual(@as(u256, 0), dust.to_system_reward);
    try testing.expectEqual(@as(u256, 1), dust.to_burn);
    try testing.expectEqual(@as(u256, 14), dust.to_validator);

    const zero = try splitBlockFees(0, 1, BlockFeeRatios.INIT);
    try testing.expectEqual(@as(u256, 0), zero.to_burn + zero.to_system_reward + zero.to_validator);
}

test "BEP-95 split applies the anti-MEV ratio by turn position and rejects bad ratios" {
    const ratios = BlockFeeRatios{ .system_reward_anti_mev = 3_000, .turn_length = 16 };
    const first = try splitBlockFees(160_000, 32, ratios);
    try testing.expectEqual(@as(u256, 10_000), first.to_system_reward);
    const last = try splitBlockFees(160_000, 47, ratios);
    try testing.expectEqual(@as(u256, 160_000 * 3_625 / 10_000), last.to_system_reward);
    try testing.expectEqual(@as(u256, 16_000), last.to_burn);

    try testing.expectError(error.ZeroTurnLength, splitBlockFees(1, 1, .{ .turn_length = 0 }));
    try testing.expectError(error.RatioExceedsScale, splitBlockFees(100, 1, .{ .burn = 9_900 }));
    try testing.expect(burnAddress().equals(system_contracts.BURN_ADDRESS));
}
