//! Every revert reason reachable through `execute` and `syscall`, with the exact
//! upstream message bytes. Modeled on `test_staking_contract.cpp`
//! (`add_validator_revert_*`, `nonpayable_functions_revert`,
//! `validator_external_rewards_failure_conditions`, `auth_address_conflicts_with_linked_list`).
//! Not reachable upstream either: "unknown delegator" (never returned) and
//! "division by zero" (every divisor is a nonzero constant or a checked nonzero stake).

const std = @import("std");
const testing = std.testing;
const staking = @import("mod.zig");
const support = @import("test_support.zig");
const keys = @import("keys.zig");
const constants = @import("constants.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");

const Address = staking.Address;
const MON = constants.MON;
const sel = constants.selector;
const ACTIVE: u256 = 10_000_000 * MON;
const MIN_AUTH: u256 = constants.limits.min_auth_address_stake;

fn expectRevert(expected: []const u8, got: ?[]const u8) !void {
    try testing.expectEqualStrings(expected, got orelse return error.TestExpectedRevert);
}

fn expectAddRevert(expected: []const u8, res: support.Env.AddResult) !void {
    switch (res) {
        .ok => return error.TestExpectedRevert,
        .revert => |msg| try testing.expectEqualStrings(expected, msg),
    }
}

test "Monad staking: addValidator reverts" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const auth = Address.fromU256(0xababab);

    try expectAddRevert("insufficient stake", try env.addValidator(auth, 1, 0, 0x1000));
    try expectAddRevert("commission too high", try env.addValidator(auth, MIN_AUTH, MON + 1, 0x1000));
    // Signed stake differs from msg.value.
    const unsigned_value = try support.craftRaw(auth, MIN_AUTH, 0, 1);
    try expectAddRevert("invalid input", try env.addSigned(unsigned_value, auth, 2 * MIN_AUTH));

    var bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    bad.message[0] = 0x05;
    bad.secp_sig = try support.signSecp(&bad.message, 0x1000);
    try expectAddRevert("invalid secp pubkey", try env.addSigned(bad, auth, MIN_AUTH));

    bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    @memset(bad.secp_sig[0..32], 0xff); // r >= n
    try expectAddRevert("invalid secp signature", try env.addSigned(bad, auth, MIN_AUTH));

    bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    bad.secp_sig = try support.signSecp("other message", 0x1000);
    try expectAddRevert("secp signature verification failed", try env.addSigned(bad, auth, MIN_AUTH));

    // The high-S twin (n - s) of a valid signature fails libsecp256k1 verification.
    bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    const order: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    const low_s = std.mem.readInt(u256, bad.secp_sig[32..64], .big);
    std.mem.writeInt(u256, bad.secp_sig[32..64], order - low_s, .big);
    try expectAddRevert("secp signature verification failed", try env.addSigned(bad, auth, MIN_AUTH));

    bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    @memset(bad.message[33..81], 0); // no compression flag
    bad.secp_sig = try support.signSecp(&bad.message, 0x1000);
    try expectAddRevert("invalid bls pubkey", try env.addSigned(bad, auth, MIN_AUTH));

    bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    @memset(&bad.bls_sig, 0);
    try expectAddRevert("invalid bls signature", try env.addSigned(bad, auth, MIN_AUTH));

    bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    bad.bls_sig = support.signBls(&bad.message, 0x2000); // wrong key
    try expectAddRevert("bls signature verification failed", try env.addSigned(bad, auth, MIN_AUTH));

    _ = try env.mustAddValidator(auth, MIN_AUTH, 0, 0x1000);
    try expectAddRevert("validator exists", try env.addValidator(auth, MIN_AUTH, 0, 0x1000));
    // Same BLS key, new secp key.
    bad = try support.craftRaw(auth, MIN_AUTH, 0, 0x1001);
    bad.message[33..81].* = support.blsKey(0x1000);
    bad.secp_sig = try support.signSecp(&bad.message, 0x1001);
    bad.bls_sig = support.signBls(&bad.message, 0x1000);
    try expectAddRevert("validator exists", try env.addSigned(bad, auth, MIN_AUTH));

    // Auth address equal to a list sentinel or zero.
    try expectAddRevert("invalid input", try env.addValidator(.{ .bytes = @splat(0xff) }, ACTIVE, 0, 0x3000));
    try expectAddRevert("unknown validator", try env.addValidator(Address.ZERO, ACTIVE, 0, 0x3001));
}

