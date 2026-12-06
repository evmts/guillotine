//! Arc base fee: EIP-1559 driven by exponentially smoothed gas usage (ADR-0004).
//!
//! Mirrors `circlefin/arc-node` v0.9.0 `crates/execution-config/src/gas_fee.rs`
//! (`determine_ema_parent_gas_used`, `arc_calc_next_block_base_fee`),
//! `chainspec.rs` (`BoundedParam::resolve`, `BaseFeeConfig::clamp_absolute`),
//! `protocol_config.rs` (`determine_bounded_base_fee`) and `crates/evm/src/executor.rs`
//! (`compute_gas_values`), plus `SystemAccounting`'s packed storage word.
//!
//! At the end of block `N` the executor computes `nextBaseFee`, stores it in
//! SystemAccounting, and writes it as the 8-byte big-endian header `extra_data`.
//! Block `N + 1` must carry it as `base_fee_per_gas`.

const std = @import("std");

/// `ALPHA_MAX`: the EMA weight is a percentage.
pub const ALPHA_MAX: u64 = 100;
/// `ARC_BASE_FEE_FIXED_POINT_SCALE`: `kRate` and `inverseElasticityMultiplier` are basis points.
pub const FIXED_POINT_SCALE: u64 = 10_000;
/// Chainspec absolute base fee bounds for Mainnet and Testnet, in wei.
pub const ABSOLUTE_MIN_BASE_FEE: u64 = 1;
pub const ABSOLUTE_MAX_BASE_FEE: u64 = 20_000_000_000_000;
/// Published and live `ProtocolConfig` floor and ceiling (20 gwei, 20,000 gwei).
pub const LIVE_MIN_BASE_FEE: u64 = 20_000_000_000;
pub const LIVE_MAX_BASE_FEE: u64 = 20_000_000_000_000;

/// `BoundedParam`: an on-chain value outside `[min, max]` is replaced by `default`.
pub const BoundedParam = struct {
    min: u64,
    default: u64,
    max: u64,

    pub fn resolve(self: BoundedParam, on_chain: u64) u64 {
        return if (on_chain >= self.min and on_chain <= self.max) on_chain else self.default;
    }
};

/// Mainnet and Testnet chainspec bounds (`min`, `default`, `max`).
pub const ALPHA = BoundedParam{ .min = 1, .default = 20, .max = 100 };
pub const K_RATE = BoundedParam{ .min = 1, .default = 200, .max = 1_000 };
pub const INVERSE_ELASTICITY_MULTIPLIER = BoundedParam{ .min = 1, .default = 5_000, .max = 9_000 };

/// `IProtocolConfig.FeeParams` as returned by `feeParams()` on `0x3600...0001`.
pub const FeeParams = struct {
    alpha: u64,
    k_rate: u64,
    inverse_elasticity_multiplier: u64,
    min_base_fee: u256,
    max_base_fee: u256,
    block_gas_limit: u256,

    /// Live Mainnet and Testnet values (read 2026-12-06).
    pub const LIVE = FeeParams{
        .alpha = 20,
        .k_rate = 200,
        .inverse_elasticity_multiplier = 5_000,
        .min_base_fee = LIVE_MIN_BASE_FEE,
        .max_base_fee = LIVE_MAX_BASE_FEE,
        .block_gas_limit = 30_000_000,
    };
};

/// `BaseFeeCalcParams`: the three formula inputs after chainspec bounds are applied.
pub const CalcParams = struct {
    alpha: u64,
    k_rate: u64,
    inverse_elasticity_multiplier: u64,
};

/// `resolve_calc_params`: null `fee_params` (the ProtocolConfig call failed) uses defaults.
pub fn resolveCalcParams(fee_params: ?FeeParams) CalcParams {
    const params = fee_params orelse return .{
        .alpha = ALPHA.default,
        .k_rate = K_RATE.default,
        .inverse_elasticity_multiplier = INVERSE_ELASTICITY_MULTIPLIER.default,
    };
    return .{
        .alpha = ALPHA.resolve(params.alpha),
        .k_rate = K_RATE.resolve(params.k_rate),
        .inverse_elasticity_multiplier = INVERSE_ELASTICITY_MULTIPLIER.resolve(params.inverse_elasticity_multiplier),
    };
}

