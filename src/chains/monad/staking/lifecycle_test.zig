//! End-to-end staking lifecycle through `execute` / `syscall`, with exact balances,
//! storage and events. Scenario modeled on `test_staking_contract.cpp`
//! (`delegate_init`, `validator_compound`, `delegate_undelegate_withdraw_redelegate`).

const std = @import("std");
const testing = std.testing;
const staking = @import("mod.zig");
const support = @import("test_support.zig");
const keys = @import("keys.zig");
const constants = @import("constants.zig");
const events = @import("events.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");

const Address = staking.Address;
const MON = constants.MON;
const sel = constants.selector;
const sig = events.signature;
const word = support.word;

const ACTIVE: u256 = 10_000_000 * MON;
const S: u256 = ACTIVE + 1000 * MON;
/// 1 MON * 1e36 / S.
const A: u256 = 99990000999900009999000099990;
/// A + 1 MON * 1e36 / S.
const A2: u256 = 199980001999800019998000199980;
const R_ALICE: u256 = 99990000999900;
const R_AUTH: u256 = 999900009999000099;
/// 400 MON * (A2 - A) / 1e36.
const W: u256 = 39996000399960;

test "Monad staking: full lifecycle add, delegate, reward, claim, compound, undelegate, withdraw" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const s = env.mem.state();
    const auth = Address.fromU256(0xdeadbeef);
    const alice = Address.fromU256(0xa11ce);
    const bob = Address.fromU256(0xb0b);

    const v = try env.mustAddValidator(auth, ACTIVE, 0, 0x1000);
    try testing.expectEqual(@as(u64, 1), v.id);
    try support.expectLog(&env, 0, &.{ sig.VALIDATOR_CREATED, 1, auth.toU256() }, &.{0});
    try support.expectLog(&env, 1, &.{ sig.DELEGATE, 1, auth.toU256() }, &.{ ACTIVE, 2 });
    try support.expectLog(&env, 2, &.{ sig.VALIDATOR_STATUS_CHANGED, 1 }, &.{0});
    try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.valId(v.sign_address)));
    try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.ADDRESS_LAST_VAL_ID));
    try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.ADDRESS_VALSET_EXECUTION));
    try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.ADDRESS_VALSET_EXECUTION + 1));
    try testing.expectEqual(@as(u256, 1) << 1, env.get(keys.valBitsetBucket(1)));
    try testing.expectEqual(@as(u256, 1), env.get(keys.accumulator(2, 1) + 1));
    try testing.expectEqual(ACTIVE, env.get(keys.delegator(1, auth) + 3));
    try testing.expectEqual(@as(u256, 2) << 192, env.get(keys.delegator(1, auth) + 5));
    try testing.expectEqual(ACTIVE, env.balance(constants.STAKING_CA));

    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.DELEGATE, &.{1}, alice, 1000 * MON));
    try support.expectLog(&env, 3, &.{ sig.DELEGATE, 1, alice.toU256() }, &.{ 1000 * MON, 2 });
    try testing.expectEqual(@as(u256, 2), env.get(keys.accumulator(2, 1) + 1));
    try testing.expectEqual(S, env.get(keys.valExecution(1)));

    try testing.expectEqual(@as(?staking.StakingError, null), try env.snapshotSyscall());
    try testing.expectEqual(S, env.get(keys.consensusView(1)));
    try testing.expectEqual(@as(u256, 1) << 248, env.get(keys.ADDRESS_IN_BOUNDARY));
    // Delegation inside the epoch delay period activates at epoch + 2.
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.DELEGATE, &.{1}, bob, 5 * MON));
    try support.expectLog(&env, 4, &.{ sig.DELEGATE, 1, bob.toU256() }, &.{ 5 * MON, 3 });
    try testing.expectEqual(5 * MON, env.get(keys.delegator(1, bob) + 4));
    try testing.expectEqual(@as(u256, 3) << 128, env.get(keys.delegator(1, bob) + 5));

    try testing.expectEqual(@as(?staking.StakingError, null), try env.epochChange(2));
    try support.expectLog(&env, 5, &.{sig.EPOCH_CHANGED}, &.{ 1, 2 });
    try testing.expectEqual(@as(u256, 0), env.get(keys.ADDRESS_IN_BOUNDARY));

    try testing.expectEqual(@as(?staking.StakingError, null), try env.reward(v.sign_address, MON));
    try support.expectLog(&env, 6, &.{ sig.VALIDATOR_REWARDED, 1, constants.SYSTEM_SENDER.toU256() }, &.{ MON, 2 });
    try testing.expectEqual(A, env.get(keys.valExecution(1) + 1));
    try testing.expectEqual(MON, env.get(keys.valExecution(1) + 7));
    try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.ADDRESS_PROPOSER_VAL_ID));
    try testing.expectEqual(ACTIVE + 1006 * MON, env.balance(constants.STAKING_CA));

    const del_out = try env.view(sel.GET_DELEGATOR, &.{ 1, alice.toU256() });
    defer testing.allocator.free(del_out);
    try testing.expectEqual(@as(usize, 7 * 32), del_out.len);
    const expected_del = [_]u256{ 1000 * MON, A, R_ALICE, 0, 0, 0, 0 };
    for (expected_del, 0..) |w, i| try testing.expectEqual(w, word(del_out, i));

    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.CLAIM_REWARDS, &.{1}, alice, 0));
    try testing.expectEqual(R_ALICE, env.balance(alice));
    try support.expectLog(&env, 7, &.{ sig.CLAIM_REWARDS, 1, alice.toU256() }, &.{ R_ALICE, 2 });

    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.COMPOUND, &.{1}, auth, 0));
    try support.expectLog(&env, 8, &.{ sig.CLAIM_REWARDS, 1, auth.toU256() }, &.{ R_AUTH, 2 });
    try support.expectLog(&env, 9, &.{ sig.DELEGATE, 1, auth.toU256() }, &.{ R_AUTH, 3 });
    try testing.expectEqual(@as(u256, 1), env.get(keys.valExecution(1) + 7)); // floor dust
    try testing.expectEqual(@as(u256, 2), env.get(keys.accumulator(3, 1) + 1));
    try testing.expectEqual(A, env.get(keys.accumulator(3, 1)));

    const undelegate_args = [_]u256{ 1, 400 * MON, 0 };
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.UNDELEGATE, &undelegate_args, alice, 0));
    try support.expectLog(&env, 10, &.{ sig.UNDELEGATE, 1, alice.toU256() }, &.{ 0, 400 * MON, 3 });
    const wr = keys.withdrawalRequest(1, alice, 0);
    try testing.expectEqual(400 * MON, env.get(wr));
    try testing.expectEqual(A, env.get(wr + 1));
    try testing.expectEqual(@as(u256, 3) << 192, env.get(wr + 2));
    try testing.expectEqualStrings("withdrawal not ready", (try env.sendWords(sel.WITHDRAW, &.{ 1, 0 }, alice, 0)).?);
    try testing.expectEqual(400 * MON, env.get(wr)); // revert restored the cleared request

    try testing.expectEqual(@as(?staking.StakingError, null), try env.reward(v.sign_address, MON));
    try testing.expectEqual(A2, env.get(keys.valExecution(1) + 1));
    try env.nextEpoch();
    try testing.expectEqual(A2, env.get(keys.accumulator(3, 1)));
    try env.nextEpoch();
    try testing.expectEqual(@as(u64, 4), try keys.epoch(s).load());

    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.WITHDRAW, &.{ 1, 0 }, alice, 0));
    const last = env.mem.logs.items.len - 1;
    try support.expectLog(&env, last, &.{ sig.WITHDRAW, 1, alice.toU256() }, &.{ 0, 400 * MON + W, 4 });
    try testing.expectEqual(R_ALICE + 400 * MON + W, env.balance(alice));
    try testing.expectEqual(@as(u256, 0), env.get(wr));
    try testing.expectEqual(@as(u256, 2), env.get(keys.accumulator(3, 1) + 1));
    const paid = R_ALICE + 400 * MON + W;
    try testing.expectEqual(ACTIVE + 1007 * MON - paid, env.balance(constants.STAKING_CA));
    try testing.expectEqual(S + 5 * MON + R_AUTH - 400 * MON, env.get(keys.valExecution(1)));

    // Bob's boundary delegation promotes and compounds once epoch 3 is active.
    const bob_out = try env.view(sel.GET_DELEGATOR, &.{ 1, bob.toU256() });
    defer testing.allocator.free(bob_out);
    const expected_bob = [_]u256{ 5 * MON, A2, 0, 0, 0, 0, 0 };
    for (expected_bob, 0..) |w, i| try testing.expectEqual(w, word(bob_out, i));
    try testing.expectEqual(@as(u256, 1), env.get(keys.accumulator(3, 1) + 1));
}

