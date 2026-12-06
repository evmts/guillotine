//! Arbitrum Nitro 2D gas accounting (L1 poster data gas + L2 execution gas).
//!
//! Arbitrum prices every user transaction across two dimensions:
//! 1. L1 Data / Poster Cost: estimated units from the supplied transaction envelope, priced at
//!    `l1_base_fee_estimate + l1_reward_rate` per unit.
//!    Expressed in L2 gas units as `poster_gas = l1_data_fee_wei / l2_base_fee`.
//! 2. L2 Execution Cost: standard EVM gas (intrinsic + execution - EIP-3529 refund) priced at
//!    `effective_gas_price >= max(l2_base_fee, min_l2_base_fee)`.
//!
//! L1-originated transactions (deposit 0x64, internal 0x6a) pay zero L1 poster fee.

const std = @import("std");
const invariant = @import("../invariant.zig");
const chain_config = @import("chain_config.zig");
const arbos_state = @import("arbos_state.zig");

pub const ArbOsVersion = chain_config.ArbOsVersion;
pub const ArbOsState = arbos_state.ArbOsState;

/// Calldata gas weight per compressed poster byte (16 L1 gas units per non-zero byte).
pub const L1_GAS_PER_POSTER_BYTE: u64 = 16;
/// Standard L2 base intrinsic transaction gas.
pub const TX_BASE_GAS: u64 = 21_000;
/// Standard L2 contract creation intrinsic gas.
pub const TX_CREATE_GAS: u64 = 53_000;
/// EIP-3529 max refund quotient (at most 1/5 of L2 execution gas used).
pub const EIP3529_REFUND_QUOTIENT: u64 = 5;

pub const GasError = error{
    GasPriceBelowBaseFee,
    GasPriceBelowMinBaseFee,
    PriorityFeeGreaterThanMaxFee,
    GasLimitBelowPosterGas,
    GasLimitBelowIntrinsicGas,
    GasUsedExceedsGasLimit,
    FeeOverflow,
};

/// Result of Arbitrum 2D gas pricing and fee settlement.
/// Invariant: `caller_refund + l1_poster_fee + l2_base_fee_paid + l2_surplus_fee_paid == prepaid`.
pub const GasSettlement = struct {
    l1_poster_gas: u64,
    l2_execution_gas: u64,
    total_gas_used: u64,
    l1_poster_fee: u256,
    l2_base_fee_paid: u256,
    l2_surplus_fee_paid: u256,
    caller_refund: u256,
};

/// Estimate the size of a transaction envelope for Arbitrum L1 poster pricing.
///
/// This LZ77 heuristic uses a 4 KiB window. Its error relative to Nitro's Brotli
/// compressor is unmeasured. Non-empty input yields between 1 and `data.len + 16`.
pub fn estimateBrotli0Size(data: []const u8) u64 {
    if (data.len == 0) return 0;
    var compressed: u64 = 2; // Fixed framing allowance used by this heuristic
    var pos: usize = 0;
    while (pos < data.len) {
        const match_len = findWindowMatch(data, pos);
        if (match_len >= 4) {
            compressed += 3; // back-reference token (length + distance)
            pos += match_len;
        } else {
            compressed += 1;
            pos += 1;
        }
    }
    const out = @min(compressed, @as(u64, @intCast(data.len)) + 16);
    invariant.assert(
        out >= 1 and out <= @as(u64, @intCast(data.len)) + 16,
        "estimateBrotli0Size: output outside [1, data.len + 16]",
    );
    return out;
}

fn findWindowMatch(data: []const u8, pos: usize) usize {
    if (pos + 4 > data.len) return 0;
    const window_start = if (pos > 4096) pos - 4096 else 0;
    const max_len = @min(@as(usize, 258), data.len - pos);
    var best: usize = 0;
    var cursor = pos;
    var steps: usize = 0;
    while (cursor > window_start and steps < 256) : (steps += 1) {
        cursor -= 1;
        if (data[cursor] != data[pos] or data[cursor + 1] != data[pos + 1]) continue;
        var len: usize = 2;
        while (len < max_len and data[cursor + len] == data[pos + len]) : (len += 1) {}
        if (len > best) {
            best = len;
            if (best >= 64) break;
        }
    }
    return best;
}

