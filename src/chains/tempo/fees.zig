//! Tempo fee arithmetic: gas-to-stablecoin conversion and the fixed-rate Fee AMM.
//!
//! Source: `tempoxyz/tempo` `crates/primitives/src/transaction/mod.rs`
//! (`TEMPO_GAS_PRICE_SCALING_FACTOR`, `calc_gas_balance_spending`),
//! `crates/precompiles/src/tip_fee_manager/amm.rs` (`M`, `N`, `SCALE`,
//! `MIN_LIQUIDITY`, `Pool`, `PoolKey::get_id`) and `crates/evm/src/handler/config.rs`
//! (fee collection before and after execution).
//!
//! Tempo has no native gas token. Gas prices are attodollars per gas (18 decimals);
//! fees are paid in 6-decimal TIP-20 stablecoins, so a fee is
//! `ceil(gas * price / 1e12)` token units. The whole fee goes to the validator's
//! fee pool: nothing is burned.

const std = @import("std");
const primitives = @import("voltaire");
const storage = @import("storage.zig");

pub const Address = primitives.Address;

pub const GAS_PRICE_SCALING_FACTOR: u256 = 1_000_000_000_000;
/// Fee swap rate: the validator receives `M / SCALE` (0.9970) of the user's fee.
pub const M: u256 = 9_970;
/// Rebalance rate: an arbitrageur pays `N / SCALE` (0.9985) validator token per user token.
pub const N: u256 = 9_985;
pub const SCALE: u256 = 10_000;
/// Liquidity permanently locked by the first mint.
pub const MIN_LIQUIDITY: u256 = 1_000;

/// `calc_gas_balance_spending`: token units for `gas` at `price`, rounded up.
pub fn feeAmount(gas: u64, price: u256) u256 {
    const product = @as(u256, gas) *| price;
    const whole = product / GAS_PRICE_SCALING_FACTOR;
    return if (product % GAS_PRICE_SCALING_FACTOR == 0) whole else whole + 1;
}

/// `compute_amount_out`: validator token received for `amount_in` user token, rounded down.
pub fn computeAmountOut(amount_in: u256) ?u256 {
    const product = std.math.mul(u256, amount_in, M) catch return null;
    return product / SCALE;
}

/// Validator token an arbitrageur pays to take `amount_out` user token out of a pool.
pub fn rebalanceAmountIn(amount_out: u256) ?u256 {
    const product = std.math.mul(u256, amount_out, N) catch return null;
    const amount_in = std.math.add(u256, product / SCALE, 1) catch return null;
    return amount_in;
}

/// One Fee AMM pool. Both reserves pack into a single storage slot.
pub const Pool = struct {
    reserve_user_token: u128 = 0,
    reserve_validator_token: u128 = 0,

    pub fn decode(word: u256) Pool {
        return .{
            .reserve_user_token = @truncate(word),
            .reserve_validator_token = @truncate(word >> 128),
        };
    }

    pub fn encode(self: Pool) u256 {
        return @as(u256, self.reserve_user_token) | (@as(u256, self.reserve_validator_token) << 128);
    }

    /// `has_enough_reserve_validator_token`: an empty pool never has enough.
    pub fn hasEnoughValidatorToken(self: Pool, amount: u256) bool {
        return self.reserve_validator_token != 0 and self.reserve_validator_token >= amount;
    }

    pub const SwapError = error{ InsufficientLiquidity, UnderOverflow };

    /// `apply_swap`: take `amount_in` user token, pay `amount_out` validator token.
    pub fn applySwap(self: *Pool, amount_in: u256, amount_out: u256) SwapError!void {
        if (amount_out > self.reserve_validator_token) return error.InsufficientLiquidity;
        const in128 = std.math.cast(u128, amount_in) orelse return error.UnderOverflow;
        const out128 = std.math.cast(u128, amount_out) orelse return error.UnderOverflow;
        const next_user = std.math.add(u128, self.reserve_user_token, in128) catch
            return error.UnderOverflow;
        self.reserve_user_token = next_user;
        self.reserve_validator_token -= out128;
    }
};

/// `PoolKey::get_id`: `keccak256(abi.encode(userToken, validatorToken))`. Pools are
/// directional: `(A, B)` and `(B, A)` are different pools.
pub fn poolId(user_token: Address, validator_token: Address) u256 {
    return storage.keccakWords(&.{ storage.addressWord(user_token), storage.addressWord(validator_token) });
}

/// Liquidity minted by the first deposit of `amount` validator token, or null when
/// it does not clear `MIN_LIQUIDITY`.
pub fn initialLiquidity(amount: u256) ?u256 {
    const half = amount / 2;
    if (half <= MIN_LIQUIDITY) return null;
    return half - MIN_LIQUIDITY;
}

/// Liquidity minted by a later deposit: `amount * totalSupply / (V + N * U / SCALE)`.
pub fn subsequentLiquidity(pool: Pool, total_supply: u256, amount: u256) ?u256 {
    const weighted = N * @as(u256, pool.reserve_user_token) / SCALE;
    const denom = @as(u256, pool.reserve_validator_token) + weighted;
    if (denom == 0) return null;
    const numerator = std.math.mul(u256, amount, total_supply) catch return null;
    return numerator / denom;
}