test "Monad staking: getValidator, getEpoch, getProposerValId and getWithdrawalRequest encodings" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const auth = Address.fromU256(0xdeadbeef);
    const commission = MON / 10;
    const signed = try support.craftRaw(auth, ACTIVE, commission, 0x1000);
    const v = switch (try env.addSigned(signed, auth, ACTIVE)) {
        .ok => |val| val,
        .revert => return error.TestUnexpectedResult,
    };
    try env.nextEpoch();

    const out = try env.view(sel.GET_VALIDATOR, &.{v.id});
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 12 * 32 + 96 + 96), out.len);
    const head = [_]u256{ auth.toU256(), 0, ACTIVE, 0, commission, 0, ACTIVE, commission, 0, 0, 384, 480 };
    for (head, 0..) |w, i| try testing.expectEqual(w, word(out, i));
    try testing.expectEqual(@as(u256, 33), word(out, 12));
    try testing.expectEqualSlices(u8, signed.message[0..33], out[13 * 32 ..][0..33]);
    try testing.expectEqual(@as(u256, 48), word(out, 15));
    try testing.expectEqualSlices(u8, signed.message[33..81], out[16 * 32 ..][0..48]);

    try testing.expectEqual(@as(?staking.StakingError, null), try env.snapshotSyscall());
    const epoch_out = try env.view(sel.GET_EPOCH, &.{});
    defer testing.allocator.free(epoch_out);
    try testing.expectEqual(@as(u256, 2), word(epoch_out, 0));
    try testing.expectEqual(@as(u256, 1), word(epoch_out, 1));

    try testing.expectEqual(@as(?staking.StakingError, null), try env.reward(v.sign_address, 10 * MON));
    const proposer = try env.view(sel.GET_PROPOSER_VAL_ID, &.{});
    defer testing.allocator.free(proposer);
    try testing.expectEqual(@as(u256, 1), word(proposer, 0));
    // 10% commission credited to the auth delegator; the rest to the pool.
    const auth_del = delegator_mod.Delegator.at(env.mem.state(), 1, auth);
    try testing.expectEqual(MON, try auth_del.rewards().load());
    const val = validator.ValExecution.at(env.mem.state(), 1);
    try testing.expectEqual(9 * MON, try val.unclaimedRewards().load());

    const wr_out = try env.view(sel.GET_WITHDRAWAL_REQUEST, &.{ 1, auth.toU256(), 0 });
    defer testing.allocator.free(wr_out);
    try testing.expectEqual(@as(usize, 96), wr_out.len);
    try testing.expectEqual(@as(u256, 0), word(wr_out, 0));
}
