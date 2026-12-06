//! BSC base fee (BEP-226) and Parlia gas limit rules.
//!
//! Mirrors `bnb-chain/bsc`:
//! - `consensus/misc/eip1559/eip1559.go` `CalcBaseFee`: on BSC the base fee is always
//!   `params.InitialBaseFeeForBSC = 0`, whatever the parent gas usage.
//! - `consensus/parlia/parlia.go` `verifyHeader`: the gas limit may move by strictly less
//!   than `parent_gas_limit / divisor` per block (`256` before Lorentz, `1024` after),
//!   must stay `>= params.MinGasLimit`, and must be `<= 2^63 - 1`.

const std = @import("std");
const hardforks = @import("hardforks.zig");

pub const BscSpecId = hardforks.BscSpecId;

/// `params.InitialBaseFeeForBSC`.
pub const BASE_FEE: u256 = 0;
/// Largest header gas limit Parlia accepts (`0x7fffffffffffffff`).
pub const MAX_GAS_LIMIT: u64 = 0x7fff_ffff_ffff_ffff;

pub const HeaderError = error{
    BaseFeeMismatch,
    GasLimitTooHigh,
    GasLimitTooLow,
    GasLimitOutOfBounds,
    GasUsedExceedsLimit,
};

/// BEP-226 `CalcBaseFee`: always zero on BSC.
pub fn calcBaseFee(_: BscSpecId, _: u64, _: u64) u256 {
    return BASE_FEE;
}

/// `VerifyEIP1559Header` base fee check: the header base fee must equal `calcBaseFee`.
pub fn verifyBaseFee(spec: BscSpecId, parent_gas_limit: u64, parent_gas_used: u64, base_fee: u256) HeaderError!void {
    if (base_fee != calcBaseFee(spec, parent_gas_limit, parent_gas_used)) return error.BaseFeeMismatch;
}

/// Largest absolute gas limit change `spec` allows on top of `parent_gas_limit`.
pub fn maxGasLimitDelta(spec: BscSpecId, parent_gas_limit: u64) u64 {
    const limit = parent_gas_limit / spec.gasLimitBoundDivisor();
    return limit -| 1;
}

/// Parlia `verifyHeader` gas limit and gas used checks.
pub fn verifyGasLimit(spec: BscSpecId, parent_gas_limit: u64, gas_limit: u64, gas_used: u64) HeaderError!void {
    if (gas_limit > MAX_GAS_LIMIT) return error.GasLimitTooHigh;
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    const diff = if (parent_gas_limit > gas_limit) parent_gas_limit - gas_limit else gas_limit - parent_gas_limit;
    const limit = parent_gas_limit / spec.gasLimitBoundDivisor();
    if (diff >= limit) return error.GasLimitOutOfBounds;
    if (gas_limit < hardforks.MIN_GAS_LIMIT) return error.GasLimitTooLow;
}

const testing = std.testing;

test "BSC base fee is always zero (BEP-226)" {
    for (BscSpecId.ALL) |spec| {
        try testing.expectEqual(@as(u256, 0), calcBaseFee(spec, 140_000_000, 140_000_000));
        try testing.expectEqual(@as(u256, 0), calcBaseFee(spec, 55_000_000, 0));
        try verifyBaseFee(spec, 55_000_000, 10, 0);
        try testing.expectError(error.BaseFeeMismatch, verifyBaseFee(spec, 55_000_000, 10, 1));
    }
}

test "BSC gas limit bound divisor is 256 before Lorentz and 1024 after" {
    const parent: u64 = 140_000_000;
    // Pascal: limit = 546_875, so |diff| <= 546_874.
    try testing.expectEqual(@as(u64, 546_874), maxGasLimitDelta(.PASCAL, parent));
    try verifyGasLimit(.PASCAL, parent, parent + 546_874, 0);
    try verifyGasLimit(.PASCAL, parent, parent - 546_874, 0);
    try testing.expectError(error.GasLimitOutOfBounds, verifyGasLimit(.PASCAL, parent, parent + 546_875, 0));
    // Lorentz: limit = 136_718, so |diff| <= 136_717.
    try testing.expectEqual(@as(u64, 136_717), maxGasLimitDelta(.LORENTZ, parent));
    try verifyGasLimit(.LORENTZ, parent, parent + 136_717, 0);
    try testing.expectError(error.GasLimitOutOfBounds, verifyGasLimit(.LORENTZ, parent, parent - 136_718, 0));

    try testing.expectError(error.GasUsedExceedsLimit, verifyGasLimit(.FERMI, parent, parent, parent + 1));
    try testing.expectError(error.GasLimitTooHigh, verifyGasLimit(.FERMI, MAX_GAS_LIMIT, MAX_GAS_LIMIT + 1, 0));
    try testing.expectError(error.GasLimitTooLow, verifyGasLimit(.PASCAL, 5_010, 4_999, 0));
    // A parent below the divisor leaves no room to move: only an unchanged limit fails `diff >= 0`.
    try testing.expectError(error.GasLimitOutOfBounds, verifyGasLimit(.PASCAL, 200, 200, 0));
}
