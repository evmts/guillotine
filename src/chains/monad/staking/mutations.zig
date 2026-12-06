//! State-changing precompile methods other than `addValidator` / `delegate`.
//!
//! Mirrors `precompile_undelegate`, `precompile_compound`, `precompile_withdraw`,
//! `precompile_claim_rewards`, `precompile_change_commission` and
//! `precompile_external_reward` in `category/execution/monad/staking/staking_contract.cpp`.
//! `send_tokens` credits the recipient then debits `STAKING_CA`; EIP-7708
//! native-transfer logs are Amsterdam-only and are not emitted here.

const std = @import("std");
const constants = @import("constants.zig");
const keys = @import("keys.zig");
const math = @import("math.zig");
const events = @import("events.zig");
const errors = @import("errors.zig");
const rewards = @import("rewards.zig");
const linked_list = @import("linked_list.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");
const delegate_mod = @import("delegate.zig");
const call_mod = @import("call.zig");

pub const State = keys.State;
pub const Address = keys.Address;
const Call = call_mod.Call;
const ValExecution = validator.ValExecution;
const ConsensusView = validator.ConsensusView;
const Delegator = delegator_mod.Delegator;
const WithdrawalCell = delegator_mod.WithdrawalCell;
const limits = constants.limits;
const flags = constants.flags;

/// `send_tokens<traits>(to, amount)`.
fn sendTokens(state: State, to: Address, amount: u256) anyerror!void {
    try state.addBalance(to, amount);
    try state.subBalance(constants.STAKING_CA, amount);
}

/// Stake bookkeeping of `precompile_undelegate`; returns the (dust-adjusted) amount.
fn debitStake(val: ValExecution, del: Delegator, requested: u256) anyerror!u256 {
    var amount = requested;
    var val_stake = try val.stake().load();
    var del_stake = try del.stake().load();
    if (del_stake < amount) return error.StakingInsufficientStake;
    val_stake = try math.sub(val_stake, amount);
    del_stake = try math.sub(del_stake, amount);
    if (del_stake < limits.dust_threshold) {
        // All that remains is dust: send it with this withdrawal.
        amount = try math.add(amount, del_stake);
        val_stake = try math.sub(val_stake, del_stake);
        del_stake = 0;
    }
    try val.stake().store(val_stake);
    try del.stake().store(del_stake);
    return amount;
}

/// Flag updates of `precompile_undelegate`.
fn updateStatus(c: Call, val: ValExecution, val_id: u64, del: Delegator) anyerror!void {
    const old_flags = try val.getFlags();
    if (c.sender.equals(try val.authAddress()) and
        (try del.getNextEpochStake()) < limits.min_auth_address_stake)
    {
        try val.setFlag(flags.withdrawn);
    }
    if ((try val.stake().load()) < limits.activeValidatorStake(c.rev)) try val.setFlag(flags.stake_too_low);
    if ((try val.getFlags()) != old_flags) {
        try events.validatorStatusChanged(c.state, val_id, try val.getFlags());
    }
}

/// `precompile_undelegate<traits>`.
pub fn precompileUndelegate(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    const stake = try r.u256Word();
    const withdrawal_id = try r.u8Word();
    try r.expectEnd();
    if (stake == 0) return c.ok();

    const val = ValExecution.at(c.state, val_id);
    if (!(try val.exists())) return error.StakingUnknownValidator;
    const request = WithdrawalCell.at(c.state, val_id, c.sender, withdrawal_id);
    if ((try request.loadChecked()) != null) return error.StakingWithdrawalIdExists;

    const del = Delegator.at(c.state, val_id, c.sender);
    try rewards.pullDelegatorUpToDate(c.state, val_id, del);
    const amount = try debitStake(val, del, stake);
    const withdrawal_epoch = try rewards.getActivationEpoch(c.state);
    try updateStatus(c, val, val_id, del);
    try events.undelegate(c.state, val_id, c.sender, withdrawal_id, amount, withdrawal_epoch);

    // Each withdrawal request is an independent delegator whose stake is `amount`.
    const acc = try del.accumulatedRewardPerToken().load();
    try request.store(.{ .amount = amount, .acc = acc, .epoch = withdrawal_epoch });
    try rewards.incrementAccumulatorRefcount(c.state, val_id);
    if ((try del.stake().load()) == 0) try del.accumulatedRewardPerToken().clear();
    if ((try del.getNextEpochStake()) == 0) {
        try linked_list.remove(linked_list.DelegatorsOfValidator, c.state, val_id, c.sender);
        try linked_list.remove(linked_list.ValidatorsOfDelegator, c.state, c.sender, val_id);
    }
    return c.ok();
}