/// `determine_ema_parent_gas_used`: `floor(((100 - alpha) * smoothed + alpha * raw) / 100)`.
/// Null when `alpha > 100`; the executor then uses the raw gas used.
pub fn emaGasUsed(smoothed_parent_gas_used: u64, raw_block_gas_used: u64, alpha: u64) ?u64 {
    if (alpha > ALPHA_MAX) return null;
    const left = @as(u128, ALPHA_MAX - alpha) * smoothed_parent_gas_used;
    const right = @as(u128, alpha) * raw_block_gas_used;
    return std.math.cast(u64, (left + right) / ALPHA_MAX);
}

fn saturateU64(value: u128) u64 {
    return std.math.cast(u64, value) orelse std.math.maxInt(u64);
}

/// `arc_calc_next_block_base_fee`. `k_rate` and `inverse_elasticity_multiplier` are basis points.
pub fn calcNextBaseFee(
    gas_used: u64,
    gas_limit: u64,
    base_fee: u64,
    k_rate: u64,
    inverse_elasticity_multiplier: u64,
) u64 {
    const gas_target = saturateU64(@as(u128, gas_limit) * inverse_elasticity_multiplier / FIXED_POINT_SCALE);
    if (gas_target == 0 or k_rate == 0) return base_fee;
    const denominator = @as(u128, gas_target) * FIXED_POINT_SCALE / k_rate;
    if (denominator == 0) return base_fee;
    if (gas_used == gas_target) return base_fee;
    if (gas_used > gas_target) {
        const increase = saturateU64(@as(u128, base_fee) * (gas_used - gas_target) / denominator);
        return base_fee +| @max(1, increase);
    }
    const decrease = saturateU64(@as(u128, base_fee) * (gas_target - gas_used) / denominator);
    return base_fee -| decrease;
}

/// `determine_bounded_base_fee`: clamp to the ProtocolConfig range unless it is unset or inverted.
pub fn boundBaseFee(fee_params: FeeParams, base_fee: u64) u64 {
    const max = std.math.cast(u64, fee_params.max_base_fee) orelse std.math.maxInt(u64);
    const min = std.math.cast(u64, fee_params.min_base_fee) orelse std.math.maxInt(u64);
    if (max == 0 or max < min) return base_fee;
    return std.math.clamp(base_fee, min, max);
}

/// `clamp_absolute`: the chainspec range no ProtocolConfig value can leave.
pub fn clampAbsolute(base_fee: u64) u64 {
    return std.math.clamp(base_fee, ABSOLUTE_MIN_BASE_FEE, ABSOLUTE_MAX_BASE_FEE);
}

/// `GasValues` stored per block by SystemAccounting.
pub const GasValues = struct {
    gas_used: u64,
    gas_used_smoothed: u64,
    next_base_fee: u64,

    /// `pack_gas_values_for_storage`: bytes `[8..16]` next base fee, `[16..24]` smoothed
    /// gas used, `[24..32]` gas used, all big-endian.
    pub fn pack(self: GasValues) u256 {
        return (@as(u256, self.next_base_fee) << 128) |
            (@as(u256, self.gas_used_smoothed) << 64) |
            @as(u256, self.gas_used);
    }

    /// `unpack_gas_values_from_storage`: the top 8 bytes of the word are ignored.
    pub fn unpack(word: u256) GasValues {
        return .{
            .gas_used = @truncate(word),
            .gas_used_smoothed = @truncate(word >> 64),
            .next_base_fee = @truncate(word >> 128),
        };
    }
};

/// Block header fields `compute_gas_values` reads.
pub const BlockUsage = struct {
    gas_used: u64,
    gas_limit: u64,
    base_fee: u64,
};

/// `compute_gas_values`: the values block `N` stores, given the smoothed gas used that
/// block `N - 1` stored and the `feeParams()` result (null when the call failed).
pub fn computeGasValues(block: BlockUsage, parent_gas_used_smoothed: u64, fee_params: ?FeeParams) GasValues {
    const calc = resolveCalcParams(fee_params);
    const smoothed = emaGasUsed(parent_gas_used_smoothed, block.gas_used, calc.alpha) orelse block.gas_used;
    const raw = calcNextBaseFee(
        smoothed,
        block.gas_limit,
        block.base_fee,
        calc.k_rate,
        calc.inverse_elasticity_multiplier,
    );
    const bounded = if (fee_params) |params| boundBaseFee(params, raw) else raw;
    return .{
        .gas_used = block.gas_used,
        .gas_used_smoothed = smoothed,
        .next_base_fee = clampAbsolute(bounded),
    };
}