/// Arbitrum L1 poster data units for a transaction envelope: `compressed_bytes * 16`
/// (compare Nitro's `getPosterUnitsWithoutCache`). An empty envelope incurs none.
pub fn estimatePosterDataUnits(envelope: []const u8) u64 {
    if (envelope.len == 0) return 0;
    return estimateBrotli0Size(envelope) *| L1_GAS_PER_POSTER_BYTE;
}

/// Calculate the L1 poster fee in wei for `envelope` under current `arbos` pricing.
pub fn calculateL1PosterFeeWei(arbos: *const ArbOsState, envelope: []const u8) u256 {
    if (envelope.len == 0) return 0;
    const units = estimatePosterDataUnits(envelope);
    const base = @as(u256, units) *| arbos.l1_base_fee_estimate;
    const reward = @as(u256, units) *| @as(u256, arbos.l1_reward_rate);
    return base +| reward;
}

/// Nitro `GetPosterGas`: `poster_cost / base_fee`, rounded down and saturated to u64.
/// The poster fee actually charged is `base_fee * poster_gas`.
pub fn l1PosterGas(l1_fee_wei: u256, l2_base_fee: u256) u64 {
    if (l2_base_fee == 0) return 0;
    return std.math.cast(u64, l1_fee_wei / l2_base_fee) orelse std.math.maxInt(u64);
}

/// Compute effective gas price on Arbitrum, enforcing both `l2_base_fee` and `min_l2_base_fee`.
pub fn effectiveGasPrice(
    max_fee_per_gas: u256,
    max_priority_fee_per_gas: u256,
    l2_base_fee: u256,
    min_l2_base_fee: u256,
) GasError!u256 {
    if (max_priority_fee_per_gas > max_fee_per_gas) return error.PriorityFeeGreaterThanMaxFee;
    const floor = @max(l2_base_fee, min_l2_base_fee);
    if (max_fee_per_gas < min_l2_base_fee) return error.GasPriceBelowMinBaseFee;
    if (max_fee_per_gas < floor) return error.GasPriceBelowBaseFee;
    const price = @min(max_fee_per_gas, floor +| max_priority_fee_per_gas);
    invariant.assert(
        price >= floor and price <= max_fee_per_gas,
        "Arbitrum effectiveGasPrice: price outside [floor, max_fee]",
    );
    return price;
}

/// Standard calldata intrinsic gas (4 per zero byte, 16 per non-zero byte) plus base tx gas.
pub fn l2IntrinsicGas(input: []const u8, is_create: bool) u64 {
    var gas: u64 = if (is_create) TX_CREATE_GAS else TX_BASE_GAS;
    for (input) |byte| {
        gas +|= if (byte == 0) 4 else 16;
    }
    if (is_create and input.len > 0) {
        const words = (@as(u64, @intCast(input.len)) + 31) / 32;
        gas +|= words *| 2; // EIP-3860 initcode word cost
    }
    return gas;
}

/// Validate gas limit against 2D requirements (`l1_poster_gas + l2_intrinsic_gas <= gas_limit`)
/// and return the gas budget available for L2 EVM execution.
pub fn validateGasLimit(
    arbos: *const ArbOsState,
    envelope: []const u8,
    input: []const u8,
    is_create: bool,
    gas_limit: u64,
    charge_l1_poster: bool,
) GasError!struct { l1_poster_gas: u64, l1_poster_fee_wei: u256, l2_intrinsic: u64, execution_gas: u64 } {
    const l1_fee = if (charge_l1_poster) calculateL1PosterFeeWei(arbos, envelope) else 0;
    const poster_gas = if (charge_l1_poster) l1PosterGas(l1_fee, @max(arbos.l2_base_fee, arbos.min_l2_base_fee)) else 0;
    if (poster_gas > gas_limit) return error.GasLimitBelowPosterGas;
    const intrinsic = l2IntrinsicGas(input, is_create);
    const total_min = poster_gas +| intrinsic;
    if (total_min > gas_limit) return error.GasLimitBelowIntrinsicGas;
    const exec_gas = gas_limit - total_min;
    invariant.assert(
        poster_gas <= gas_limit and exec_gas <= gas_limit,
        "Arbitrum validateGasLimit: gas components exceed gas_limit",
    );
    return .{
        .l1_poster_gas = poster_gas,
        .l1_poster_fee_wei = l1_fee,
        .l2_intrinsic = intrinsic,
        .execution_gas = exec_gas,
    };
}