/// `precompile_compound<traits>`: claims rewards and re-delegates them.
pub fn precompileCompound(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    try r.expectEnd();

    const del = Delegator.at(c.state, val_id, c.sender);
    try rewards.pullDelegatorUpToDate(c.state, val_id, del);
    const amount = try del.rewards().load();
    try del.rewards().clear();
    if (amount != 0) {
        try events.claimRewards(c.state, val_id, c.sender, amount);
        try delegate_mod.delegate(c.state, c.rev, val_id, amount, c.sender);
    }
    return c.ok();
}

/// `precompile_withdraw<traits>`.
pub fn precompileWithdraw(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    const withdrawal_id = try r.u8Word();
    try r.expectEnd();

    const cell = WithdrawalCell.at(c.state, val_id, c.sender, withdrawal_id);
    const request = (try cell.loadChecked()) orelse return error.StakingUnknownWithdrawalId;
    try cell.clear();
    if (!(try rewards.isEpochActive(c.state, request.epoch +% limits.withdrawal_delay))) {
        return error.StakingWithdrawalNotReady;
    }

    const withdraw_acc = try rewards.decrementAccumulatorRefcount(c.state, request.epoch, val_id);
    const earned = try math.calculateRewards(request.amount, withdraw_acc, request.acc);
    try rewards.rewardInvariant(ValExecution.at(c.state, val_id), earned);
    const amount = try math.add(request.amount, earned);
    // Upstream MONAD_ASSERT_THROW(contract_balance >= amount, "withdrawal insolvent").
    if ((try c.state.balance(constants.STAKING_CA)) < amount) return errors.Invariant.StakingInvariantViolated;
    try sendTokens(c.state, c.sender, amount);
    try events.withdraw(c.state, val_id, c.sender, withdrawal_id, amount);
    return c.ok();
}

/// `precompile_claim_rewards<traits>`.
pub fn precompileClaimRewards(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    try r.expectEnd();

    const del = Delegator.at(c.state, val_id, c.sender);
    try rewards.pullDelegatorUpToDate(c.state, val_id, del);
    const amount = try del.rewards().load();
    if (amount != 0) {
        try sendTokens(c.state, c.sender, amount);
        try del.rewards().clear();
        try events.claimRewards(c.state, val_id, c.sender, amount);
    }
    return c.ok();
}

/// `precompile_change_commission`.
pub fn precompileChangeCommission(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    const new_commission = try r.u256Word();
    try r.expectEnd();

    const val = ValExecution.at(c.state, val_id);
    if (!(try val.exists())) return error.StakingUnknownValidator;
    if (!c.sender.equals(try val.authAddress())) return error.StakingRequiresAuthAddress;
    if (new_commission > limits.max_commission) return error.StakingCommissionTooHigh;
    const old_commission = try val.commission().load();
    if (old_commission != new_commission) {
        try val.commission().store(new_commission);
        try events.commissionChanged(c.state, val_id, old_commission, new_commission);
    }
    return c.ok();
}

/// `precompile_external_reward`: payable; `msg.value` is the reward.
pub fn precompileExternalReward(c: Call) anyerror![]u8 {
    const external_reward = c.value;
    var r = c.reader();
    const val_id = try r.u64Word();
    try r.expectEnd();

    if (!(try ValExecution.at(c.state, val_id).exists())) return error.StakingUnknownValidator;
    const view = try ConsensusView.thisEpoch(c.state, val_id);
    const active_stake = try view.stake().load();
    if (active_stake == 0) return error.StakingNotInValidatorSet;
    if (external_reward < limits.min_external_reward) return error.StakingExternalRewardTooSmall;
    if (external_reward > limits.max_external_reward) return error.StakingExternalRewardTooLarge;
    try rewards.applyReward(c.state, val_id, c.sender, external_reward, active_stake);
    return c.ok();
}
