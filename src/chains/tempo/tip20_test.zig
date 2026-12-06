//! Unit tests of the TIP-20 precompile against `MemState`, with exact gas.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const storage = @import("storage.zig");
const system_contracts = @import("system_contracts.zig");
const tip20 = @import("tip20.zig");
const MemState = @import("mem_state_test.zig").MemState;

const testing = std.testing;
const Address = primitives.Address;
const Ctx = storage.Ctx;
const slots = tip20.slots;

const TOKEN = system_contracts.PATH_USD;
const ALICE = Address.fromU256(0xA11CE);
const BOB = Address.fromU256(0xB0B);
const CAROL = Address.fromU256(0xCA401);
const ISSUER = Address.fromU256(0x155);

/// Seed an initialized USD token with the allow-all policy and an issuer.
pub fn seedToken(mem: *MemState, token: Address) !void {
    try mem.setCode(token);
    try mem.set(token, slots.CURRENCY, storage.shortString("USD"));
    try mem.set(token, slots.NEXT_QUOTE_AND_POLICY, slots.policyWord(primitives.ZERO_ADDRESS, 1));
    try mem.set(token, slots.SUPPLY_CAP, std.math.maxInt(u128));
    try mem.set(token, slots.role(ISSUER, abi.tip20.ISSUER_ROLE), 1);
}

pub fn seedBalance(mem: *MemState, token: Address, account: Address, amount: u256) !void {
    try mem.set(token, slots.balance(account), amount);
    try mem.set(token, slots.TOTAL_SUPPLY, mem.get(token, slots.TOTAL_SUPPLY) + amount);
}

fn calldata(comptime selector: [4]u8, words: []const u256, buf: []u8) []const u8 {
    @memcpy(buf[0..4], &selector);
    for (words, 0..) |word, idx| std.mem.writeInt(u256, buf[4 + idx * 32 ..][0..32], word, .big);
    return buf[0 .. 4 + words.len * 32];
}

fn expectRevert(ctx: *Ctx, result: anyerror!void, comptime selector: [4]u8) !void {
    try testing.expectError(error.Revert, result);
    try testing.expectEqualSlices(u8, &selector, ctx.revertData()[0..4]);
}

fn outWord(ctx: *const Ctx) u256 {
    return std.mem.readInt(u256, ctx.output()[0..32], .big);
}

test "transfer to a fresh recipient costs exactly 48,074 gas and moves the balance" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try seedToken(&mem, TOKEN);
    try seedBalance(&mem, TOKEN, ALICE, 1_000_000);
    const st = mem.state();
    // The call target is warm when a transaction or CALL reaches the precompile.
    _ = try st.vtable.account(st.ctx, TOKEN);

    var ctx = Ctx{ .state = st, .gas_left = 100_000 };
    var buf: [100]u8 = undefined;
    const input = calldata(abi.tip20.transfer, &.{ storage.addressWord(BOB), 250_000 }, &buf);
    try tip20.call(&ctx, TOKEN, ALICE, input);

    // 18 input + 100 account + 2,100 paused + 2,100 policy + 100 keychain probe
    // + 2,100 sender balance + 8,400 sender rewards + 6,400 recipient rewards
    // + 2,900 sender write + 22,100 recipient create + 1,756 Transfer log.
    try testing.expectEqual(@as(u64, 100_000 - 48_074), ctx.gas_left);
    try testing.expectEqual(@as(u256, 1), outWord(&ctx));
    try testing.expectEqual(@as(u256, 750_000), mem.get(TOKEN, slots.balance(ALICE)));
    try testing.expectEqual(@as(u256, 250_000), mem.get(TOKEN, slots.balance(BOB)));
    try testing.expectEqual(@as(usize, 1), mem.logs.items.len);
    try testing.expectEqual(abi.tip20.Transfer, mem.logs.items[0].topic0);
    try testing.expectEqual(@as(usize, 3), mem.logs.items[0].topics);

    // A second transfer in the same transaction finds every slot warm and both
    // balances non-zero: 18 + 100*14 reads + 2 * (100 dirty write) ... recomputed below.
    ctx.gas_left = 100_000;
    try tip20.call(&ctx, TOKEN, ALICE, input);
    // 18 + 100 + 100 + 100 + 100 + 100 + 400 + 400 + 100 (dirty) + 200 (read + dirty) + 1,756.
    try testing.expectEqual(@as(u64, 100_000 - 3_374), ctx.gas_left);
    try testing.expectEqual(@as(u256, 500_000), mem.get(TOKEN, slots.balance(BOB)));
}

