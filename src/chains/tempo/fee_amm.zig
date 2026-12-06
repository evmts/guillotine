//! Fee AMM liquidity operations of the fee manager precompile.
//!
//! Mirrors `tempoxyz/tempo` `crates/precompiles/src/tip_fee_manager/amm.rs` at T0:
//! `mint` (single-sided, validator token only), `burn` (pro-rata of both reserves)
//! and `rebalanceSwap` (validator token in, user token out at `N / SCALE`).

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const fees = @import("fees.zig");
const storage = @import("storage.zig");
const system_contracts = @import("system_contracts.zig");
const tip20 = @import("tip20.zig");

pub const Address = primitives.Address;
const Ctx = storage.Ctx;
const sel = abi.fee_manager;
const aw = storage.addressWord;
const ADDRESS = system_contracts.TIP_FEE_MANAGER;
const POOLS: u256 = 3;
const TOTAL_SUPPLY: u256 = 4;
const LIQUIDITY_BALANCES: u256 = 5;

/// Decoded arguments shared by `mint`, `burn` and `rebalanceSwap`.
pub const Op = struct {
    user_token: Address,
    validator_token: Address,
    /// `amountValidatorToken`, `liquidity` or `amountOut`.
    amount: u256,
    to: Address,
};

pub const BurnOutput = struct { user_token: u256, validator_token: u256 };

fn requireTip20(ctx: *Ctx, token: Address) storage.Error!void {
    if (!system_contracts.isTip20(token)) return ctx.revert(abi.tip20.InvalidToken);
}

fn encodeWords(comptime count: usize, words: [count]u256) [count * 32]u8 {
    var out: [count * 32]u8 = undefined;
    for (words, 0..) |word, idx| std.mem.writeInt(u256, out[idx * 32 ..][0..32], word, .big);
    return out;
}

/// `mint`: deposit validator token, receive liquidity. Returns the liquidity minted.
pub fn mint(ctx: *Ctx, sender: Address, op: Op) anyerror!u256 {
    if (op.user_token.equals(op.validator_token)) return ctx.revert(sel.IdenticalAddresses);
    if (op.amount == 0) return ctx.revert(sel.InvalidAmount);
    try tip20.validateUsdCurrency(ctx, op.user_token);
    try tip20.validateUsdCurrency(ctx, op.validator_token);

    const id = fees.poolId(op.user_token, op.validator_token);
    const pool_slot = storage.mapSlot(id, POOLS);
    const supply_slot = storage.mapSlot(id, TOTAL_SUPPLY);
    var pool = fees.Pool.decode(try ctx.sload(ADDRESS, pool_slot));
    var supply = try ctx.sload(ADDRESS, supply_slot);
    var liquidity: u256 = undefined;
    if (pool.reserve_user_token == 0 and pool.reserve_validator_token == 0) {
        liquidity = fees.initialLiquidity(op.amount) orelse return ctx.revert(sel.InsufficientLiquidity);
        supply = std.math.add(u256, supply, fees.MIN_LIQUIDITY) catch return abi.panicUnderOverflow(ctx);
        try ctx.sstore(ADDRESS, supply_slot, supply);
    } else {
        liquidity = fees.subsequentLiquidity(pool, supply, op.amount) orelse
            return ctx.revert(sel.InvalidSwapCalculation);
    }
    if (liquidity == 0) return ctx.revert(sel.InsufficientLiquidity);

    try tip20.systemTransferFrom(ctx, op.validator_token, ADDRESS, sender, op.amount);
    const added = std.math.cast(u128, op.amount) orelse return ctx.revert(sel.InvalidAmount);
    pool.reserve_validator_token = std.math.add(u128, pool.reserve_validator_token, added) catch
        return ctx.revert(sel.InvalidAmount);
    try ctx.sstore(ADDRESS, pool_slot, pool.encode());
    const next_supply = std.math.add(u256, supply, liquidity) catch return abi.panicUnderOverflow(ctx);
    try ctx.sstore(ADDRESS, supply_slot, next_supply);
    const balance_slot = storage.mapSlot2(id, aw(op.to), LIQUIDITY_BALANCES);
    const balance = try ctx.sload(ADDRESS, balance_slot);
    const next_balance = std.math.add(u256, balance, liquidity) catch return abi.panicUnderOverflow(ctx);
    try ctx.sstore(ADDRESS, balance_slot, next_balance);

    const data = encodeWords(3, .{ aw(sender), op.amount, liquidity });
    try ctx.emit(ADDRESS, &.{ sel.Mint, aw(op.to), aw(op.user_token), aw(op.validator_token) }, &data);
    return liquidity;
}