/// Exact settlement of one transaction's fee.
pub const Settlement = struct {
    /// Charged before execution: `feeAmount(gas_limit, price)`.
    collected: u256,
    /// Kept after execution: `feeAmount(gas_used, price)`.
    spent: u256,
    /// Returned to the fee payer: `collected - spent`.
    refund: u256,
    /// Credited to the validator, in the validator's token.
    validator_credit: u256,
    /// User token the pool keeps beyond what it paid out (zero without a swap).
    lp_spread: u256,
};

pub const SettleError = error{ GasUsedExceedsLimit, FeeOverflow };

/// Settle a fee. With `swap` the fee crosses the AMM at `M / SCALE`; otherwise the
/// validator is paid in the user's token one for one.
pub fn settle(gas_limit: u64, gas_used: u64, price: u256, swap: bool) SettleError!Settlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    const collected = feeAmount(gas_limit, price);
    const spent = feeAmount(gas_used, price);
    const credit = if (swap) (computeAmountOut(spent) orelse return error.FeeOverflow) else spent;
    return .{
        .collected = collected,
        .spent = spent,
        .refund = collected - spent,
        .validator_credit = credit,
        .lp_spread = spent - credit,
    };
}

const testing = std.testing;

test "feeAmount rounds attodollars up to 6-decimal token units" {
    // 21,000 gas at the T0 base fee (10 gwei) is 2.1e14 attodollars = 210 token units ($0.00021).
    try testing.expectEqual(@as(u256, 210), feeAmount(21_000, 10_000_000_000));
    try testing.expectEqual(@as(u256, 420), feeAmount(21_000, 20_000_000_000));
    try testing.expectEqual(@as(u256, 0), feeAmount(21_000, 0));
    try testing.expectEqual(@as(u256, 1), feeAmount(1, 1));
    try testing.expectEqual(@as(u256, 1), feeAmount(1, 1_000_000_000_000));
    try testing.expectEqual(@as(u256, 2), feeAmount(1, 1_000_000_000_001));
    // Saturating multiply, like upstream.
    try testing.expect(feeAmount(std.math.maxInt(u64), std.math.maxInt(u256)) > 0);
}

test "Fee AMM rates, pool packing and pool ids" {
    try testing.expectEqual(@as(?u256, 9_970), computeAmountOut(10_000));
    try testing.expectEqual(@as(?u256, 0), computeAmountOut(1));
    try testing.expectEqual(@as(?u256, 299), computeAmountOut(300));
    try testing.expect(computeAmountOut(std.math.maxInt(u256)) == null);
    try testing.expectEqual(@as(?u256, 9_986), rebalanceAmountIn(10_000));
    try testing.expectEqual(@as(?u256, 1), rebalanceAmountIn(1));
    try testing.expect(rebalanceAmountIn(std.math.maxInt(u256)) == null);

    var pool = Pool{ .reserve_user_token = 5, .reserve_validator_token = 1_000 };
    try testing.expectEqual(pool, Pool.decode(pool.encode()));
    try testing.expectEqual((@as(u256, 1_000) << 128) | 5, pool.encode());
    try testing.expect(pool.hasEnoughValidatorToken(1_000));
    try testing.expect(!pool.hasEnoughValidatorToken(1_001));
    try testing.expect(!(Pool{}).hasEnoughValidatorToken(0));
    try pool.applySwap(100, 99);
    try testing.expectEqual(@as(u128, 105), pool.reserve_user_token);
    try testing.expectEqual(@as(u128, 901), pool.reserve_validator_token);
    try testing.expectError(error.InsufficientLiquidity, pool.applySwap(1, 902));
    try testing.expectError(error.UnderOverflow, pool.applySwap(std.math.maxInt(u128), 1));

    const a = Address.fromU256(0xA);
    const b = Address.fromU256(0xB);
    try testing.expect(poolId(a, b) != poolId(b, a));
    try testing.expectEqual(storage.mapSlot(0xA, 0xB), poolId(a, b));
}

test "liquidity math and exact fee settlement conservation" {
    try testing.expect(initialLiquidity(2_000) == null);
    try testing.expectEqual(@as(?u256, 1), initialLiquidity(2_002));
    try testing.expectEqual(@as(?u256, 499_000), initialLiquidity(1_000_000));
    const pool = Pool{ .reserve_user_token = 10_000, .reserve_validator_token = 990_015 };
    // 1,000 * 500,000 / (990,015 + 9,985) = 500.
    try testing.expectEqual(@as(?u256, 500), subsequentLiquidity(pool, 500_000, 1_000));
    try testing.expect(subsequentLiquidity(.{}, 1, 1) == null);

    const same = try settle(100_000, 48_074, 10_000_000_000, false);
    try testing.expectEqual(@as(u256, 1_000), same.collected);
    try testing.expectEqual(@as(u256, 481), same.spent);
    try testing.expectEqual(@as(u256, 519), same.refund);
    try testing.expectEqual(same.spent, same.validator_credit);
    try testing.expectEqual(@as(u256, 0), same.lp_spread);

    const swapped = try settle(100_000, 48_074, 10_000_000_000, true);
    try testing.expectEqual(@as(u256, 479), swapped.validator_credit);
    try testing.expectEqual(@as(u256, 2), swapped.lp_spread);
    try testing.expectEqual(swapped.collected, swapped.refund + swapped.validator_credit + swapped.lp_spread);
    try testing.expectError(error.GasUsedExceedsLimit, settle(1, 2, 1, false));
}