test "transfer rejects bad recipients, paused tokens, reject-all policy and overdrafts" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try seedToken(&mem, TOKEN);
    try seedBalance(&mem, TOKEN, ALICE, 100);
    var ctx = Ctx{ .state = mem.state(), .gas_left = 10_000_000 };
    var buf: [100]u8 = undefined;

    const to_zero = calldata(abi.tip20.transfer, &.{ 0, 1 }, &buf);
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, to_zero), abi.tip20.InvalidRecipient);
    const to_token = calldata(abi.tip20.transfer, &.{ storage.addressWord(TOKEN), 1 }, &buf);
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, to_token), abi.tip20.InvalidRecipient);

    const too_much = calldata(abi.tip20.transfer, &.{ storage.addressWord(BOB), 101 }, &buf);
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, too_much), abi.tip20.InsufficientBalance);
    try testing.expectEqual(@as(usize, 100), ctx.revertData().len);
    try testing.expectEqual(@as(u8, 100), ctx.revertData()[35]);
    try testing.expectEqual(@as(u8, 101), ctx.revertData()[67]);

    try mem.set(TOKEN, slots.NEXT_QUOTE_AND_POLICY, slots.policyWord(BOB, 0));
    const ok = calldata(abi.tip20.transfer, &.{ storage.addressWord(BOB), 1 }, &buf);
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, ok), abi.tip20.PolicyForbids);
    try mem.set(TOKEN, slots.NEXT_QUOTE_AND_POLICY, slots.policyWord(BOB, 7));
    try testing.expectError(error.Unmodeled, tip20.call(&ctx, TOKEN, ALICE, ok));

    try mem.set(TOKEN, slots.PAUSED, 1);
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, ok), abi.tip20.ContractPaused);
    try testing.expectEqual(@as(u256, 100), mem.get(TOKEN, slots.balance(ALICE)));
}

test "approve and transferFrom consume a finite allowance and keep an infinite one" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try seedToken(&mem, TOKEN);
    try seedBalance(&mem, TOKEN, ALICE, 1_000);
    var ctx = Ctx{ .state = mem.state(), .gas_left = 10_000_000 };
    var buf: [140]u8 = undefined;

    try tip20.call(&ctx, TOKEN, ALICE, calldata(abi.tip20.approve, &.{ storage.addressWord(BOB), 300 }, &buf));
    try testing.expectEqual(@as(u256, 1), outWord(&ctx));
    try tip20.call(&ctx, TOKEN, CAROL, calldata(
        abi.tip20.allowance,
        &.{ storage.addressWord(ALICE), storage.addressWord(BOB) },
        &buf,
    ));
    try testing.expectEqual(@as(u256, 300), outWord(&ctx));

    const pull = [_]u256{ storage.addressWord(ALICE), storage.addressWord(CAROL), 200 };
    try tip20.call(&ctx, TOKEN, BOB, calldata(abi.tip20.transfer_from, &pull, &buf));
    try testing.expectEqual(@as(u256, 100), mem.get(TOKEN, slots.allowance(ALICE, BOB)));
    try testing.expectEqual(@as(u256, 200), mem.get(TOKEN, slots.balance(CAROL)));
    try expectRevert(
        &ctx,
        tip20.call(&ctx, TOKEN, BOB, calldata(abi.tip20.transfer_from, &pull, &buf)),
        abi.tip20.InsufficientAllowance,
    );

    try mem.set(TOKEN, slots.allowance(ALICE, BOB), std.math.maxInt(u256));
    const memo = [_]u256{ storage.addressWord(ALICE), storage.addressWord(CAROL), 50, 0xfeed };
    mem.logs.clearRetainingCapacity();
    try tip20.call(&ctx, TOKEN, BOB, calldata(abi.tip20.transfer_from_with_memo, &memo, &buf));
    try testing.expectEqual(std.math.maxInt(u256), mem.get(TOKEN, slots.allowance(ALICE, BOB)));
    try testing.expectEqual(@as(usize, 2), mem.logs.items.len);
    try testing.expectEqual(abi.tip20.TransferWithMemo, mem.logs.items[1].topic0);
    try testing.expectEqual(@as(usize, 4), mem.logs.items[1].topics);
}

