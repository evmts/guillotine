//! Unit tests of the fee manager and Fee AMM against `MemState`.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const fee_manager = @import("fee_manager.zig");
const fees = @import("fees.zig");
const storage = @import("storage.zig");
const system_contracts = @import("system_contracts.zig");
const tip20 = @import("tip20.zig");
const tip20_test = @import("tip20_test.zig");
const MemState = @import("mem_state_test.zig").MemState;

const testing = std.testing;
const Address = primitives.Address;
const Ctx = storage.Ctx;
const aw = storage.addressWord;
const slots = fee_manager.slots;
const FM = fee_manager.ADDRESS;

const USD_A = system_contracts.PATH_USD;
const USD_B = system_contracts.tip20Address(2);
const ALICE = Address.fromU256(0xA11CE);
const LP = Address.fromU256(0x11D);
const VALIDATOR = Address.fromU256(0x7A1);

fn calldata(comptime selector: [4]u8, words: []const u256, buf: []u8) []const u8 {
    @memcpy(buf[0..4], &selector);
    for (words, 0..) |word, idx| std.mem.writeInt(u256, buf[4 + idx * 32 ..][0..32], word, .big);
    return buf[0 .. 4 + words.len * 32];
}

fn outWord(ctx: *const Ctx, index: usize) u256 {
    return std.mem.readInt(u256, ctx.output()[index * 32 ..][0..32], .big);
}

fn expectRevert(ctx: *Ctx, result: anyerror!void, comptime selector: [4]u8) !void {
    try testing.expectError(error.Revert, result);
    try testing.expectEqualSlices(u8, &selector, ctx.revertData()[0..4]);
}

fn balance(mem: *const MemState, token: Address, account: Address) u256 {
    return mem.get(token, tip20.slots.balance(account));
}

test "same-token fee: pre-charge, refund and validator credit conserve the token" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try tip20_test.seedToken(&mem, USD_A);
    try tip20_test.seedBalance(&mem, USD_A, ALICE, 5_000);
    var ctx = Ctx{ .state = mem.state(), .metered = false };

    const s = try fees.settle(100_000, 48_074, 10_000_000_000, false);
    try fee_manager.collectFeePreTx(&ctx, ALICE, USD_A, s.collected, VALIDATOR);
    try testing.expectEqual(@as(u256, 4_000), balance(&mem, USD_A, ALICE));
    try testing.expectEqual(@as(u256, 1_000), balance(&mem, USD_A, FM));
    const credit = try fee_manager.collectFeePostTx(&ctx, ALICE, s.spent, s.refund, USD_A, VALIDATOR);
    try testing.expectEqual(@as(u256, 481), credit);
    try testing.expectEqual(@as(u256, 4_519), balance(&mem, USD_A, ALICE));
    try testing.expectEqual(@as(u256, 481), balance(&mem, USD_A, FM));
    try testing.expectEqual(@as(u256, 481), mem.get(FM, slots.collectedFees(VALIDATOR, USD_A)));

    // distributeFees pays the validator and zeroes the ledger; a second call is a no-op.
    ctx.metered = true;
    ctx.gas_left = 1_000_000;
    var buf: [100]u8 = undefined;
    const input = calldata(abi.fee_manager.distribute_fees, &.{ aw(VALIDATOR), aw(USD_A) }, &buf);
    try fee_manager.call(&ctx, ALICE, input);
    try testing.expectEqual(@as(u256, 481), balance(&mem, USD_A, VALIDATOR));
    try testing.expectEqual(@as(u256, 0), balance(&mem, USD_A, FM));
    try testing.expectEqual(@as(u256, 0), mem.get(FM, slots.collectedFees(VALIDATOR, USD_A)));
    try fee_manager.call(&ctx, ALICE, input);
    try testing.expectEqual(@as(u256, 481), balance(&mem, USD_A, VALIDATOR));
    try testing.expectEqual(@as(u256, 5_000), balance(&mem, USD_A, ALICE) + balance(&mem, USD_A, VALIDATOR));

    try expectRevert(
        &ctx,
        fee_manager.collectFeePreTx(&ctx, ALICE, VALIDATOR, 1, VALIDATOR),
        abi.tip20.InvalidToken,
    );
    try expectRevert(
        &ctx,
        fee_manager.collectFeePreTx(&ctx, ALICE, USD_A, 1_000_000, VALIDATOR),
        abi.tip20.InsufficientBalance,
    );
}