/// Settle 2D fees with exact wei conservation against `prepaid = gas_limit * effective_price`.
///
/// EIP-3529 refunds apply exclusively to L2 execution gas; L1 poster gas is never refunded.
pub fn settle(
    gas_limit: u64,
    l1_poster_gas: u64,
    l2_gas_used_before_refund: u64,
    refund_counter: u64,
    effective_price: u256,
    l2_base_fee: u256,
) GasError!GasSettlement {
    const l2_refund_cap = l2_gas_used_before_refund / EIP3529_REFUND_QUOTIENT;
    const l2_refund = @min(refund_counter, l2_refund_cap);
    const l2_used = l2_gas_used_before_refund - l2_refund;
    const total_used = std.math.add(u64, l1_poster_gas, l2_used) catch return error.GasUsedExceedsGasLimit;
    if (total_used > gas_limit) return error.GasUsedExceedsGasLimit;

    const prepaid = @as(u512, gas_limit) * effective_price;
    const l1_fee_512 = @as(u512, l1_poster_gas) * effective_price;
    const effective_base = @min(effective_price, l2_base_fee);
    const l2_base_512 = @as(u512, l2_used) * effective_base;
    const tip = effective_price - effective_base;
    const l2_surplus_512 = @as(u512, l2_used) * tip;
    const total_paid = l1_fee_512 + l2_base_512 + l2_surplus_512;
    const refund_512 = prepaid - total_paid;

    return .{
        .l1_poster_gas = l1_poster_gas,
        .l2_execution_gas = l2_used,
        .total_gas_used = total_used,
        .l1_poster_fee = std.math.cast(u256, l1_fee_512) orelse return error.FeeOverflow,
        .l2_base_fee_paid = std.math.cast(u256, l2_base_512) orelse return error.FeeOverflow,
        .l2_surplus_fee_paid = std.math.cast(u256, l2_surplus_512) orelse return error.FeeOverflow,
        .caller_refund = std.math.cast(u256, refund_512) orelse return error.FeeOverflow,
    };
}

/// One in basis points.
const ONE_IN_BIPS: u64 = 10_000;

/// Nitro `arbmath.ApproxExpBasisPoints` for a non-negative exponent: the degree-`accuracy`
/// Taylor polynomial of `e^(value / 10000)` in basis points, evaluated by Horner's rule.
pub fn approxExpBasisPoints(value: u64, accuracy: u64) u64 {
    if (accuracy == 0) return ONE_IN_BIPS;
    var res: u64 = ONE_IN_BIPS +| (value / accuracy);
    var i: u64 = accuracy - 1;
    while (i > 0) : (i -= 1) {
        const denom = @as(u128, i) * ONE_IN_BIPS;
        res = ONE_IN_BIPS + @as(u64, @intCast((res *| value) / denom));
    }
    const out = @min(res, std.math.maxInt(i64));
    invariant.assert(
        out >= ONE_IN_BIPS and out <= std.math.maxInt(i64),
        "approxExpBasisPoints: factor outside [10000, maxInt(i64)]",
    );
    return out;
}

/// One owner-configured single-resource gas constraint (ArbOS 50+).
pub const GasConstraint = struct {
    target: u64,
    window: u64,
    backlog: u64,

    /// Backlog after Nitro pays off elapsed whole seconds at startBlock.
    pub fn drained(self: GasConstraint, elapsed: u64) u64 {
        return self.backlog -| (self.target *| elapsed);
    }
};