test "mint and burn require the issuer role, respect the cap and conserve supply" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try seedToken(&mem, TOKEN);
    try mem.set(TOKEN, slots.SUPPLY_CAP, 1_000);
    var ctx = Ctx{ .state = mem.state(), .gas_left = 10_000_000 };
    var buf: [100]u8 = undefined;

    const mint_bob = calldata(abi.tip20.mint, &.{ storage.addressWord(BOB), 600 }, &buf);
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, mint_bob), abi.tip20.Unauthorized);
    try tip20.call(&ctx, TOKEN, ISSUER, mint_bob);
    try testing.expectEqual(@as(usize, 0), ctx.output().len);
    try testing.expectEqual(@as(u256, 600), mem.get(TOKEN, slots.TOTAL_SUPPLY));
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ISSUER, mint_bob), abi.tip20.SupplyCapExceeded);

    try tip20.call(&ctx, TOKEN, ISSUER, calldata(abi.tip20.mint, &.{ storage.addressWord(ISSUER), 400 }, &buf));
    try tip20.call(&ctx, TOKEN, ISSUER, calldata(abi.tip20.burn, &.{150}, &buf));
    try testing.expectEqual(@as(u256, 850), mem.get(TOKEN, slots.TOTAL_SUPPLY));
    try testing.expectEqual(@as(u256, 250), mem.get(TOKEN, slots.balance(ISSUER)));
    try expectRevert(
        &ctx,
        tip20.call(&ctx, TOKEN, ISSUER, calldata(abi.tip20.burn, &.{251}, &buf)),
        abi.tip20.InsufficientBalance,
    );
    try testing.expectEqual(
        mem.get(TOKEN, slots.TOTAL_SUPPLY),
        mem.get(TOKEN, slots.balance(ISSUER)) + mem.get(TOKEN, slots.balance(BOB)),
    );
}

