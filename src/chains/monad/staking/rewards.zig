//! Reward accounting helpers of `StakingContract`.
//!
//! Mirrors `get_activation_epoch`, `is_epoch_active`, `increment_accumulator_refcount`,
//! `decrement_accumulator_refcount`, `add_to_valset`, `remove_from_valset`,
//! `can_promote_delta`, `promote_delta`, `apply_compound`, `reward_invariant`,
//! `pull_delegator_up_to_date` and `apply_reward` in
//! `category/execution/monad/staking/staking_contract.cpp`. Unchecked upstream
//! `uint64_t` / `uint256_t` arithmetic wraps here too (`+%`); every upstream
//! `checked_*` call goes through `math.zig`.

const std = @import("std");
const constants = @import("constants.zig");
const keys = @import("keys.zig");
const math = @import("math.zig");
const events = @import("events.zig");
const errors = @import("errors.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");

pub const State = keys.State;
pub const Address = keys.Address;
const ValExecution = validator.ValExecution;
const Delegator = delegator_mod.Delegator;
const AccumulatorCell = delegator_mod.AccumulatorCell;

/// `get_activation_epoch()`: `epoch + 2` inside the epoch delay period
/// (`load_checked`), else `epoch + 1`.
pub fn getActivationEpoch(state: State) anyerror!u64 {
    const epoch = try keys.epoch(state).load();
    if (try keys.inEpochDelayPeriod(state).loadChecked()) return epoch +% 2;
    return epoch +% 1;
}

/// `is_epoch_active(active_epoch)`.
pub fn isEpochActive(state: State, active_epoch: u64) anyerror!bool {
    const current = try keys.epoch(state).load();
    return active_epoch != 0 and active_epoch <= current;
}

/// `increment_accumulator_refcount(val_id)`.
pub fn incrementAccumulatorRefcount(state: State, val_id: u64) anyerror!void {
    const epoch = try getActivationEpoch(state);
    const cell = AccumulatorCell.at(state, epoch, val_id);
    var acc = try cell.load();
    acc.refcount = acc.refcount +% 1;
    acc.value = try ValExecution.at(state, val_id).accumulatedRewardPerToken().load();
    try cell.store(acc);
}

/// `decrement_accumulator_refcount(epoch, val_id)`: returns the stored value, or zero
/// (upstream logs and returns `{}`) when the refcount is already zero.
pub fn decrementAccumulatorRefcount(state: State, epoch: u64, val_id: u64) anyerror!u256 {
    const cell = AccumulatorCell.at(state, epoch, val_id);
    var acc = try cell.load();
    const value = acc.value;
    if (acc.refcount == 0) return 0;
    const new_refcount = acc.refcount - 1;
    if (new_refcount == 0) {
        try cell.clear();
    } else {
        acc.refcount = new_refcount;
        try cell.store(acc);
    }
    return value;
}

/// `add_to_valset(val_id)`: sets the bitset bit; `true` if it was not already set.
pub fn addToValset(state: State, val_id: u64) anyerror!bool {
    const bucket = keys.valBitset(state, val_id);
    var set = try bucket.load();
    const mask = @as(u256, 1) << @as(u8, @truncate(val_id));
    const inserted = (set & mask) == 0;
    set |= mask;
    try bucket.store(set);
    return inserted;
}

/// `remove_from_valset(val_id)`.
pub fn removeFromValset(state: State, val_id: u64) anyerror!void {
    const bucket = keys.valBitset(state, val_id);
    var set = try bucket.load();
    set &= ~(@as(u256, 1) << @as(u8, @truncate(val_id)));
    try bucket.store(set);
}

/// `can_promote_delta(del, epoch)`.
fn canPromoteDelta(del: Delegator, epoch: u64) anyerror!bool {
    if ((try del.getDeltaEpoch()) != 0) return false;
    return (try del.getNextDeltaEpoch()) <= epoch +% 1;
}

/// `promote_delta(del)`.
fn promoteDelta(del: Delegator) anyerror!void {
    try del.deltaStake().store(try del.nextDeltaStake().load());
    try del.nextDeltaStake().clear();
    try del.setDeltaEpoch(try del.getNextDeltaEpoch());
    try del.setNextDeltaEpoch(0);
}

/// `apply_compound(val_id, del)`: folds the delta stake into the stake and returns the
/// rewards earned by the old stake up to the delta epoch's accumulator.
fn applyCompound(state: State, val_id: u64, del: Delegator) anyerror!u256 {
    const epoch_acc = try decrementAccumulatorRefcount(state, try del.getDeltaEpoch(), val_id);
    const stake = try del.stake().load();
    const delta_stake = try del.deltaStake().load();
    const acc = try del.accumulatedRewardPerToken().load();
    const rewards = try math.calculateRewards(stake, epoch_acc, acc);
    try del.accumulatedRewardPerToken().store(epoch_acc);
    try del.stake().store(try math.add(stake, delta_stake));
    try promoteDelta(del);
    return rewards;
}

