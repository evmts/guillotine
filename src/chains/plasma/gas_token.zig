//! Plasma custom gas token settlement: pay XPL gas in a whitelisted ERC-20.
//!
//! Plasma documents this feature as in development ("custom gas tokens via a
//! native paymaster contract", no paymaster fee) and publishes no contract, token
//! whitelist, or oracle. This module is therefore a settlement helper with
//! caller-supplied limits, not a consensus rule.
//!
//! The paymaster fronts the XPL gas cost and charges the sender in the
//! token at an oracle exchange rate:
//! 1. Before execution it pulls `tokenCost(gas_limit * max_fee_per_gas)` from the sender.
//! 2. After execution it keeps `tokenCost(gas_used * effective_gas_price)`.
//! 3. It refunds the difference to the sender.
//!
//! `rate` is token base units per whole XPL (`10^18` wei). Token amounts round
//! up, so the paymaster never undercharges. `charge <= prepay` always holds and
//! `charge + refund == prepay` exactly.

const std = @import("std");

/// Wei per whole XPL.
pub const WEI_PER_XPL: u256 = 1_000_000_000_000_000_000;
/// Basis-point denominator.
pub const BPS: u64 = 10_000;
/// Quote acceptance limits. Plasma publishes no values, so the operator supplies them.
pub const Limits = struct {
    /// Largest accepted deviation of a quote from the oracle reference rate, in basis points.
    max_rate_deviation_bps: u64,
    /// Oldest accepted quote relative to the block timestamp, in seconds.
    max_quote_age_seconds: u64,
};

pub const GasTokenError = error{
    ZeroExchangeRate,
    ZeroReferenceRate,
    RateDeviationTooHigh,
    StaleQuote,
    QuoteFromFuture,
    GasUsedExceedsLimit,
    EffectivePriceAboveMaxFee,
    TokenCostExceedsMax,
    TokenCostOverflow,
};

/// Signed-off exchange rate the paymaster applies to one transaction.
pub const Quote = struct {
    /// Token base units charged per whole XPL.
    rate: u256,
    /// Oracle reference rate in the same unit; `rate` must stay within `Limits.max_rate_deviation_bps`.
    reference_rate: u256,
    /// Unix time the quote was issued.
    issued_at: u64,
    /// Largest token amount the sender authorizes for this transaction.
    max_token_cost: u256,
};

/// Token amounts of one settled transaction.
pub const Settlement = struct {
    /// XPL wei the paymaster reserved: `gas_limit * max_fee_per_gas`.
    xpl_reserved: u256,
    /// XPL wei the paymaster spent: `gas_used * effective_gas_price`.
    xpl_spent: u256,
    /// Token base units pulled from the sender before execution.
    token_prepay: u256,
    /// Token base units the paymaster keeps.
    token_charge: u256,
    /// Token base units returned to the sender: `token_prepay - token_charge`.
    token_refund: u256,
};

/// Reject a zero, out-of-band, stale, or future-dated quote at block time `now`.
pub fn validateQuote(limits: Limits, quote: Quote, now: u64) GasTokenError!void {
    if (quote.rate == 0) return error.ZeroExchangeRate;
    if (quote.reference_rate == 0) return error.ZeroReferenceRate;
    if (quote.issued_at > now) return error.QuoteFromFuture;
    if (now - quote.issued_at > limits.max_quote_age_seconds) return error.StaleQuote;

    const diff = if (quote.rate >= quote.reference_rate)
        quote.rate - quote.reference_rate
    else
        quote.reference_rate - quote.rate;
    // diff / reference > MAX / BPS  <=>  diff * BPS > reference * MAX, in 512 bits.
    const lhs = @as(u512, diff) * BPS;
    const rhs = @as(u512, quote.reference_rate) * limits.max_rate_deviation_bps;
    if (lhs > rhs) return error.RateDeviationTooHigh;
}

/// Token base units owed for `wei` of XPL at `rate`, rounded up.
pub fn tokenCost(wei: u256, rate: u256) GasTokenError!u256 {
    const product = @as(u512, wei) * @as(u512, rate);
    const scale: u512 = WEI_PER_XPL;
    const quotient = product / scale;
    const rounded = if (product % scale == 0) quotient else quotient + 1;
    return std.math.cast(u256, rounded) orelse error.TokenCostOverflow;
}

/// Token base units the paymaster pulls before execution.
pub fn prepay(quote: Quote, gas_limit: u64, max_fee_per_gas: u256) GasTokenError!u256 {
    const reserved = std.math.mul(u256, @as(u256, gas_limit), max_fee_per_gas) catch {
        return error.TokenCostOverflow;
    };
    const amount = try tokenCost(reserved, quote.rate);
    if (amount > quote.max_token_cost) return error.TokenCostExceedsMax;
    return amount;
}