/// `encode_base_fee_to_bytes`: the header `extra_data` of the block that computed `base_fee`.
pub fn encodeExtraData(base_fee: u64) [8]u8 {
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, base_fee, .big);
    return out;
}

/// `decode_base_fee_from_bytes`: null unless `extra_data` is exactly 8 bytes.
pub fn decodeExtraData(extra_data: []const u8) ?u64 {
    if (extra_data.len != 8) return null;
    return std.mem.readInt(u64, extra_data[0..8], .big);
}

pub const HeaderError = error{ ExtraDataBaseFeeMismatch, BaseFeeMismatch };

/// `validate_extra_data_base_fee`: a block's `extra_data` must encode its computed next base fee.
pub fn verifyExtraData(extra_data: []const u8, expected_next_base_fee: u64) HeaderError!void {
    const decoded = decodeExtraData(extra_data) orelse return error.ExtraDataBaseFeeMismatch;
    if (decoded != expected_next_base_fee) return error.ExtraDataBaseFeeMismatch;
}

/// A child block's base fee must equal its parent's `extra_data` (skipped for a genesis parent).
pub fn verifyChildBaseFee(parent_extra_data: []const u8, child_base_fee: u64) HeaderError!void {
    const decoded = decodeExtraData(parent_extra_data) orelse return error.BaseFeeMismatch;
    if (decoded != child_base_fee) return error.BaseFeeMismatch;
}

const testing = std.testing;

test "Arc EMA gas used floors and rejects alpha above 100" {
    try testing.expectEqual(@as(?u64, 12_000_000), emaGasUsed(10_000_000, 20_000_000, 20));
    try testing.expectEqual(@as(?u64, 20_000_000), emaGasUsed(10_000_000, 20_000_000, 100));
    try testing.expectEqual(@as(?u64, 10_000_000), emaGasUsed(10_000_000, 20_000_000, 0));
    try testing.expectEqual(@as(?u64, 1), emaGasUsed(1, 2, 20)); // floor(120 / 100)
    try testing.expectEqual(@as(?u64, null), emaGasUsed(1, 2, 101));
    const max = std.math.maxInt(u64);
    try testing.expectEqual(@as(?u64, max), emaGasUsed(max, max, 37));
}

test "Arc next base fee matches arc_calc_next_block_base_fee" {
    const gwei: u64 = 1_000_000_000;
    // Target = 30M * 5000 / 10000 = 15M; denominator = 15M * 10000 / 200 = 750M.
    try testing.expectEqual(20 * gwei, calcNextBaseFee(15_000_000, 30_000_000, 20 * gwei, 200, 5_000));
    // Full block: +20 gwei * 15M / 750M = +0.4 gwei (2%).
    try testing.expectEqual(20 * gwei + 400_000_000, calcNextBaseFee(30_000_000, 30_000_000, 20 * gwei, 200, 5_000));
    // Empty block: -2%.
    try testing.expectEqual(20 * gwei - 400_000_000, calcNextBaseFee(0, 30_000_000, 20 * gwei, 200, 5_000));
    // Above target always moves by at least 1 wei.
    try testing.expectEqual(@as(u64, 2), calcNextBaseFee(15_000_001, 30_000_000, 1, 200, 5_000));
    // Degenerate parameters leave the base fee unchanged.
    try testing.expectEqual(@as(u64, 7), calcNextBaseFee(30_000_000, 30_000_000, 7, 0, 5_000));
    try testing.expectEqual(@as(u64, 7), calcNextBaseFee(30_000_000, 30_000_000, 7, 200, 0));
    try testing.expectEqual(@as(u64, 7), calcNextBaseFee(1, 1, 7, 200, 5_000));
    // Saturation instead of overflow.
    const max = std.math.maxInt(u64);
    try testing.expectEqual(max, calcNextBaseFee(max, 20_000, max, 1_000, 1));
    try testing.expectEqual(@as(u64, 0), calcNextBaseFee(0, max, 5, 10_000, 1));
}