test "cross-token fee swaps through the pool at 0.9970 and needs liquidity up front" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try tip20_test.seedToken(&mem, USD_A);
    try tip20_test.seedToken(&mem, USD_B);
    try tip20_test.seedBalance(&mem, USD_B, ALICE, 5_000);
    try mem.set(FM, slots.validatorToken(VALIDATOR), aw(USD_A));
    var ctx = Ctx{ .state = mem.state(), .metered = false };
    const pool_slot = slots.pool(fees.poolId(USD_B, USD_A));

    // Empty pool: the transaction is not admitted.
    try expectRevert(
        &ctx,
        fee_manager.collectFeePreTx(&ctx, ALICE, USD_B, 1_000, VALIDATOR),
        abi.fee_manager.InsufficientLiquidity,
    );
    // 996 < 997 = 1,000 * 0.9970: still not enough.
    try mem.set(FM, pool_slot, (fees.Pool{ .reserve_validator_token = 996 }).encode());
    try expectRevert(
        &ctx,
        fee_manager.collectFeePreTx(&ctx, ALICE, USD_B, 1_000, VALIDATOR),
        abi.fee_manager.InsufficientLiquidity,
    );
    try mem.set(FM, pool_slot, (fees.Pool{ .reserve_validator_token = 10_000 }).encode());
    try mem.set(USD_A, tip20.slots.balance(FM), 10_000);
    // MemState has no transaction rollback: undo the two refused pre-charges by hand.
    try mem.set(USD_B, tip20.slots.balance(ALICE), 5_000);
    try mem.set(USD_B, tip20.slots.balance(FM), 0);

    try fee_manager.collectFeePreTx(&ctx, ALICE, USD_B, 1_000, VALIDATOR);
    const credit = try fee_manager.collectFeePostTx(&ctx, ALICE, 481, 519, USD_B, VALIDATOR);
    try testing.expectEqual(@as(u256, 479), credit);
    const pool = fees.Pool.decode(mem.get(FM, pool_slot));
    try testing.expectEqual(@as(u128, 481), pool.reserve_user_token);
    try testing.expectEqual(@as(u128, 10_000 - 479), pool.reserve_validator_token);
    try testing.expectEqual(@as(u256, 479), mem.get(FM, slots.collectedFees(VALIDATOR, USD_A)));
    try testing.expectEqual(@as(u256, 4_519), balance(&mem, USD_B, ALICE));
    try testing.expectEqual(@as(u256, 481), balance(&mem, USD_B, FM));
    // Fee manager custody of the validator token covers pool reserve + validator ledger.
    try testing.expectEqual(@as(u256, 10_000), @as(u256, pool.reserve_validator_token) + credit);
}

test "setUserToken and setValidatorToken validate the token and the caller" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try tip20_test.seedToken(&mem, USD_A);
    try tip20_test.seedToken(&mem, USD_B);
    try mem.set(USD_B, tip20.slots.CURRENCY, storage.shortString("EUR"));
    var ctx = Ctx{ .state = mem.state(), .gas_left = 10_000_000, .beneficiary = VALIDATOR };
    var buf: [100]u8 = undefined;

    try fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.set_user_token, &.{aw(USD_A)}, &buf));
    try testing.expect((try fee_manager.userToken(&ctx, ALICE)).equals(USD_A));
    try fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.user_tokens, &.{aw(ALICE)}, &buf));
    try testing.expectEqual(aw(USD_A), outWord(&ctx, 0));
    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.set_user_token, &.{aw(USD_B)}, &buf)),
        abi.tip20.InvalidCurrency,
    );
    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.set_user_token, &.{aw(ALICE)}, &buf)),
        abi.fee_manager.InvalidToken,
    );
    const undeployed = system_contracts.tip20Address(77);
    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.set_user_token, &.{aw(undeployed)}, &buf)),
        abi.fee_manager.InvalidToken,
    );

    // A validator cannot change its token inside its own block.
    var validator_buf: [36]u8 = undefined;
    const set_validator = calldata(abi.fee_manager.set_validator_token, &.{aw(USD_A)}, &validator_buf);
    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, VALIDATOR, set_validator),
        abi.fee_manager.CannotChangeWithinBlock,
    );
    try fee_manager.call(&ctx, ALICE, set_validator);
    try fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.validator_tokens, &.{aw(ALICE)}, &buf));
    try testing.expectEqual(aw(USD_A), outWord(&ctx, 0));
    try fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.validator_tokens, &.{aw(LP)}, &buf));
    try testing.expectEqual(aw(system_contracts.PATH_USD), outWord(&ctx, 0));

    ctx.is_static = true;
    try expectRevert(&ctx, fee_manager.call(&ctx, ALICE, set_validator), abi.StaticCallNotAllowed);
    try expectRevert(&ctx, fee_manager.call(&ctx, ALICE, &.{ 1, 2, 3, 4 }), abi.UnknownFunctionSelector);
}