test "dispatch: views, static calls, unknown and unmodeled selectors, uninitialized token" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try seedToken(&mem, TOKEN);
    try seedBalance(&mem, TOKEN, ALICE, 77);
    var ctx = Ctx{ .state = mem.state(), .gas_left = 10_000_000, .is_static = true };
    var buf: [100]u8 = undefined;

    try tip20.call(&ctx, TOKEN, BOB, calldata(abi.tip20.balance_of, &.{storage.addressWord(ALICE)}, &buf));
    try testing.expectEqual(@as(u256, 77), outWord(&ctx));
    try tip20.call(&ctx, TOKEN, BOB, calldata(abi.tip20.decimals, &.{}, &buf));
    try testing.expectEqual(@as(u256, 6), outWord(&ctx));
    try tip20.call(&ctx, TOKEN, BOB, calldata(abi.tip20.transfer_policy_id, &.{}, &buf));
    try testing.expectEqual(@as(u256, 1), outWord(&ctx));
    try tip20.call(&ctx, TOKEN, BOB, calldata(abi.tip20.total_supply, &.{}, &buf));
    try testing.expectEqual(@as(u256, 77), outWord(&ctx));
    try tip20.call(&ctx, TOKEN, BOB, calldata(
        abi.tip20.has_role,
        &.{ storage.addressWord(ISSUER), abi.tip20.ISSUER_ROLE },
        &buf,
    ));
    try testing.expectEqual(@as(u256, 1), outWord(&ctx));

    const send = calldata(abi.tip20.transfer, &.{ storage.addressWord(BOB), 1 }, &buf);
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, send), abi.StaticCallNotAllowed);
    try testing.expectError(error.Revert, tip20.call(&ctx, TOKEN, ALICE, send[0..40]));
    try testing.expectEqual(@as(usize, 0), ctx.revertData().len);

    ctx.is_static = false;
    try expectRevert(&ctx, tip20.call(&ctx, TOKEN, ALICE, &.{ 1, 2, 3, 4 }), abi.UnknownFunctionSelector);
    try testing.expectError(error.Unmodeled, tip20.call(&ctx, TOKEN, ALICE, &abi.selector("name()")));
    try testing.expectError(error.Halt, tip20.call(&ctx, TOKEN, ALICE, &.{ 1, 2 }));
    const other = system_contracts.tip20Address(9);
    try expectRevert(&ctx, tip20.call(&ctx, other, ALICE, send), abi.tip20.Uninitialized);
    ctx.gas_left = 17;
    try testing.expectError(error.OutOfGas, tip20.call(&ctx, TOKEN, ALICE, send));
}

test "fee pre/post transfers conserve balances and settle opted-in rewards" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    try seedToken(&mem, TOKEN);
    try seedBalance(&mem, TOKEN, ALICE, 10_000);
    const fm = system_contracts.TIP_FEE_MANAGER;
    var ctx = Ctx{ .state = mem.state(), .metered = false };

    try tip20.transferFeePreTx(&ctx, TOKEN, ALICE, 900);
    try testing.expectEqual(@as(u256, 9_100), mem.get(TOKEN, slots.balance(ALICE)));
    try testing.expectEqual(@as(u256, 900), mem.get(TOKEN, slots.balance(fm)));
    try tip20.transferFeePostTx(&ctx, TOKEN, ALICE, 600, 300);
    try testing.expectEqual(@as(u256, 9_700), mem.get(TOKEN, slots.balance(ALICE)));
    try testing.expectEqual(@as(u256, 300), mem.get(TOKEN, slots.balance(fm)));
    try testing.expectEqual(@as(usize, 1), mem.logs.items.len);
    try testing.expectError(error.Revert, tip20.transferFeePreTx(&ctx, TOKEN, BOB, 1));

    // Alice opts in to rewards (recipient = herself) with 2e18 per token accrued:
    // paying a fee settles 9,700 * 2 = 19,400 of reward and shrinks opted-in supply.
    const info = slots.rewardInfo(ALICE);
    try mem.set(TOKEN, info, storage.addressWord(ALICE));
    try mem.set(TOKEN, slots.GLOBAL_REWARD_PER_TOKEN, 2 * tip20.ACC_PRECISION);
    try mem.set(TOKEN, slots.OPTED_IN_SUPPLY, 9_700);
    try tip20.transferFeePreTx(&ctx, TOKEN, ALICE, 700);
    try testing.expectEqual(@as(u256, 19_400), mem.get(TOKEN, info + 2));
    try testing.expectEqual(2 * tip20.ACC_PRECISION, mem.get(TOKEN, info + 1));
    try testing.expectEqual(@as(u256, 9_000), mem.get(TOKEN, slots.OPTED_IN_SUPPLY));
    try tip20.transfer(&ctx, TOKEN, ALICE, BOB, 1_000);
    try testing.expectEqual(@as(u256, 8_000), mem.get(TOKEN, slots.OPTED_IN_SUPPLY));
    try testing.expectEqual(@as(u256, 8_000), try tip20.balanceOf(&ctx, TOKEN, ALICE));
}
