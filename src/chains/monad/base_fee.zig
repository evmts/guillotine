//! Monad base fee controller (transaction fee mechanism, section 3 "Base Fee Update Rule").
//!
//! Source: `category-labs/monad-bft` `monad-tfm/src/base_fee.rs`
//! (`compute_base_fee`, `compute_base_fee_math`, `fake_exponential`) and
//! `category-labs/monad` `category/execution/monad/min_base_fee.cpp`.
//!
//! The target is 80% of the block gas limit. "Gas usage" is the sum of the gas
//! limits of the parent block's transactions, because Monad charges the gas limit.
//! The step size adapts to the variance of recent usage through `trend` and
//! `moment`, which the block header carries next to the base fee.

const std = @import("std");

/// Base fee of the genesis block; the first computed base fee clamps up to `MIN_BASE_FEE`.
pub const GENESIS_BASE_FEE: u64 = 0;
pub const GENESIS_BASE_FEE_TREND: u64 = 0;
pub const GENESIS_BASE_FEE_MOMENT: u64 = 0;
/// 100 gwei (`monad_min_base_fee_wei`).
pub const MIN_BASE_FEE: u64 = 100_000_000_000;
/// `1e6 * MIN_BASE_FEE`.
pub const MAX_BASE_FEE: u64 = 100_000_000_000_000_000;
/// Gas target as a fraction of the block gas limit.
pub const TARGET_NUMERATOR: u64 = 8;
pub const TARGET_DENOMINATOR: u64 = 10;
/// Largest step: `1 / 28` per block before variance damping.
pub const MAX_STEP_SIZE_DENOM: u64 = 28;
/// Smoothing factor of `trend` and `moment`, in percent.
pub const BETA: u64 = 96;

pub const Error = error{
    /// The parent block used more gas than its limit: the parent is invalid.
    GasUsageExceedsLimit,
    /// The block gas limit is zero, or it equals its own target.
    InvalidGasLimit,
    /// The parent base fee is above `MAX_BASE_FEE`.
    BaseFeeOutOfRange,
    /// An intermediate value left the range upstream asserts on.
    ArithmeticOverflow,
};

/// Base fee state carried by a Monad block header.
pub const State = struct {
    base_fee: u64,
    /// Two's-complement bit pattern of the signed trend, as the header stores it.
    trend: u64,
    moment: u64,

    pub const GENESIS = State{
        .base_fee = GENESIS_BASE_FEE,
        .trend = GENESIS_BASE_FEE_TREND,
        .moment = GENESIS_BASE_FEE_MOMENT,
    };
};

/// Gas target of a block with `block_gas_limit` (80%, rounded down).
pub fn gasTarget(block_gas_limit: u64) Error!u64 {
    const scaled = std.math.mul(u64, block_gas_limit, TARGET_NUMERATOR) catch return error.ArithmeticOverflow;
    return scaled / TARGET_DENOMINATOR;
}

fn overflow(comptime T: type, value: anytype) Error!T {
    return std.math.cast(T, value) orelse error.ArithmeticOverflow;
}

/// `factor * e ** (numerator / denominator)` by Taylor expansion, as upstream computes it.
/// Division truncates toward zero, which makes the series terminate.
pub fn fakeExponential(factor: u64, numerator: i64, denominator: u64) Error!u64 {
    if (denominator == 0) return error.InvalidGasLimit;
    if (@abs(numerator) > denominator) return error.ArithmeticOverflow;
    if (factor > MAX_BASE_FEE) return error.BaseFeeOutOfRange;

    const num: i256 = numerator;
    const den: i256 = denominator;
    var i: i256 = 1;
    var output: i256 = 0;
    var accum: i256 = @as(i256, factor) * den;
    while (accum != 0) : (i += 1) {
        output = std.math.add(i256, output, accum) catch return error.ArithmeticOverflow;
        const scaled = std.math.mul(i256, accum, num) catch return error.ArithmeticOverflow;
        accum = @divTrunc(scaled, den * i);
    }
    return overflow(u64, @divTrunc(output, den));
}

