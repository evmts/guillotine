//! `GasPriceOracle` predeploy (`0x4200...000F`) view functions over `L1BlockInfo`.
//!
//! Owned by the `chains` package module. Port of ethereum-optimism/optimism
//! `packages/contracts-bedrock/src/L2/GasPriceOracle.sol`. The contract prices an
//! unsigned transaction, so it adds a 68-byte signature allowance that the
//! consensus fee (`fees.l1DataFee`, over the signed envelope) does not:
//!
//! | Flags          | `getL1Fee(data)`                                                      |
//! |----------------|-----------------------------------------------------------------------|
//! | none (Bedrock) | `(calldataGas + 68*16 + overhead) * l1BaseFee * scalar / 1e6`          |
//! | `isEcotone`    | `(calldataGas + 68*16) * feeScaled / 16e6`                             |
//! | `isFjord`      | `max(100e6, 836_500*(fastlz(data) + 68) - 42_585_600) * feeScaled / 1e12` |
//!
//! `feeScaled = baseFeeScalar * 16 * l1BaseFee + blobBaseFeeScalar * blobBaseFee`.

const std = @import("std");
const evm = @import("evm");

const op = evm.chains.op_mainnet;
const optimism = evm.layer2.optimism;

pub const OpFork = op.OpFork;
pub const L1BlockInfo = optimism.L1BlockInfo;

/// `DECIMALS` of the contract.
pub const DECIMALS: u8 = 6;
/// Bytes added for the signature an unsigned transaction lacks.
pub const SIGNATURE_BYTES: u64 = 68;

/// The activation flags of the contract (`isEcotone`, `isFjord`, `isIsthmus`, `isJovian`).
pub const Flags = struct {
    is_ecotone: bool = false,
    is_fjord: bool = false,
    is_isthmus: bool = false,
    is_jovian: bool = false,

    /// Flags after the upgrade transactions of `fork` ran (`setEcotone`, `setFjord`, ...).
    pub fn forFork(fork: OpFork) Flags {
        return .{
            .is_ecotone = fork.isAtLeast(.ECOTONE),
            .is_fjord = fork.isAtLeast(.FJORD),
            .is_isthmus = fork.isAtLeast(.ISTHMUS),
            .is_jovian = fork.isAtLeast(.JOVIAN),
        };
    }
};

pub const Error = error{
    /// `getL1FeeUpperBound` reverts before Fjord.
    UpperBoundRequiresFjord,
};

/// `_getCalldataGas`: 4 per zero byte, 16 per non-zero byte, plus the signature allowance.
pub fn calldataGas(data: []const u8) u256 {
    var total: u256 = 0;
    for (data) |byte| total += if (byte == 0) optimism.constants.ZERO_BYTE_GAS else optimism.constants.NON_ZERO_BYTE_GAS;
    return total + SIGNATURE_BYTES * optimism.constants.NON_ZERO_BYTE_GAS;
}

/// `_fjordLinearRegression`: estimated size scaled by 1e6, floored at 100 bytes.
pub fn fjordLinearRegression(fastlz_size: u64) u64 {
    const estimate = (fastlz_size *| optimism.constants.FJORD_FASTLZ_COEF) -| optimism.constants.FJORD_INTERCEPT;
    return @max(optimism.constants.FJORD_MIN_TX_SIZE_SCALED, estimate);
}

fn fjordL1Cost(info: L1BlockInfo, fastlz_size: u64) u256 {
    return @as(u256, fjordLinearRegression(fastlz_size)) *| info.l1FeeScaled() / 1_000_000_000_000;
}

/// `getL1Fee(bytes)` for an unsigned RLP-encoded transaction.
pub fn getL1Fee(info: L1BlockInfo, flags: Flags, data: []const u8) u256 {
    if (flags.is_fjord) {
        return fjordL1Cost(info, @as(u64, optimism.fast_lz.flzCompressLen(data)) + SIGNATURE_BYTES);
    }
    const gas = calldataGas(data);
    if (flags.is_ecotone) {
        return gas *| info.l1FeeScaled() / (16 * 1_000_000);
    }
    return (gas +| (info.l1_fee_overhead orelse 0)) *| info.l1_base_fee *| info.l1_base_fee_scalar / 1_000_000;
}

/// `getL1FeeUpperBound(uint256)`: Fjord fee at the FastLZ worst case `size + size/255 + 16`.
pub fn getL1FeeUpperBound(info: L1BlockInfo, flags: Flags, unsigned_tx_size: u64) Error!u256 {
    if (!flags.is_fjord) return error.UpperBoundRequiresFjord;
    const tx_size = unsigned_tx_size +| SIGNATURE_BYTES;
    return fjordL1Cost(info, tx_size +| tx_size / 255 +| 16);
}

/// `getL1GasUsed(bytes)` (deprecated by the contract; kept for parity).
pub fn getL1GasUsed(info: L1BlockInfo, flags: Flags, data: []const u8) u256 {
    if (flags.is_fjord) {
        const fastlz_size = @as(u64, optimism.fast_lz.flzCompressLen(data)) + SIGNATURE_BYTES;
        return @as(u256, fjordLinearRegression(fastlz_size)) * 16 / 1_000_000;
    }
    const gas = calldataGas(data);
    if (flags.is_ecotone) return gas;
    return gas +| (info.l1_fee_overhead orelse 0);
}