test "Fee AMM mint, rebalanceSwap and burn keep reserves and custody in step" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try tip20_test.seedToken(&mem, USD_A);
    try tip20_test.seedToken(&mem, USD_B);
    try tip20_test.seedBalance(&mem, USD_A, LP, 5_000_000);
    var ctx = Ctx{ .state = mem.state(), .gas_left = 100_000_000 };
    var buf: [140]u8 = undefined;
    const id = fees.poolId(USD_B, USD_A);

    // First mint of 1,000,000 validator token: liquidity = 500,000 - 1,000 locked.
    const mint_args = [_]u256{ aw(USD_B), aw(USD_A), 1_000_000, aw(LP) };
    try fee_manager.call(&ctx, LP, calldata(abi.fee_manager.mint, &mint_args, &buf));
    try testing.expectEqual(@as(u256, 499_000), outWord(&ctx, 0));
    try testing.expectEqual(@as(u256, 500_000), mem.get(FM, slots.totalSupply(id)));
    try testing.expectEqual(@as(u256, 499_000), mem.get(FM, slots.liquidityBalance(id, LP)));
    try testing.expectEqual(@as(u256, 1_000_000), balance(&mem, USD_A, FM));
    try fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.get_pool, &.{ aw(USD_B), aw(USD_A) }, &buf));
    try testing.expectEqual(@as(u256, 0), outWord(&ctx, 0));
    try testing.expectEqual(@as(u256, 1_000_000), outWord(&ctx, 1));
    try fee_manager.call(&ctx, ALICE, calldata(abi.fee_manager.get_pool_id, &.{ aw(USD_B), aw(USD_A) }, &buf));
    try testing.expectEqual(id, outWord(&ctx, 0));

    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, LP, calldata(abi.fee_manager.mint, &.{ aw(USD_A), aw(USD_A), 1, aw(LP) }, &buf)),
        abi.fee_manager.IdenticalAddresses,
    );
    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, LP, calldata(abi.fee_manager.mint, &.{ aw(USD_A), aw(USD_B), 2_000, aw(LP) }, &buf)),
        abi.fee_manager.InsufficientLiquidity,
    );

    // A fee swap leaves 10,000 user token in the pool; an arbitrageur takes it out
    // for 10,000 * 0.9985 + 1 = 9,986 validator token.
    var swapped = fees.Pool.decode(mem.get(FM, slots.pool(id)));
    try swapped.applySwap(10_000, 9_970);
    try mem.set(FM, slots.pool(id), swapped.encode());
    try mem.set(USD_B, tip20.slots.balance(FM), 10_000);
    try mem.set(USD_A, tip20.slots.balance(FM), 1_000_000 - 9_970);
    const rebalance = [_]u256{ aw(USD_B), aw(USD_A), 10_000, aw(LP) };
    try fee_manager.call(&ctx, LP, calldata(abi.fee_manager.rebalance_swap, &rebalance, &buf));
    try testing.expectEqual(@as(u256, 9_986), outWord(&ctx, 0));
    const after = fees.Pool.decode(mem.get(FM, slots.pool(id)));
    try testing.expectEqual(@as(u128, 0), after.reserve_user_token);
    try testing.expectEqual(@as(u128, 1_000_000 - 9_970 + 9_986), after.reserve_validator_token);
    try testing.expectEqual(@as(u256, 10_000), balance(&mem, USD_B, LP));
    try testing.expectEqual(@as(u256, after.reserve_validator_token), balance(&mem, USD_A, FM));
    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, LP, calldata(abi.fee_manager.rebalance_swap, &rebalance, &buf)),
        abi.fee_manager.InvalidAmount,
    );

    // Burn all LP liquidity: 499,000 / 500,000 of the validator reserve.
    const burn_args = [_]u256{ aw(USD_B), aw(USD_A), 499_000, aw(LP) };
    try fee_manager.call(&ctx, LP, calldata(abi.fee_manager.burn, &burn_args, &buf));
    const expected_out = @as(u256, 499_000) * after.reserve_validator_token / 500_000;
    try testing.expectEqual(@as(u256, 0), outWord(&ctx, 0));
    try testing.expectEqual(expected_out, outWord(&ctx, 1));
    try testing.expectEqual(@as(u256, 1_000), mem.get(FM, slots.totalSupply(id)));
    const left = fees.Pool.decode(mem.get(FM, slots.pool(id)));
    try testing.expectEqual(@as(u256, left.reserve_validator_token), balance(&mem, USD_A, FM));
    try expectRevert(
        &ctx,
        fee_manager.call(&ctx, LP, calldata(abi.fee_manager.burn, &burn_args, &buf)),
        abi.fee_manager.InsufficientLiquidity,
    );
}
