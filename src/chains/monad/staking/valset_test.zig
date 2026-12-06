//! Validator-set pagination, linked-list getters, revision gating, dust undelegation,
//! validator exit and the epoch-delay-period compound path. Modeled on
//! `test_staking_contract.cpp` (`add_validator_active_stake_fork`, `validator_exit_*`,
//! `validator_compound`, `get_valset_*`, `get_delegators_*`).

const std = @import("std");
const testing = std.testing;
const staking = @import("mod.zig");
const support = @import("test_support.zig");
const keys = @import("keys.zig");
const constants = @import("constants.zig");
const events = @import("events.zig");
const linked_list = @import("linked_list.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");

const Address = staking.Address;
const MON = constants.MON;
const sel = constants.selector;
const sig = events.signature;
const word = support.word;

test "Monad staking: valset getters paginate 100 entries per call" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const set = keys.valsetExecution(env.mem.state());
    var id: u64 = 1;
    while (id <= 150) : (id += 1) try set.push(id);

    const page1 = try env.view(sel.GET_EXECUTION_VALIDATOR_SET, &.{0});
    defer testing.allocator.free(page1);
    try testing.expectEqual(@as(usize, 32 * (3 + 1 + 100)), page1.len);
    const head1 = [_]u256{ 0, 100, 96, 100, 1, 2 };
    for (head1, 0..) |w, i| try testing.expectEqual(w, word(page1, i));
    try testing.expectEqual(@as(u256, 100), word(page1, 103));

    const page2 = try env.view(sel.GET_EXECUTION_VALIDATOR_SET, &.{100});
    defer testing.allocator.free(page2);
    const head2 = [_]u256{ 1, 150, 96, 50, 101 };
    for (head2, 0..) |w, i| try testing.expectEqual(w, word(page2, i));
    try testing.expectEqual(@as(u256, 150), word(page2, 53));

    const past = try env.view(sel.GET_EXECUTION_VALIDATOR_SET, &.{200});
    defer testing.allocator.free(past);
    const head3 = [_]u256{ 1, 200, 96, 0 };
    for (head3, 0..) |w, i| try testing.expectEqual(w, word(past, i));

    const empty = try env.view(sel.GET_CONSENSUS_VALIDATOR_SET, &.{0});
    defer testing.allocator.free(empty);
    try testing.expectEqualSlices(u256, &.{ 1, 0, 96, 0 }, &support.head4(empty));
}

fn fillDelegators(env: *support.Env, n: u64) !void {
    var i: u64 = 1;
    while (i <= n) : (i += 1) {
        try linked_list.insert(linked_list.DelegatorsOfValidator, env.mem.state(), 1, Address.fromU256(0x1000 + i));
    }
}

test "Monad staking: getDelegators page size is 100 before MONAD_EIGHT and 50 after" {
    for ([_]staking.MonadRevision{ .MONAD_SEVEN, .MONAD_EIGHT }) |rev| {
        var env = try support.Env.init(testing.allocator, rev);
        defer env.deinit();
        try fillDelegators(&env, 120);
        const page = constants.limits.linkedListPagination(rev);
        const out = try env.view(sel.GET_DELEGATORS, &.{ 1, 0 });
        defer testing.allocator.free(out);
        try testing.expectEqual(@as(usize, 32 * (3 + 1 + page)), out.len);
        try testing.expectEqual(@as(u256, 0), word(out, 0));
        // Head insertion: newest first, so the page ends just above 0x1000 + 120 - page.
        try testing.expectEqual(@as(u256, 0x1000 + 120 - page), word(out, 1));
        try testing.expectEqual(@as(u256, page), word(out, 3));
        try testing.expectEqual(@as(u256, 0x1000 + 120), word(out, 4));

        const rest = try env.view(sel.GET_DELEGATORS, &.{ 1, word(out, 1) });
        defer testing.allocator.free(rest);
        try testing.expectEqual(@as(u256, @intFromBool(120 - page <= page)), word(rest, 0));
        // A bogus start pointer: done, echoed pointer, empty page.
        const bogus = try env.view(sel.GET_DELEGATORS, &.{ 1, 0xdead });
        defer testing.allocator.free(bogus);
        try testing.expectEqualSlices(u256, &.{ 1, 0xdead, 96, 0 }, &support.head4(bogus));
    }
}

test "Monad staking: revision gating of active stake and proposer tracking" {
    const auth = Address.fromU256(0xdeadbeef);
    const stake = 15_000_000 * MON;
    inline for (.{ staking.MonadRevision.MONAD_FOUR, staking.MonadRevision.MONAD_FIVE }) |rev| {
        var env = try support.Env.init(testing.allocator, rev);
        defer env.deinit();
        const v = try env.mustAddValidator(auth, stake, 0, 0x1000);
        const val = validator.ValExecution.at(env.mem.state(), v.id);
        const active = rev.isAtLeast(.MONAD_FIVE);
        try testing.expectEqual(@as(u64, if (active) 0 else constants.flags.stake_too_low), try val.getFlags());
        try testing.expectEqual(@as(u64, @intFromBool(active)), try keys.valsetExecution(env.mem.state()).length());
        // Pre-MONAD_FIVE the status never changes, so only two logs.
        try testing.expectEqual(@as(usize, if (active) 3 else 2), env.mem.logs.items.len);
        const res = try env.call(&.{ 0xfb, 0xac, 0xb0, 0xbe }, auth, 0);
        defer testing.allocator.free(res.output);
        if (active) {
            try testing.expectEqual(@as(?[]const u8, null), res.revert);
        } else {
            try testing.expectEqualStrings("method not supported", res.revert.?);
        }
        if (active) {
            try env.nextEpoch();
            try testing.expectEqual(@as(?staking.StakingError, null), try env.reward(v.sign_address, MON));
            try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.ADDRESS_PROPOSER_VAL_ID));
        }
    }
    // MONAD_FOUR never stores the proposer even for an active validator (25M MON).
    var env = try support.Env.init(testing.allocator, .MONAD_FOUR);
    defer env.deinit();
    const v = try env.mustAddValidator(auth, 25_000_000 * MON, 0, 0x1000);
    try env.nextEpoch();
    try testing.expectEqual(@as(?staking.StakingError, null), try env.reward(v.sign_address, MON));
    try testing.expectEqual(@as(u256, 0), env.get(keys.ADDRESS_PROPOSER_VAL_ID));
}