/// `reward_invariant(val, rewards)`: debits the pool's unclaimed rewards.
pub fn rewardInvariant(val: ValExecution, rewards: u256) anyerror!void {
    const unclaimed = try val.unclaimedRewards().load();
    if (unclaimed < rewards) return error.StakingSolvencyError;
    const old_unclaimed = try val.unclaimedRewards().load();
    try val.unclaimedRewards().store(try math.sub(old_unclaimed, rewards));
}

fn creditCompound(state: State, val: ValExecution, val_id: u64, del: Delegator) anyerror!void {
    const rewards = try applyCompound(state, val_id, del);
    try rewardInvariant(val, rewards);
    try del.rewards().store(try math.add(try del.rewards().load(), rewards));
}

/// `pull_delegator_up_to_date(val_id, del)`.
pub fn pullDelegatorUpToDate(state: State, val_id: u64, del: Delegator) anyerror!void {
    if (try canPromoteDelta(del, try keys.epoch(state).load())) try promoteDelta(del);
    const val = ValExecution.at(state, val_id);

    const can_compound = try isEpochActive(state, try del.getDeltaEpoch());
    const can_compound_boundary = try isEpochActive(state, try del.getNextDeltaEpoch());
    if (can_compound_boundary) {
        // Upstream MONAD_ASSERT_THROW(can_compound, "staking compound logic error").
        if (!can_compound) return errors.Invariant.StakingInvariantViolated;
        try creditCompound(state, val, val_id, del);
    }
    if (can_compound) try creditCompound(state, val, val_id, del);
    if ((try del.stake().load()) == 0) return;

    const rewards = try math.calculateRewards(
        try del.stake().load(),
        try val.accumulatedRewardPerToken().load(),
        try del.accumulatedRewardPerToken().load(),
    );
    try rewardInvariant(val, rewards);
    try del.rewards().store(try math.add(try del.rewards().load(), rewards));
    try del.accumulatedRewardPerToken().store(try val.accumulatedRewardPerToken().load());
}

/// `apply_reward(val_id, from, new_rewards, active_stake)`.
pub fn applyReward(state: State, val_id: u64, from: Address, new_rewards: u256, active_stake: u256) anyerror!void {
    const reward_acc = try math.mulDiv(new_rewards, constants.UNIT_BIAS, active_stake);
    const val = ValExecution.at(state, val_id);
    const acc = try math.add(try val.accumulatedRewardPerToken().load(), reward_acc);
    try val.accumulatedRewardPerToken().store(acc);
    const unclaimed = try math.add(try val.unclaimedRewards().load(), new_rewards);
    try val.unclaimedRewards().store(unclaimed);
    try events.validatorRewarded(state, val_id, from, new_rewards);
}

const testing = std.testing;
const MemoryState = @import("memory_state.zig").MemoryState;

test "Monad staking: accumulator refcount and valset bitset" {
    var mem = MemoryState.init(testing.allocator);
    defer mem.deinit();
    const s = mem.state();
    try keys.epoch(s).store(4);
    try ValExecution.at(s, 9).accumulatedRewardPerToken().store(77);
    try incrementAccumulatorRefcount(s, 9);
    try incrementAccumulatorRefcount(s, 9);
    const cell = AccumulatorCell.at(s, 5, 9);
    try testing.expectEqual(@as(u256, 2), (try cell.load()).refcount);
    try testing.expectEqual(@as(u256, 77), try decrementAccumulatorRefcount(s, 5, 9));
    try testing.expectEqual(@as(u256, 77), try decrementAccumulatorRefcount(s, 5, 9));
    try testing.expectEqual(@as(?delegator_mod.RefCountedAccumulator, null), try cell.loadChecked());
    try testing.expectEqual(@as(u256, 0), try decrementAccumulatorRefcount(s, 5, 9));
    try keys.inEpochDelayPeriod(s).store(true);
    try testing.expectEqual(@as(u64, 6), try getActivationEpoch(s));
    try testing.expect(!(try isEpochActive(s, 0)));
    try testing.expect(try isEpochActive(s, 4));
    try testing.expect(!(try isEpochActive(s, 5)));

    try testing.expect(try addToValset(s, 0x1ff));
    try testing.expect(!(try addToValset(s, 0x1ff)));
    try testing.expectEqual(@as(u256, 1) << 255, mem.get(keys.valBitsetBucket(0x1ff)));
    try removeFromValset(s, 0x1ff);
    try testing.expectEqual(@as(u256, 0), mem.get(keys.valBitsetBucket(0x1ff)));
}

test "Monad staking: compound logic error is a typed invariant error" {
    var mem = MemoryState.init(testing.allocator);
    defer mem.deinit();
    const s = mem.state();
    try keys.epoch(s).store(10);
    const del = Delegator.at(s, 1, Address.fromU256(0xd1));
    // next_delta_epoch active but delta_epoch inactive: unreachable by the contract.
    try del.storeEpochs(.{ .delta_epoch = 11, .next_delta_epoch = 3 });
    try testing.expectError(error.StakingInvariantViolated, pullDelegatorUpToDate(s, 1, del));
}