/// `getOperatorFee(uint256)`: zero before Isthmus.
pub fn getOperatorFee(info: L1BlockInfo, flags: Flags, gas_used: u64) u256 {
    if (!flags.is_isthmus) return 0;
    const scalar = info.operator_fee_scalar orelse 0;
    const constant = info.operator_fee_constant orelse 0;
    if (flags.is_jovian) return @as(u256, gas_used) *| scalar *| 100 +| constant;
    return (@as(u256, gas_used) *| scalar) / 1_000_000 +| constant;
}

const testing = std.testing;
const fees = @import("fees.zig");

test "flags follow the fork" {
    try testing.expectEqual(Flags{}, Flags.forFork(.CANYON));
    try testing.expectEqual(Flags{ .is_ecotone = true }, Flags.forFork(.ECOTONE));
    try testing.expectEqual(Flags{ .is_ecotone = true, .is_fjord = true }, Flags.forFork(.HOLOCENE));
    const jovian = Flags.forFork(.JOVIAN);
    try testing.expect(jovian.is_isthmus and jovian.is_jovian);
}

test "Fjord getL1Fee adds 68 bytes to the FastLZ size of the unsigned transaction" {
    const info = fees.realJovianInfo();
    const flags = Flags.forFork(.JOVIAN);
    var prng = std.Random.DefaultPrng.init(0x0b10c);
    var data: [600]u8 = undefined;
    prng.random().bytes(&data);
    const fastlz: u64 = optimism.fast_lz.flzCompressLen(&data);
    const expected = (@as(u256, (fastlz + 68) * 836_500 - 42_585_600)) * info.l1FeeScaled() / 1_000_000_000_000;
    try testing.expectEqual(expected, getL1Fee(info, flags, &data));
    // The consensus fee over the same bytes has no signature allowance.
    try testing.expect(getL1Fee(info, flags, &data) > fees.l1DataFee(info, .JOVIAN, &data));
    try testing.expectEqual(
        @as(u256, ((fastlz + 68) * 836_500 - 42_585_600) * 16 / 1_000_000),
        getL1GasUsed(info, flags, &data),
    );
    // Small inputs sit on the 100-byte floor: 100e6 * feeScaled / 1e12.
    try testing.expectEqual(@as(u256, 1_519_968_229), getL1Fee(info, flags, &.{ 0x02, 0x01 }));
    try testing.expectEqual(@as(u256, 1_600), getL1GasUsed(info, flags, &.{ 0x02, 0x01 }));
}

test "Bedrock and Ecotone getL1Fee price calldata gas plus the signature allowance" {
    var info = L1BlockInfo.empty();
    info.l1_base_fee = 1_000;
    info.l1_fee_overhead = 188;
    info.l1_base_fee_scalar = 684_000;
    const data = [_]u8{ 0x00, 0x01, 0x00, 0xff };
    const gas: u256 = 2 * 4 + 2 * 16 + 68 * 16;
    try testing.expectEqual(gas, calldataGas(&data));
    try testing.expectEqual((gas + 188) * 1_000 * 684_000 / 1_000_000, getL1Fee(info, .{}, &data));
    try testing.expectEqual(gas + 188, getL1GasUsed(info, .{}, &data));

    info.l1_base_fee_scalar = 1_368;
    info.l1_blob_base_fee = 7;
    info.l1_blob_base_fee_scalar = 810_949;
    const scaled: u256 = 1_368 * 16 * 1_000 + 810_949 * 7;
    const ecotone = Flags.forFork(.ECOTONE);
    try testing.expectEqual(gas * scaled / 16_000_000, getL1Fee(info, ecotone, &data));
    try testing.expectEqual(gas, getL1GasUsed(info, ecotone, &data));
}

test "getL1FeeUpperBound prices the FastLZ worst case and reverts before Fjord" {
    const info = fees.realJovianInfo();
    const flags = Flags.forFork(.FJORD);
    // size 1,000: (1,068 + 1,068 / 255 + 16) = 1,088 FastLZ bytes.
    const expected = (@as(u256, 1_088 * 836_500 - 42_585_600)) * info.l1FeeScaled() / 1_000_000_000_000;
    try testing.expectEqual(expected, try getL1FeeUpperBound(info, flags, 1_000));
    // The contract documents the bound as covering 99.99% of transactions, not all
    // inputs. It holds for calldata-like bytes such as a zero run.
    const zeros: [900]u8 = @splat(0);
    for ([_]usize{ 0, 1, 64, 300, 900 }) |len| {
        const bound = try getL1FeeUpperBound(info, flags, len);
        try testing.expect(bound >= getL1Fee(info, flags, zeros[0..len]));
    }
    try testing.expectError(error.UpperBoundRequiresFjord, getL1FeeUpperBound(info, Flags.forFork(.ECOTONE), 100));
}

test "getOperatorFee matches the consensus operator fee on Isthmus and Jovian" {
    var info = fees.realJovianInfo();
    info.operator_fee_scalar = 2_000_000;
    info.operator_fee_constant = 1_000;
    const tx = [_]u8{ 0x02, 0x01 };
    try testing.expectEqual(@as(u256, 0), getOperatorFee(info, Flags.forFork(.HOLOCENE), 21_000));
    for ([_]OpFork{ .ISTHMUS, .JOVIAN }) |fork| {
        try testing.expectEqual(
            try fees.operatorFee(info, fork, &tx, 21_000),
            getOperatorFee(info, Flags.forFork(fork), 21_000),
        );
    }
    try testing.expectEqual(@as(u256, 21_000 * 2 + 1_000), getOperatorFee(info, Flags.forFork(.ISTHMUS), 21_000));
}