/// Base fee, trend and moment of the block that follows `parent`.
///
/// `parent_gas_limit` is the proposal gas limit in force for the parent block and
/// `parent_gas_usage` the sum of its transactions' gas limits.
pub fn next(parent_gas_limit: u64, parent_gas_usage: u64, parent: State) Error!State {
    if (parent_gas_usage > parent_gas_limit) return error.GasUsageExceedsLimit;
    const target = try gasTarget(parent_gas_limit);
    if (parent_gas_limit == 0 or target == parent_gas_limit) return error.InvalidGasLimit;

    const trend: i64 = @bitCast(parent.trend);
    const target_i = try overflow(i64, target);
    const delta: i64 = (try overflow(i64, parent_gas_usage)) - target_i;
    const numerator = std.math.mul(i64, target_i, delta) catch return error.ArithmeticOverflow;

    const trend_sq = std.math.mul(i64, trend, trend) catch return error.ArithmeticOverflow;
    const spread = (try overflow(i64, parent.moment)) - trend_sq;
    const deviation: u64 = std.math.sqrt(@as(u64, @intCast(@max(spread, 0))));

    const damped = std.math.add(u64, target, deviation) catch return error.ArithmeticOverflow;
    const scaled = std.math.mul(u64, MAX_STEP_SIZE_DENOM, damped) catch return error.ArithmeticOverflow;
    const denominator = std.math.mul(u64, scaled, parent_gas_limit - target) catch {
        return error.ArithmeticOverflow;
    };

    const raw = try fakeExponential(parent.base_fee, numerator, denominator);
    const beta: i64 = BETA;
    const decayed = std.math.mul(i64, beta, trend) catch return error.ArithmeticOverflow;
    const pushed = std.math.mul(i64, 100 - beta, -delta) catch return error.ArithmeticOverflow;
    const next_trend = @divTrunc(std.math.add(i64, decayed, pushed) catch return error.ArithmeticOverflow, 100);

    const delta_sq: u128 = @as(u128, @abs(delta)) * @as(u128, @abs(delta));
    const moment_sum = @as(u128, BETA) * parent.moment + @as(u128, 100 - BETA) * delta_sq;

    return .{
        .base_fee = std.math.clamp(raw, MIN_BASE_FEE, MAX_BASE_FEE),
        .trend = @bitCast(next_trend),
        .moment = try overflow(u64, moment_sum / 100),
    };
}

/// True when `child` carries exactly the base fee state that follows `parent`.
pub fn verify(parent_gas_limit: u64, parent_gas_usage: u64, parent: State, child: State) Error!bool {
    return std.meta.eql(try next(parent_gas_limit, parent_gas_usage, parent), child);
}

const testing = std.testing;

fn signed(value: i64) u64 {
    return @bitCast(value);
}

test "Monad base fee: fakeExponential matches upstream unit vectors" {
    try testing.expectEqual(@as(u64, 368), try fakeExponential(1_000, -1, 1));
    try testing.expectEqual(@as(u64, 0), try fakeExponential(1, -1, 1));
    try testing.expectEqual(@as(u64, 0), try fakeExponential(0, 5, 10));
    try testing.expectError(error.InvalidGasLimit, fakeExponential(1, 0, 0));
    try testing.expectError(error.ArithmeticOverflow, fakeExponential(1, 2, 1));
    try testing.expectError(error.BaseFeeOutOfRange, fakeExponential(MAX_BASE_FEE + 1, 0, 1));
}

test "Monad base fee: genesis activation clamps to the 100 gwei floor" {
    const first = try next(150_000_000, 0, State.GENESIS);
    try testing.expectEqual(MIN_BASE_FEE, first.base_fee);
    try testing.expectEqual(signed(4_800_000), first.trend);
    try testing.expectEqual(@as(u64, 576_000_000_000_000), first.moment);
}

