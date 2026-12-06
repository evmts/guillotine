//! Fee manager precompile (`0xfeec…`): fee-token preferences and protocol fee
//! collection around every transaction.
//!
//! Mirrors `tempoxyz/tempo` `crates/precompiles/src/tip_fee_manager/{mod,dispatch}.rs`
//! at T0. The Fee AMM half of the contract (`mint`, `burn`, `rebalanceSwap`) lives
//! in `fee_amm.zig`. T0 has no liquidity reservation (T1C) and no two-hop route (T5).

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const fees = @import("fees.zig");
const fee_amm = @import("fee_amm.zig");
const storage = @import("storage.zig");
const system_contracts = @import("system_contracts.zig");
const tip20 = @import("tip20.zig");

pub const Address = primitives.Address;
const Ctx = storage.Ctx;
const sel = abi.fee_manager;
const aw = storage.addressWord;
pub const ADDRESS = system_contracts.TIP_FEE_MANAGER;

/// Storage slots (`fee_manager.layout.json`).
pub const slots = struct {
    pub const VALIDATOR_TOKENS: u256 = 0;
    pub const USER_TOKENS: u256 = 1;
    pub const COLLECTED_FEES: u256 = 2;
    pub const POOLS: u256 = 3;
    pub const TOTAL_SUPPLY: u256 = 4;
    pub const LIQUIDITY_BALANCES: u256 = 5;

    pub fn validatorToken(validator: Address) u256 {
        return storage.mapSlot(aw(validator), VALIDATOR_TOKENS);
    }
    pub fn userToken(user: Address) u256 {
        return storage.mapSlot(aw(user), USER_TOKENS);
    }
    pub fn collectedFees(validator: Address, token: Address) u256 {
        return storage.mapSlot2(aw(validator), aw(token), COLLECTED_FEES);
    }
    pub fn pool(pool_id: u256) u256 {
        return storage.mapSlot(pool_id, POOLS);
    }
    pub fn totalSupply(pool_id: u256) u256 {
        return storage.mapSlot(pool_id, TOTAL_SUPPLY);
    }
    pub fn liquidityBalance(pool_id: u256, user: Address) u256 {
        return storage.mapSlot2(pool_id, aw(user), LIQUIDITY_BALANCES);
    }
};

/// `get_validator_token`: the validator's preference, PathUSD when unset.
pub fn validatorToken(ctx: *Ctx, beneficiary: Address) anyerror!Address {
    const word = try ctx.sload(ADDRESS, slots.validatorToken(beneficiary));
    if (word == 0) return system_contracts.DEFAULT_FEE_TOKEN;
    return storage.wordAddress(word);
}

/// `user_tokens`: the user's stored preference, zero when unset.
pub fn userToken(ctx: *Ctx, user: Address) anyerror!Address {
    return storage.wordAddress(try ctx.sload(ADDRESS, slots.userToken(user)));
}

/// `collect_fee_pre_tx`: take `max_amount` of `fee_token` from `payer` and, when the
/// validator wants another token, require the direct pool to cover the swap.
pub fn collectFeePreTx(
    ctx: *Ctx,
    payer: Address,
    fee_token: Address,
    max_amount: u256,
    beneficiary: Address,
) anyerror!void {
    const wanted = try validatorToken(ctx, beneficiary);
    if (!system_contracts.isTip20(fee_token)) return ctx.revert(abi.tip20.InvalidToken);
    try tip20.ensureTransferAuthorized(ctx, fee_token);
    try tip20.transferFeePreTx(ctx, fee_token, payer, max_amount);
    if (fee_token.equals(wanted)) return;
    const amount_out = fees.computeAmountOut(max_amount) orelse return abi.panicUnderOverflow(ctx);
    const pool = fees.Pool.decode(try ctx.sload(ADDRESS, slots.pool(fees.poolId(fee_token, wanted))));
    if (!pool.hasEnoughValidatorToken(amount_out)) return ctx.revert(sel.InsufficientLiquidity);
}