test "Monad staking: dust remainder is swept into the undelegation and lists are pruned" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const auth = Address.fromU256(0xdeadbeef);
    const alice = Address.fromU256(0xa11ce);
    _ = try env.mustAddValidator(auth, 10_000_000 * MON, 0, 0x1000);
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.DELEGATE, &.{1}, alice, 1000 * MON));
    try env.nextEpoch();
    const amount = 1000 * MON - 1;
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.UNDELEGATE, &.{ 1, amount, 3 }, alice, 0));
    const last = env.mem.logs.items.len - 1;
    try support.expectLog(&env, last, &.{ sig.UNDELEGATE, 1, alice.toU256() }, &.{ 3, 1000 * MON, 3 });
    const del = delegator_mod.Delegator.at(env.mem.state(), 1, alice);
    try testing.expectEqual(@as(u256, 0), try del.stake().load());
    try testing.expectEqual(@as(u256, 0), try del.accumulatedRewardPerToken().load());
    try testing.expectEqual(@as(u256, 0), env.get(keys.delegator(1, alice) + 6));
    try testing.expectEqual(@as(u256, 0), env.get(keys.delegator(1, alice) + 7));
    try testing.expectEqual(1000 * MON, env.get(keys.withdrawalRequest(1, alice, 3)));
    const delegations = try env.view(sel.GET_DELEGATIONS, &.{ alice.toU256(), 0 });
    defer testing.allocator.free(delegations);
    try testing.expectEqualSlices(u256, &.{ 1, 0, 96, 0 }, &support.head4(delegations));
}

test "Monad staking: auth exit sets flags and snapshot prunes the execution set" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const auth = Address.fromU256(0xdeadbeef);
    const stake = 10_000_000 * MON;
    _ = try env.mustAddValidator(auth, stake, 0, 0x1000);
    try env.nextEpoch();
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.UNDELEGATE, &.{ 1, stake, 1 }, auth, 0));
    const both = constants.flags.withdrawn | constants.flags.stake_too_low;
    try support.expectLog(&env, env.mem.logs.items.len - 2, &.{ sig.VALIDATOR_STATUS_CHANGED, 1 }, &.{both});
    try testing.expectEqual(both, try validator.ValExecution.at(env.mem.state(), 1).getFlags());

    try testing.expectEqual(@as(?staking.StakingError, null), try env.snapshotSyscall());
    try testing.expectEqual(@as(u256, 0), env.get(keys.ADDRESS_VALSET_EXECUTION));
    try testing.expectEqual(@as(u256, 0), env.get(keys.valBitsetBucket(1)));
    // Upstream pop-and-swap re-stores the popped id into the vacated last slot.
    try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.ADDRESS_VALSET_EXECUTION + 1));
    try testing.expectEqual(@as(u256, 0), env.get(keys.ADDRESS_VALSET_CONSENSUS));
    // Previous consensus set rotated into the snapshot view.
    try testing.expectEqual(@as(u256, 1) << 192, env.get(keys.ADDRESS_VALSET_SNAPSHOT));
    try testing.expectEqual(stake, env.get(keys.snapshotView(1)));
}

test "Monad staking: compound inside the epoch delay period activates at epoch + 2" {
    var env = try support.Env.init(testing.allocator, .MONAD_TEN);
    defer env.deinit();
    const auth = Address.fromU256(0xdeadbeef);
    const stake = 10_000_000 * MON;
    const v = try env.mustAddValidator(auth, stake, 0, 0x1000);
    try env.nextEpoch();
    try testing.expectEqual(@as(?staking.StakingError, null), try env.reward(v.sign_address, MON));
    try testing.expectEqual(@as(?staking.StakingError, null), try env.snapshotSyscall());
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.COMPOUND, &.{1}, auth, 0));
    const n = env.mem.logs.items.len;
    try support.expectLog(&env, n - 2, &.{ sig.CLAIM_REWARDS, 1, auth.toU256() }, &.{ MON, 2 });
    try support.expectLog(&env, n - 1, &.{ sig.DELEGATE, 1, auth.toU256() }, &.{ MON, 4 });
    const del = delegator_mod.Delegator.at(env.mem.state(), 1, auth);
    try testing.expectEqual(MON, try del.nextDeltaStake().load());
    try testing.expectEqual(delegator_mod.Epochs{ .delta_epoch = 0, .next_delta_epoch = 4 }, try del.loadEpochs());
    try testing.expectEqual(@as(u256, 1), env.get(keys.accumulator(4, 1) + 1));
    try testing.expectEqual(@as(u256, 0), try validator.ValExecution.at(env.mem.state(), 1).unclaimedRewards().load());

    const half = [_]u256{ 1, MON / 2 };
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.CHANGE_COMMISSION, &half, auth, 0));
    try support.expectLog(&env, n, &.{ sig.COMMISSION_CHANGED, 1 }, &.{ 0, MON / 2 });
    try testing.expectEqual(@as(?[]const u8, null), try env.sendWords(sel.CHANGE_COMMISSION, &half, auth, 0));
    try testing.expectEqual(n + 1, env.mem.logs.items.len); // unchanged commission: no event
}