test "Arc base fee bounds: ProtocolConfig range, then chainspec absolute range" {
    try testing.expectEqual(LIVE_MIN_BASE_FEE, boundBaseFee(FeeParams.LIVE, 1));
    try testing.expectEqual(LIVE_MAX_BASE_FEE, boundBaseFee(FeeParams.LIVE, std.math.maxInt(u64)));
    var unset = FeeParams.LIVE;
    unset.max_base_fee = 0;
    try testing.expectEqual(@as(u64, 5), boundBaseFee(unset, 5));
    var inverted = FeeParams.LIVE;
    inverted.min_base_fee = LIVE_MAX_BASE_FEE + 1;
    try testing.expectEqual(@as(u64, 5), boundBaseFee(inverted, 5));
    var wide = FeeParams.LIVE;
    wide.max_base_fee = std.math.maxInt(u256);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), boundBaseFee(wide, std.math.maxInt(u64)));
    try testing.expectEqual(ABSOLUTE_MIN_BASE_FEE, clampAbsolute(0));
    try testing.expectEqual(ABSOLUTE_MAX_BASE_FEE, clampAbsolute(std.math.maxInt(u64)));
}

test "Arc computeGasValues: live parameters hold the 20 gwei floor on quiet blocks" {
    const quiet = computeGasValues(
        .{ .gas_used = 21_000, .gas_limit = 30_000_000, .base_fee = LIVE_MIN_BASE_FEE },
        0,
        FeeParams.LIVE,
    );
    try testing.expectEqual(@as(u64, 21_000), quiet.gas_used);
    try testing.expectEqual(@as(u64, 4_200), quiet.gas_used_smoothed);
    try testing.expectEqual(LIVE_MIN_BASE_FEE, quiet.next_base_fee);

    const busy = computeGasValues(
        .{ .gas_used = 30_000_000, .gas_limit = 30_000_000, .base_fee = LIVE_MIN_BASE_FEE },
        30_000_000,
        FeeParams.LIVE,
    );
    try testing.expectEqual(@as(u64, 30_000_000), busy.gas_used_smoothed);
    try testing.expectEqual(LIVE_MIN_BASE_FEE + 400_000_000, busy.next_base_fee);

    // Out-of-bounds on-chain parameters fall back to chainspec defaults.
    var bad = FeeParams.LIVE;
    bad.alpha = 0;
    bad.k_rate = 1_001;
    bad.inverse_elasticity_multiplier = 9_001;
    try testing.expectEqual(resolveCalcParams(null), resolveCalcParams(bad));
    // Without ProtocolConfig only the absolute clamp applies.
    const no_config = computeGasValues(.{ .gas_used = 0, .gas_limit = 30_000_000, .base_fee = 100 }, 0, null);
    try testing.expectEqual(@as(u64, 98), no_config.next_base_fee);
}

test "Arc GasValues storage word and extra_data round-trip" {
    const values = GasValues{ .gas_used = 0x1122, .gas_used_smoothed = 0x3344, .next_base_fee = 0x4a817c800 };
    const word = values.pack();
    try testing.expectEqual(@as(u256, 0x4a817c800) << 128 | @as(u256, 0x3344) << 64 | 0x1122, word);
    try testing.expectEqual(values, GasValues.unpack(word));
    try testing.expectEqual(values, GasValues.unpack(word | (@as(u256, 0xff) << 248)));

    // Live Mainnet blocks carry extraData 0x00000004a817c800 (20 gwei).
    const extra = encodeExtraData(LIVE_MIN_BASE_FEE);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 4, 0xa8, 0x17, 0xc8, 0 }, &extra);
    try testing.expectEqual(@as(?u64, LIVE_MIN_BASE_FEE), decodeExtraData(&extra));
    try testing.expectEqual(@as(?u64, null), decodeExtraData(extra[0..7]));
    try verifyExtraData(&extra, LIVE_MIN_BASE_FEE);
    try testing.expectError(error.ExtraDataBaseFeeMismatch, verifyExtraData(&extra, LIVE_MIN_BASE_FEE + 1));
    try testing.expectError(error.ExtraDataBaseFeeMismatch, verifyExtraData(&.{}, 0));
    try verifyChildBaseFee(&extra, LIVE_MIN_BASE_FEE);
    try testing.expectError(error.BaseFeeMismatch, verifyChildBaseFee(&extra, 1));
}