test "Monad staking: addValidator ABI decode reverts" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const auth = Address.fromU256(0xababab);
    const signed = try support.craftRaw(auth, MIN_AUTH, 0, 0x1000);
    const input = try support.encodeAddValidator(testing.allocator, signed);
    defer testing.allocator.free(input);

    try expectRevert("input too short", try env.send(input[0 .. input.len - 1], auth, MIN_AUTH));
    const extra = try testing.allocator.alloc(u8, input.len + 32);
    defer testing.allocator.free(extra);
    @memcpy(extra[0..input.len], input);
    @memset(extra[input.len..], 0);
    try expectRevert("invalid input", try env.send(extra, auth, MIN_AUTH));
    const mismatch = try testing.allocator.dupe(u8, input);
    defer testing.allocator.free(mismatch);
    mismatch[4 + 96 + 31] = 164; // message length word
    try expectRevert("length mismatch", try env.send(mismatch, auth, MIN_AUTH));
}

test "Monad staking: user method reverts" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const auth = Address.fromU256(0xdeadbeef);
    const alice = Address.fromU256(0xa11ce);
    const v = try env.mustAddValidator(auth, ACTIVE, 0, 0x1000);

    try expectRevert("method not supported", try env.send(&.{ 0xff, 0xff, 0xff, 0xff }, alice, 0));
    try expectRevert("method not supported", try env.send(&.{0x84}, alice, 0));
    try expectRevert("input too short", try env.sendWords(sel.DELEGATE, &.{}, alice, MON));
    try expectRevert("invalid input", try env.sendWords(sel.DELEGATE, &.{ 1, 0 }, alice, MON));
    try expectRevert("unknown validator", try env.sendWords(sel.DELEGATE, &.{99}, alice, MON));
    try expectRevert("delegation is too small", try env.sendWords(sel.DELEGATE, &.{1}, alice, 1));

    const nonpayable = [_]u32{
        sel.UNDELEGATE,
        sel.COMPOUND,
        sel.WITHDRAW,
        sel.CLAIM_REWARDS,
        sel.CHANGE_COMMISSION,
        sel.GET_EPOCH,
        sel.GET_PROPOSER_VAL_ID,
        sel.GET_VALIDATOR,
        sel.GET_DELEGATOR,
        sel.GET_WITHDRAWAL_REQUEST,
        sel.GET_CONSENSUS_VALIDATOR_SET,
        sel.GET_SNAPSHOT_VALIDATOR_SET,
        sel.GET_EXECUTION_VALIDATOR_SET,
        sel.GET_DELEGATIONS,
        sel.GET_DELEGATORS,
    };
    for (nonpayable) |selector| {
        try expectRevert("value is nonzero", try env.sendWords(selector, &.{}, alice, 1));
    }

    try expectRevert("unknown validator", try env.sendWords(sel.EXTERNAL_REWARD, &.{99}, alice, MON));
    try expectRevert("not in validator set", try env.sendWords(sel.EXTERNAL_REWARD, &.{1}, alice, MON));
    try env.nextEpoch();
    try expectRevert("external reward too small", try env.sendWords(sel.EXTERNAL_REWARD, &.{1}, alice, 1));
    const too_large = constants.limits.max_external_reward + 1;
    try expectRevert("external reward too large", try env.sendWords(sel.EXTERNAL_REWARD, &.{1}, alice, too_large));
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.EXTERNAL_REWARD, &.{1}, alice, MON));
    try testing.expectEqual(MON, try validator.ValExecution.at(env.mem.state(), 1).unclaimedRewards().load());

    try expectRevert("unknown validator", try env.sendWords(sel.UNDELEGATE, &.{ 99, MON, 0 }, alice, 0));
    try expectRevert("insufficient stake", try env.sendWords(sel.UNDELEGATE, &.{ 1, MON, 0 }, alice, 0));
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.UNDELEGATE, &.{ 1, MON, 7 }, auth, 0));
    try expectRevert("withdrawal id exists", try env.sendWords(sel.UNDELEGATE, &.{ 1, MON, 7 }, auth, 0));
    try expectRevert("unknown withdrawal id", try env.sendWords(sel.WITHDRAW, &.{ 1, 8 }, auth, 0));
    try expectRevert("withdrawal not ready", try env.sendWords(sel.WITHDRAW, &.{ 1, 7 }, auth, 0));

    try expectRevert("unknown validator", try env.sendWords(sel.CHANGE_COMMISSION, &.{ 99, 0 }, auth, 0));
    try expectRevert("requires auth address", try env.sendWords(sel.CHANGE_COMMISSION, &.{ 1, 0 }, alice, 0));
    try expectRevert("commission too high", try env.sendWords(sel.CHANGE_COMMISSION, &.{ 1, MON + 1 }, auth, 0));
    _ = v;
}