test "Monad base fee: full blocks raise the fee and empty blocks return it to the floor" {
    const full = try next(150_000_000, 150_000_000, .{ .base_fee = MIN_BASE_FEE, .trend = 0, .moment = 0 });
    try testing.expectEqual(@as(u64, 103_635_970_141), full.base_fee);
    try testing.expectEqual(signed(-1_200_000), full.trend);
    try testing.expectEqual(@as(u64, 36_000_000_000_000), full.moment);

    const expected = [_]State{
        .{ .base_fee = 103_635_970_141, .trend = signed(-1_600_000), .moment = 64_000_000_000_000 },
        .{ .base_fee = 107_225_150_413, .trend = signed(-3_136_000), .moment = 125_440_000_000_000 },
        .{ .base_fee = 110_874_202_002, .trend = signed(-4_610_560), .moment = 184_422_400_000_000 },
        .{ .base_fee = 114_602_552_531, .trend = signed(-6_026_137), .moment = 241_045_504_000_000 },
        .{ .base_fee = 118_421_783_751, .trend = signed(-7_385_091), .moment = 295_403_683_840_000 },
        .{ .base_fee = 103_962_187_317, .trend = signed(-689_687), .moment = 1_307_587_536_486_400 },
        .{ .base_fee = 100_000_000_000, .trend = signed(5_737_900), .moment = 2_279_284_035_026_944 },
        .{ .base_fee = 100_000_000_000, .trend = signed(11_908_384), .moment = 3_212_112_673_625_866 },
        .{ .base_fee = 100_000_000_000, .trend = signed(11_432_048), .moment = 3_083_628_166_680_831 },
        .{ .base_fee = 100_000_000_000, .trend = signed(12_436_494), .moment = 3_013_699_290_821_218 },
    };
    const usage = [_]u64{
        200_000_000, 200_000_000, 200_000_000, 200_000_000, 200_000_000,
        0,           0,           0,           160_000_000, 123_456_789,
    };
    var state = State{ .base_fee = MIN_BASE_FEE, .trend = 0, .moment = 0 };
    for (usage, expected) |used, want| {
        const got = try next(200_000_000, used, state);
        try testing.expectEqual(want, got);
        try testing.expect(try verify(200_000_000, used, state, got));
        state = got;
    }
}

test "Monad base fee: usage at the 80% target leaves the fee unchanged" {
    const parent = State{ .base_fee = 250_000_000_000, .trend = signed(-12_345_678), .moment = 400_000_000_000_000 };
    const same = try next(150_000_000, 120_000_000, parent);
    try testing.expectEqual(parent.base_fee, same.base_fee);

    const lower = try next(150_000_000, 30_000_000, parent);
    try testing.expectEqual(@as(u64, 227_406_326_078), lower.base_fee);
    try testing.expectEqual(signed(-8_251_850), lower.trend);
    try testing.expectEqual(@as(u64, 708_000_000_000_000), lower.moment);
    try testing.expect(!(try verify(150_000_000, 30_000_000, parent, same)));
}

test "Monad base fee: invalid parents are typed errors" {
    try testing.expectError(error.GasUsageExceedsLimit, next(100, 101, State.GENESIS));
    try testing.expectError(error.InvalidGasLimit, next(0, 0, State.GENESIS));
    try testing.expectError(error.InvalidGasLimit, next(1, 0, State.GENESIS));
    try testing.expectError(
        error.BaseFeeOutOfRange,
        next(150_000_000, 0, .{ .base_fee = MAX_BASE_FEE + 1, .trend = 0, .moment = 0 }),
    );
    try testing.expectError(
        error.ArithmeticOverflow,
        next(150_000_000, 0, .{ .base_fee = MIN_BASE_FEE, .trend = 0, .moment = std.math.maxInt(u64) }),
    );
    try testing.expectEqual(@as(u64, 120_000_000), try gasTarget(150_000_000));
}