/// Nitro's single-resource constraint pricer. Each constraint rounds its own exponent
/// to signed basis points before summation. A nonempty constraint set selects this model.
pub fn constrainedBaseFee(constraints: []const GasConstraint, elapsed: u64, minimum: u256) !u256 {
    if (constraints.len == 0) return error.EmptyGasConstraints;
    const limit: u64 = std.math.maxInt(i64);
    var exponent: u64 = 0;
    for (constraints) |constraint| {
        const divisor = @min(limit, constraint.target *| constraint.window);
        if (divisor == 0) return error.InvalidGasConstraint;
        const numerator = @min(limit, constraint.drained(elapsed) *| ONE_IN_BIPS);
        exponent = @min(limit, exponent +| (numerator / divisor));
    }
    const factor = approxExpBasisPoints(exponent, 4);
    const fee = @as(u512, minimum) * factor / ONE_IN_BIPS;
    // Nitro SetBaseFeeWei stores a saturated unsigned 256-bit value.
    const result: u256 = @intCast(@min(fee, std.math.maxInt(u256)));
    invariant.assert(result >= minimum, "constrainedBaseFee: result fell below minimum base fee");
    return result;
}

/// Record compute gas a transaction used (Nitro `AddToGasPool(-gas)`): it joins the backlog.
pub fn addGasUsed(arbos: *ArbOsState, gas_used: u64) void {
    arbos.gas_backlog +|= gas_used;
}