/// `execute_fee_swap`: move `amount_in` user token into the pool at the fixed rate.
fn executeFeeSwap(ctx: *Ctx, user_token: Address, wanted: Address, amount_in: u256) anyerror!void {
    const amount_out = fees.computeAmountOut(amount_in) orelse return abi.panicUnderOverflow(ctx);
    const slot = slots.pool(fees.poolId(user_token, wanted));
    var pool = fees.Pool.decode(try ctx.sload(ADDRESS, slot));
    pool.applySwap(amount_in, amount_out) catch |err| switch (err) {
        error.InsufficientLiquidity => return ctx.revert(sel.InsufficientLiquidity),
        error.UnderOverflow => return abi.panicUnderOverflow(ctx),
    };
    try ctx.sstore(ADDRESS, slot, pool.encode());
}

/// `collect_fee_post_tx`: refund the unused fee, swap the spent part if needed, and
/// credit the validator. Returns the amount credited in the validator's token.
pub fn collectFeePostTx(
    ctx: *Ctx,
    payer: Address,
    spent: u256,
    refund: u256,
    fee_token: Address,
    beneficiary: Address,
) anyerror!u256 {
    if (!system_contracts.isTip20(fee_token)) return ctx.revert(abi.tip20.InvalidToken);
    try tip20.transferFeePostTx(ctx, fee_token, payer, refund, spent);
    try ctx.chargeTransientAccess();
    const wanted = try validatorToken(ctx, beneficiary);
    var credit = spent;
    if (!fee_token.equals(wanted)) {
        if (spent != 0) try executeFeeSwap(ctx, fee_token, wanted, spent);
        credit = fees.computeAmountOut(spent) orelse return abi.panicUnderOverflow(ctx);
    }
    if (credit == 0) return 0;
    const slot = slots.collectedFees(beneficiary, wanted);
    const current = try ctx.sload(ADDRESS, slot);
    const next = std.math.add(u256, current, credit) catch return abi.panicUnderOverflow(ctx);
    try ctx.sstore(ADDRESS, slot, next);
    return credit;
}

/// `TIP20Factory::is_tip20`: TIP-20 prefix and deployed code.
fn isDeployedTip20(ctx: *Ctx, token: Address) anyerror!bool {
    if (!system_contracts.isTip20(token)) return false;
    return ctx.hasCode(token);
}

fn setUserToken(ctx: *Ctx, sender: Address, token: Address) anyerror!void {
    if (!try isDeployedTip20(ctx, token)) return ctx.revert(sel.InvalidToken);
    try tip20.validateUsdCurrency(ctx, token);
    try ctx.sstore(ADDRESS, slots.userToken(sender), aw(token));
    try ctx.emit(ADDRESS, &.{ sel.UserTokenSet, aw(sender), aw(token) }, &.{});
}

fn setValidatorToken(ctx: *Ctx, sender: Address, token: Address) anyerror!void {
    if (!try isDeployedTip20(ctx, token)) return ctx.revert(sel.InvalidToken);
    if (sender.equals(ctx.beneficiary)) return ctx.revert(sel.CannotChangeWithinBlock);
    try tip20.validateUsdCurrency(ctx, token);
    try ctx.sstore(ADDRESS, slots.validatorToken(sender), aw(token));
    try ctx.emit(ADDRESS, &.{ sel.ValidatorTokenSet, aw(sender), aw(token) }, &.{});
}

/// `distribute_fees`: pay a validator its accumulated fees. Anyone may call it.
fn distributeFees(ctx: *Ctx, validator: Address, token: Address) anyerror!void {
    const slot = slots.collectedFees(validator, token);
    const amount = try ctx.sload(ADDRESS, slot);
    if (amount == 0) return;
    try ctx.sstore(ADDRESS, slot, 0);
    if (!system_contracts.isTip20(token)) return ctx.revert(abi.tip20.InvalidToken);
    try tip20.transfer(ctx, token, ADDRESS, validator, amount);
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, amount, .big);
    try ctx.emit(ADDRESS, &.{ sel.FeesDistributed, aw(validator), aw(token) }, &data);
}

fn is(input_sel: [4]u8, comptime wanted: [4]u8) bool {
    return std.mem.eql(u8, &input_sel, &wanted);
}