/// `burn`: return liquidity for a pro-rata share of both reserves.
pub fn burn(ctx: *Ctx, sender: Address, op: Op) anyerror!BurnOutput {
    if (op.user_token.equals(op.validator_token)) return ctx.revert(sel.IdenticalAddresses);
    if (op.amount == 0) return ctx.revert(sel.InvalidAmount);
    try tip20.validateUsdCurrency(ctx, op.user_token);
    try tip20.validateUsdCurrency(ctx, op.validator_token);

    const id = fees.poolId(op.user_token, op.validator_token);
    const balance_slot = storage.mapSlot2(id, aw(sender), LIQUIDITY_BALANCES);
    const balance = try ctx.sload(ADDRESS, balance_slot);
    if (balance < op.amount) return ctx.revert(sel.InsufficientLiquidity);
    const pool_slot = storage.mapSlot(id, POOLS);
    const supply_slot = storage.mapSlot(id, TOTAL_SUPPLY);
    var pool = fees.Pool.decode(try ctx.sload(ADDRESS, pool_slot));
    const supply = try ctx.sload(ADDRESS, supply_slot);
    if (supply == 0) return abi.panicUnderOverflow(ctx);
    const user_product = std.math.mul(u256, op.amount, pool.reserve_user_token) catch
        return abi.panicUnderOverflow(ctx);
    const validator_product = std.math.mul(u256, op.amount, pool.reserve_validator_token) catch
        return abi.panicUnderOverflow(ctx);
    const user_out = std.math.cast(u128, user_product / supply) orelse return ctx.revert(sel.InvalidAmount);
    const validator_out = std.math.cast(u128, validator_product / supply) orelse
        return ctx.revert(sel.InvalidAmount);
    if (pool.reserve_validator_token < validator_out) return ctx.revert(sel.InsufficientReserves);

    try ctx.sstore(ADDRESS, balance_slot, balance - op.amount);
    const supply_again = try ctx.sload(ADDRESS, supply_slot);
    if (supply_again < op.amount) return abi.panicUnderOverflow(ctx);
    try ctx.sstore(ADDRESS, supply_slot, supply_again - op.amount);
    if (pool.reserve_user_token < user_out) return ctx.revert(sel.InsufficientReserves);
    pool.reserve_user_token -= user_out;
    pool.reserve_validator_token -= validator_out;
    try ctx.sstore(ADDRESS, pool_slot, pool.encode());

    try requireTip20(ctx, op.user_token);
    try tip20.transfer(ctx, op.user_token, ADDRESS, op.to, user_out);
    try tip20.transfer(ctx, op.validator_token, ADDRESS, op.to, validator_out);
    const data = encodeWords(4, .{ user_out, validator_out, op.amount, aw(op.to) });
    try ctx.emit(ADDRESS, &.{ sel.Burn, aw(sender), aw(op.user_token), aw(op.validator_token) }, &data);
    return .{ .user_token = user_out, .validator_token = validator_out };
}

/// `rebalance_swap`: pay validator token at `N / SCALE` to take user token out of
/// the pool. Returns the validator token paid.
pub fn rebalanceSwap(ctx: *Ctx, sender: Address, op: Op) anyerror!u256 {
    if (op.amount == 0) return ctx.revert(sel.InvalidAmount);
    const pool_slot = storage.mapSlot(fees.poolId(op.user_token, op.validator_token), POOLS);
    var pool = fees.Pool.decode(try ctx.sload(ADDRESS, pool_slot));
    const wide_in = fees.rebalanceAmountIn(op.amount) orelse return abi.panicUnderOverflow(ctx);
    const amount_in = std.math.cast(u128, wide_in) orelse return ctx.revert(sel.InvalidAmount);
    const amount_out = std.math.cast(u128, op.amount) orelse return ctx.revert(sel.InvalidAmount);
    pool.reserve_validator_token = std.math.add(u128, pool.reserve_validator_token, amount_in) catch
        return ctx.revert(sel.InsufficientReserves);
    if (pool.reserve_user_token < amount_out) return ctx.revert(sel.InvalidAmount);
    pool.reserve_user_token -= amount_out;
    try ctx.sstore(ADDRESS, pool_slot, pool.encode());

    try requireTip20(ctx, op.validator_token);
    try tip20.systemTransferFrom(ctx, op.validator_token, ADDRESS, sender, amount_in);
    try requireTip20(ctx, op.user_token);
    try tip20.transfer(ctx, op.user_token, ADDRESS, op.to, amount_out);
    const data = encodeWords(2, .{ amount_in, amount_out });
    const topics = [_]u256{ sel.RebalanceSwap, aw(op.user_token), aw(op.validator_token), aw(sender) };
    try ctx.emit(ADDRESS, &topics, &data);
    return amount_in;
}

test "fee_amm encodeWords packs big-endian ABI words" {
    const out = encodeWords(2, .{ 1, 0x0203 });
    try std.testing.expectEqual(@as(usize, 64), out.len);
    try std.testing.expectEqual(@as(u8, 1), out[31]);
    try std.testing.expectEqual(@as(u8, 2), out[62]);
    try std.testing.expectEqual(@as(u8, 3), out[63]);
}