/// Nitro `L2PricingState.UpdatePricingModel`, run at the start of each block:
/// `time_passed * speed_limit` gas leaves the backlog, then
/// `base_fee = min_base_fee * exp((backlog - tolerance * speed_limit) / (inertia * speed_limit))`
/// when the backlog exceeds the tolerance, else `min_base_fee`.
pub fn updatePricingModel(arbos: *ArbOsState, time_passed: u64) void {
    const speed = arbos.speed_limit_per_second;
    arbos.gas_backlog -|= time_passed *| speed;
    const tolerated = arbos.backlog_tolerance *| speed;
    const divisor = arbos.pricing_inertia *| speed;
    if (arbos.gas_backlog <= tolerated or divisor == 0) {
        arbos.l2_base_fee = arbos.min_l2_base_fee;
        return;
    }
    // Nitro saturates the excess to int64 before converting it to basis points.
    const excess: u64 = @min(arbos.gas_backlog - tolerated, std.math.maxInt(i64));
    const exponent_wide: u128 = (@as(u128, excess) * ONE_IN_BIPS) / divisor;
    const exponent_bips: u64 = std.math.cast(u64, exponent_wide) orelse std.math.maxInt(u64);
    const factor = approxExpBasisPoints(exponent_bips, 4);
    arbos.l2_base_fee = (arbos.min_l2_base_fee *| factor) / ONE_IN_BIPS;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "estimateBrotli0Size compresses repeated runs vs incompressible data" {
    const zeros: [256]u8 = @splat(0);
    var mixed: [256]u8 = undefined;
    for (&mixed, 0..) |*byte, i| {
        byte.* = @truncate((i * 73 + 19) ^ (i >> 2));
    }
    const zero_est = estimateBrotli0Size(&zeros);
    const mixed_est = estimateBrotli0Size(&mixed);
    try testing.expect(zero_est > 0);
    try testing.expect(zero_est < 40);
    try testing.expect(mixed_est > zero_est * 4);
    try testing.expectEqual(@as(u64, 0), estimateBrotli0Size(&.{}));
}

test "Arbitrum 2D fee settlement strictly conserves wei and excludes L1 gas from EIP-3529 refund" {
    const gas_limit: u64 = 200_000;
    const l1_gas: u64 = 40_000;
    const l2_raw: u64 = 50_000;
    const refund_counter: u64 = 30_000; // capped at l2_raw / 5 = 10_000 (NOT (l1+l2)/5)
    const base_fee: u256 = 100_000_000;
    const eff_price: u256 = 150_000_000;

    const settled = try settle(gas_limit, l1_gas, l2_raw, refund_counter, eff_price, base_fee);
    try testing.expectEqual(@as(u64, 40_000), settled.l2_execution_gas);
    try testing.expectEqual(@as(u64, 80_000), settled.total_gas_used);

    const prepaid = @as(u256, gas_limit) * eff_price;
    const distributed = settled.caller_refund + settled.l1_poster_fee +
        settled.l2_base_fee_paid + settled.l2_surplus_fee_paid;
    try testing.expectEqual(prepaid, distributed);
    try testing.expectEqual(@as(u256, 40_000) * eff_price, settled.l1_poster_fee);
    try testing.expectEqual(@as(u256, 40_000) * base_fee, settled.l2_base_fee_paid);
    try testing.expectEqual(@as(u256, 40_000) * (eff_price - base_fee), settled.l2_surplus_fee_paid);
}

test "effectiveGasPrice enforces minL2BaseFee and priority fee caps" {
    try testing.expectError(
        error.PriorityFeeGreaterThanMaxFee,
        effectiveGasPrice(100, 101, 50, 10),
    );
    try testing.expectError(
        error.GasPriceBelowMinBaseFee,
        effectiveGasPrice(5, 0, 50, 10),
    );
    try testing.expectError(
        error.GasPriceBelowBaseFee,
        effectiveGasPrice(40, 0, 50, 10),
    );
    try testing.expectEqual(@as(u256, 65), try effectiveGasPrice(100, 15, 50, 10));
    try testing.expectEqual(@as(u256, 60), try effectiveGasPrice(60, 25, 50, 10));
}

test "updatePricingModel matches Nitro's exponential backlog formula" {
    var state = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer state.deinit();
    try testing.expectEqual(@as(u64, 7_000_000), state.speed_limit_per_second);

    // A backlog at the tolerance (10 s * 7M gas/s) keeps the minimum base fee.
    addGasUsed(&state, 70_000_000);
    updatePricingModel(&state, 0);
    try testing.expectEqual(state.min_l2_base_fee, state.l2_base_fee);

    // 70M gas over the tolerance: exponent = 70M * 10000 / (102 * 7M) = 980 bips,
    // approxExp(980, 4) = 11029 bips (e^0.098 = 1.10296), so 0.01 gwei becomes 11,029,000 wei.
    addGasUsed(&state, 70_000_000);
    updatePricingModel(&state, 0);
    try testing.expectEqual(@as(u64, 11_029), approxExpBasisPoints(980, 4));
    try testing.expectEqual(@as(u256, 11_029_000), state.l2_base_fee);

    // Ten idle seconds drain 70M gas: back at the tolerance and the minimum.
    updatePricingModel(&state, 10);
    try testing.expectEqual(@as(u64, 70_000_000), state.gas_backlog);
    try testing.expectEqual(state.min_l2_base_fee, state.l2_base_fee);
    // Draining saturates at an empty backlog.
    updatePricingModel(&state, 1_000_000);
    try testing.expectEqual(@as(u64, 0), state.gas_backlog);
    try testing.expectEqual(@as(u64, 10_000), approxExpBasisPoints(0, 4));
}

test "Robinhood Chain Nitro single-resource constraints match consecutive mainnet prices" {
    // End state of 131353396. startBlock in 131353397 has zero elapsed seconds;
    // the resulting next price is the header baseFeePerGas of 131353398.
    const limits = [_]GasConstraint{
        .{ .target = 60_000_000, .window = 15, .backlog = 1_043_323 },
        .{ .target = 15_000_000, .window = 86_400, .backlog = 1_043_323 },
    };
    try testing.expectEqual(@as(u256, 20_022_000), try constrainedBaseFee(&limits, 0, 20_000_000));
    try testing.expectEqual(@as(u256, 20_000_000), try constrainedBaseFee(&limits, 1, 20_000_000));
    try testing.expectError(error.EmptyGasConstraints, constrainedBaseFee(&.{}, 1, 1));
    try testing.expectError(error.InvalidGasConstraint, constrainedBaseFee(&.{
        .{ .target = 0, .window = 1, .backlog = 5 },
    }, 1, 1));
}

test "Robinhood Chain Nitro exponent saturates the multiplication before division" {
    const limit = std.math.maxInt(i64);
    try testing.expectEqual(@as(u64, 10_000 + std.math.maxInt(u64) / 10_000), approxExpBasisPoints(limit, 4));
    try testing.expectEqual(@as(u256, std.math.maxInt(u256)), try constrainedBaseFee(&.{
        .{ .target = 1, .window = 1, .backlog = limit },
    }, 0, std.math.maxInt(u256)));
}