fn requireMutable(ctx: *Ctx) storage.Error!void {
    if (ctx.is_static) return ctx.revert(abi.StaticCallNotAllowed);
}

fn callView(ctx: *Ctx, s: [4]u8, args: abi.Args) anyerror!bool {
    if (is(s, sel.user_tokens)) {
        ctx.ret(&.{aw(try userToken(ctx, try args.address(0)))});
    } else if (is(s, sel.validator_tokens)) {
        ctx.ret(&.{aw(try validatorToken(ctx, try args.address(0)))});
    } else if (is(s, sel.collected_fees)) {
        const validator = try args.address(0);
        ctx.ret(&.{try ctx.sload(ADDRESS, slots.collectedFees(validator, try args.address(1)))});
    } else if (is(s, sel.m)) {
        ctx.ret(&.{fees.M});
    } else if (is(s, sel.n)) {
        ctx.ret(&.{fees.N});
    } else if (is(s, sel.scale)) {
        ctx.ret(&.{fees.SCALE});
    } else if (is(s, sel.min_liquidity)) {
        ctx.ret(&.{fees.MIN_LIQUIDITY});
    } else if (is(s, sel.get_pool_id)) {
        const user_token = try args.address(0);
        ctx.ret(&.{fees.poolId(user_token, try args.address(1))});
    } else if (is(s, sel.get_pool) or is(s, sel.pools)) {
        const id = if (is(s, sel.pools)) try args.word(0) else blk: {
            const user_token = try args.address(0);
            break :blk fees.poolId(user_token, try args.address(1));
        };
        const pool = fees.Pool.decode(try ctx.sload(ADDRESS, slots.pool(id)));
        ctx.ret(&.{ pool.reserve_user_token, pool.reserve_validator_token });
    } else if (is(s, sel.total_supply)) {
        ctx.ret(&.{try ctx.sload(ADDRESS, slots.totalSupply(try args.word(0)))});
    } else if (is(s, sel.liquidity_balances)) {
        const id = try args.word(0);
        ctx.ret(&.{try ctx.sload(ADDRESS, slots.liquidityBalance(id, try args.address(1)))});
    } else return false;
    return true;
}

fn callMutate(ctx: *Ctx, caller: Address, s: [4]u8, args: abi.Args) anyerror!bool {
    if (is(s, sel.set_user_token)) {
        const token = try args.address(0);
        try requireMutable(ctx);
        try setUserToken(ctx, caller, token);
    } else if (is(s, sel.set_validator_token)) {
        const token = try args.address(0);
        try requireMutable(ctx);
        try setValidatorToken(ctx, caller, token);
    } else if (is(s, sel.distribute_fees)) {
        const validator = try args.address(0);
        const token = try args.address(1);
        try requireMutable(ctx);
        try distributeFees(ctx, validator, token);
    } else if (is(s, sel.mint) or is(s, sel.burn) or is(s, sel.rebalance_swap)) {
        const op = fee_amm.Op{
            .user_token = try args.address(0),
            .validator_token = try args.address(1),
            .amount = try args.word(2),
            .to = try args.address(3),
        };
        try requireMutable(ctx);
        if (is(s, sel.mint)) {
            ctx.ret(&.{try fee_amm.mint(ctx, caller, op)});
        } else if (is(s, sel.burn)) {
            const out = try fee_amm.burn(ctx, caller, op);
            ctx.ret(&.{ out.user_token, out.validator_token });
        } else {
            ctx.ret(&.{try fee_amm.rebalanceSwap(ctx, caller, op)});
        }
    } else return false;
    return true;
}

/// `TipFeeManager::call`: input cost, then ABI dispatch over both interfaces.
pub fn call(ctx: *Ctx, caller: Address, input: []const u8) anyerror!void {
    ctx.out_len = 0;
    try ctx.chargeInput(input.len);
    const s = abi.selectorOf(input) orelse return error.Halt;
    const args = abi.Args.init(ctx, input);
    if (try callView(ctx, s, args)) return;
    if (try callMutate(ctx, caller, s, args)) return;
    return abi.unknownSelector(ctx, s);
}

test {
    _ = @import("fee_manager_test.zig");
}