test "Monad staking: solvency, overflow, underflow and internal error reverts" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const s = env.mem.state();
    const alice = Address.fromU256(0xa11ce);
    const val = validator.ValExecution.at(s, 1);
    try val.storeAddressFlags(.{ .auth_address = Address.fromU256(0xdeadbeef), .flags = 0 });
    const del = delegator_mod.Delegator.at(s, 1, alice);

    // Pool owes more than its unclaimed rewards.
    try del.stake().store(MON);
    try val.accumulatedRewardPerToken().store(constants.UNIT_BIAS);
    try expectRevert("solvency error", try env.sendWords(sel.GET_DELEGATOR, &.{ 1, alice.toU256() }, alice, 0));
    // Delegator accumulator ahead of the validator's.
    try del.accumulatedRewardPerToken().store(2 * constants.UNIT_BIAS);
    try expectRevert("underflow", try env.sendWords(sel.CLAIM_REWARDS, &.{1}, alice, 0));
    try del.accumulatedRewardPerToken().store(constants.UNIT_BIAS);
    // Validator stake at the top of the u256 range.
    try val.stake().store(std.math.maxInt(u256));
    try expectRevert("overflow", try env.sendWords(sel.DELEGATE, &.{1}, alice, MON));

    const length = keys.U64Cell{ .state = s, .key = keys.ADDRESS_VALSET_EXECUTION };
    try length.store(@as(u64, std.math.maxInt(u32)) + 1);
    try expectRevert("internal error", try env.sendWords(sel.GET_EXECUTION_VALIDATOR_SET, &.{0}, alice, 0));
}

test "Monad staking: syscall failures" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    try testing.expectEqual(staking.StakingError.invalid_input, (try env.sys(&.{ 0x15, 0x7e }, 0)).?);
    try testing.expectEqual(staking.StakingError.method_not_supported, (try env.sys(&.{ 1, 2, 3, 4 }, 0)).?);
    try testing.expectEqual(staking.StakingError.value_non_zero, (try env.sys(&.{ 0x15, 0x7e, 0xeb, 0x21 }, 1)).?);
    try testing.expectEqual(staking.StakingError.invalid_input, (try env.sys(&.{ 0x15, 0x7e, 0xeb, 0x21, 0 }, 0)).?);
    try testing.expectEqual(@as(?staking.StakingError, null), try env.snapshotSyscall());
    try testing.expectEqual(staking.StakingError.snapshot_in_boundary, (try env.snapshotSyscall()).?);
    try testing.expectEqual(staking.StakingError.invalid_epoch_change, (try env.epochChange(1)).?);
    try testing.expectEqual(staking.StakingError.abi_input_too_short, (try env.sys(&.{ 0x1d, 0x4e, 0x9f, 0x02 }, 0)).?);
    try testing.expectEqual(staking.StakingError.not_in_validator_set, (try env.reward(Address.fromU256(1), MON)).?);
    try testing.expectEqual(staking.StakingError.abi_input_too_short, (try env.sys(&.{ 0x79, 0x1b, 0xdc, 0xf3 }, 0)).?);
    // The zero-value credit that creates the staking account happens even for bad input.
    try testing.expectEqual(@as(u256, 0), env.balance(constants.STAKING_CA));
}