/// Settle one executed transaction at `quote` after validating the quote at `now`.
pub fn settle(
    limits: Limits,
    quote: Quote,
    now: u64,
    gas_limit: u64,
    gas_used: u64,
    max_fee_per_gas: u256,
    effective_gas_price: u256,
) GasTokenError!Settlement {
    try validateQuote(limits, quote, now);
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (effective_gas_price > max_fee_per_gas) return error.EffectivePriceAboveMaxFee;

    const token_prepay = try prepay(quote, gas_limit, max_fee_per_gas);
    // gas_used <= gas_limit and effective <= max, so this product cannot exceed `xpl_reserved`.
    const spent = @as(u256, gas_used) * effective_gas_price;
    const charge = try tokenCost(spent, quote.rate);
    return .{
        .xpl_reserved = @as(u256, gas_limit) * max_fee_per_gas,
        .xpl_spent = spent,
        .token_prepay = token_prepay,
        .token_charge = charge,
        .token_refund = token_prepay - charge,
    };
}

const testing = std.testing;

/// 0.25 USDT0 (6 decimals) per XPL.
const QUARTER_USDT: u256 = 250_000;
const LIMITS = Limits{ .max_rate_deviation_bps = 500, .max_quote_age_seconds = 300 };

test "Plasma gas token cost rounds up and settles prepay into charge plus refund" {
    try testing.expectEqual(@as(u256, 250_000), try tokenCost(WEI_PER_XPL, QUARTER_USDT));
    try testing.expectEqual(@as(u256, 1), try tokenCost(1, QUARTER_USDT));
    try testing.expectEqual(@as(u256, 0), try tokenCost(0, QUARTER_USDT));

    const quote = Quote{
        .rate = QUARTER_USDT,
        .reference_rate = QUARTER_USDT,
        .issued_at = 1_000,
        .max_token_cost = 1_000_000,
    };
    // 100k gas at 10 gwei = 0.001 XPL = 250 base units; 60k gas at 8 gwei = 0.00048 XPL = 120.
    const s = try settle(LIMITS, quote, 1_100, 100_000, 60_000, 10_000_000_000, 8_000_000_000);
    try testing.expectEqual(@as(u256, 250), s.token_prepay);
    try testing.expectEqual(@as(u256, 120), s.token_charge);
    try testing.expectEqual(@as(u256, 130), s.token_refund);
    try testing.expectEqual(s.token_prepay, s.token_charge + s.token_refund);
    try testing.expectEqual(@as(u256, 480_000_000_000_000), s.xpl_spent);
}

test "Plasma gas token quote validation enforces rate band and freshness" {
    const good = Quote{ .rate = 262_500, .reference_rate = 250_000, .issued_at = 1_000, .max_token_cost = 10 };
    try validateQuote(LIMITS, good, 1_300);
    try testing.expectError(error.StaleQuote, validateQuote(LIMITS, good, 1_301));
    try testing.expectError(error.QuoteFromFuture, validateQuote(LIMITS, good, 999));

    var bad = good;
    bad.rate = 262_501;
    try testing.expectError(error.RateDeviationTooHigh, validateQuote(LIMITS, bad, 1_000));
    bad.rate = 237_499;
    try testing.expectError(error.RateDeviationTooHigh, validateQuote(LIMITS, bad, 1_000));
    bad.rate = 0;
    try testing.expectError(error.ZeroExchangeRate, validateQuote(LIMITS, bad, 1_000));
    bad = good;
    bad.reference_rate = 0;
    try testing.expectError(error.ZeroReferenceRate, validateQuote(LIMITS, bad, 1_000));
}

test "Plasma gas token settlement rejects cost above the sender cap and overflow" {
    const quote = Quote{ .rate = QUARTER_USDT, .reference_rate = QUARTER_USDT, .issued_at = 0, .max_token_cost = 249 };
    try testing.expectError(
        error.TokenCostExceedsMax,
        settle(LIMITS, quote, 0, 100_000, 60_000, 10_000_000_000, 8_000_000_000),
    );
    try testing.expectError(error.GasUsedExceedsLimit, settle(LIMITS, quote, 0, 1, 2, 1, 1));
    try testing.expectError(error.EffectivePriceAboveMaxFee, settle(LIMITS, quote, 0, 2, 1, 1, 2));
    const max = std.math.maxInt(u256);
    try testing.expectError(error.TokenCostOverflow, tokenCost(max, max));
    try testing.expectError(error.TokenCostOverflow, prepay(quote, 2, max));
}
