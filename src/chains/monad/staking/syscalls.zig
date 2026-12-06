//! System calls of the staking contract.
//!
//! Mirrors `syscall_on_epoch_change`, `syscall_reward` and `syscall_snapshot` in
//! `category/execution/monad/staking/staking_contract.cpp`.
//!
//! `syscall_snapshot` sorts every OK candidate of the execution valset with
//! `std::partial_sort` and records removal indices in a vector. Here the top
//! `active_valset_size` candidates are kept in a fixed sorted buffer (same strict
//! order: stake descending, val id ascending, so the selected prefix is identical),
//! and removals run in one descending pass that re-reads each flag. Flags and the
//! execution valset prefix below the current index are untouched by steps 5 and 6,
//! so every storage write matches upstream, including the store into the vacated
//! last slot when the removed index is the last one.

const std = @import("std");
const constants = @import("constants.zig");
const keys = @import("keys.zig");
const math = @import("math.zig");
const events = @import("events.zig");
const rewards = @import("rewards.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");
const abi = @import("abi.zig");

pub const State = keys.State;
pub const Address = keys.Address;
pub const MonadRevision = constants.MonadRevision;
const ValExecution = validator.ValExecution;
const ConsensusView = validator.ConsensusView;
const Delegator = delegator_mod.Delegator;
const AccumulatorCell = delegator_mod.AccumulatorCell;

/// Refreshes the future accumulator for `epoch` if one exists.
fn refreshAccumulator(state: State, epoch: u64, val_id: u64, val: ValExecution) anyerror!void {
    const cell = AccumulatorCell.at(state, epoch, val_id);
    if (try cell.loadChecked()) |found| {
        var acc = found;
        acc.value = try val.accumulatedRewardPerToken().load();
        try cell.store(acc);
    }
}

/// `syscall_on_epoch_change(input, value)`.
pub fn onEpochChange(state: State, input: []const u8, value: u256) anyerror!void {
    if (value != 0) return error.StakingValueNonZero;
    var r = abi.Reader{ .data = input };
    const next_epoch = try r.u64Word();
    try r.expectEnd();

    const next_next_epoch = next_epoch +% 1;
    const last_epoch = try keys.epoch(state).load();
    if (next_epoch <= last_epoch) return error.StakingInvalidEpochChange;
    try events.epochChanged(state, last_epoch, next_epoch);

    const valset = keys.valsetSnapshot(state);
    const n = try valset.length();
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        const val_id = try valset.get(i).load();
        const val = ValExecution.at(state, val_id);
        try refreshAccumulator(state, next_epoch, val_id, val);
        try refreshAccumulator(state, next_next_epoch, val_id, val);
    }
    try keys.inEpochDelayPeriod(state).clear();
    try keys.epoch(state).store(next_epoch);
}

/// `syscall_reward<traits>(input, raw_reward)`: rewards the block author's pool.
pub fn reward(state: State, rev: MonadRevision, input: []const u8, raw_reward: u256) anyerror!void {
    var r = abi.Reader{ .data = input };
    const block_author = try r.address();
    try r.expectEnd();

    const val_id_cell = keys.U64Cell{ .state = state, .key = keys.valId(block_author) };
    const val_id = (try val_id_cell.loadChecked()) orelse return error.StakingNotInValidatorSet;
    const view = try ConsensusView.thisEpoch(state, val_id);
    const active_stake = try view.stake().load();
    if (active_stake == 0) return error.StakingNotInValidatorSet;

    try state.addBalance(constants.STAKING_CA, raw_reward);
    const commission_rate = try view.commission().load();
    const split = try math.splitCommission(raw_reward, commission_rate);
    const auth_address = try ValExecution.at(state, val_id).authAddress();
    const auth = Delegator.at(state, val_id, auth_address);
    try auth.rewards().store(try math.add(try auth.rewards().load(), split.commission));
    try rewards.applyReward(state, val_id, constants.SYSTEM_SENDER, split.del_reward, active_stake);
    if (constants.tracksProposerValId(rev)) try keys.proposerValId(state).store(val_id);
}

const Candidate = struct {
    val_id: u64,
    stake: u256,

    /// Snapshot order: stake descending, then val id ascending.
    fn before(a: Candidate, b: Candidate) bool {
        if (a.stake != b.stake) return a.stake > b.stake;
        return a.val_id < b.val_id;
    }
};

const TopSet = struct {
    items: [constants.limits.active_valset_size]Candidate = undefined,
    len: usize = 0,

    /// Inserts `c` keeping `items[0..len]` sorted and capped at `active_valset_size`.
    fn offer(self: *TopSet, c: Candidate) void {
        if (self.len == self.items.len and !c.before(self.items[self.len - 1])) return;
        var pos = if (self.len == self.items.len) self.len - 1 else self.len;
        while (pos > 0 and c.before(self.items[pos - 1])) : (pos -= 1) {
            self.items[pos] = self.items[pos - 1];
        }
        self.items[pos] = c;
        if (self.len < self.items.len) self.len += 1;
    }
};

/// Steps 1-3: rotate consensus view into snapshot view, then empty the consensus set.
fn rotateViews(state: State) anyerror!void {
    const snapshot_set = keys.valsetSnapshot(state);
    while (!(try snapshot_set.empty())) {
        const view = ConsensusView.snapshot(state, try snapshot_set.pop());
        try view.stake().clear();
        try view.commission().clear();
    }
    const consensus_set = keys.valsetConsensus(state);
    const len = try consensus_set.length();
    var i: u64 = 0;
    while (i < len) : (i += 1) {
        const val_id = try consensus_set.get(i).load();
        const snapshot_view = ConsensusView.snapshot(state, val_id);
        const consensus_view = ConsensusView.consensus(state, val_id);
        try snapshot_set.push(val_id);
        try snapshot_view.stake().store(try consensus_view.stake().load());
        try snapshot_view.commission().store(try consensus_view.commission().load());
    }
    while (!(try consensus_set.empty())) {
        const view = ConsensusView.consensus(state, try consensus_set.pop());
        try view.stake().clear();
        try view.commission().clear();
    }
}

/// Steps 4-5: pick the top candidates of the execution set into the consensus set.
fn electConsensusSet(state: State) anyerror!void {
    const execution = keys.valsetExecution(state);
    const len = try execution.length();
    var top = TopSet{};
    var i: u64 = 0;
    while (i < len) : (i += 1) {
        const val_id = try execution.get(i).load();
        const val = ValExecution.at(state, val_id);
        if ((try val.getFlags()) == constants.flags.ok) {
            top.offer(.{ .val_id = val_id, .stake = try val.stake().load() });
        }
    }
    const consensus_set = keys.valsetConsensus(state);
    for (top.items[0..top.len]) |c| {
        try consensus_set.push(c.val_id);
        const view = ConsensusView.consensus(state, c.val_id);
        try view.stake().store(c.stake);
        try view.commission().store(try ValExecution.at(state, c.val_id).commission().load());
    }
}

/// Step 6: pop-and-swap every non-OK validator out of the execution set, highest index first.
fn pruneExecutionSet(state: State) anyerror!void {
    const execution = keys.valsetExecution(state);
    var i = try execution.length();
    while (i > 0) {
        i -= 1;
        const slot = execution.get(i);
        const id_to_remove = try slot.load();
        if ((try ValExecution.at(state, id_to_remove).getFlags()) == constants.flags.ok) continue;
        try rewards.removeFromValset(state, id_to_remove);
        const swapped_id = try execution.pop();
        try slot.store(swapped_id);
    }
}

/// `syscall_snapshot(input, value)`.
pub fn snapshot(state: State, input: []const u8, value: u256) anyerror!void {
    if (value != 0) return error.StakingValueNonZero;
    if (input.len != 0) return error.StakingInvalidInput;
    if (try keys.inEpochDelayPeriod(state).load()) return error.StakingSnapshotInBoundary;
    try rotateViews(state);
    try electConsensusSet(state);
    try pruneExecutionSet(state);
    try keys.inEpochDelayPeriod(state).store(true);
}

const testing = std.testing;

test "Monad staking: snapshot top set keeps upstream partial_sort order" {
    var top = TopSet{};
    var id: u64 = 1;
    while (id <= 250) : (id += 1) {
        top.offer(.{ .val_id = id, .stake = id % 7 });
    }
    try testing.expectEqual(@as(usize, 200), top.len);
    for (top.items[1..top.len], 0..) |c, k| {
        try testing.expect(top.items[k].before(c));
    }
    // ids 1..250 with stake id % 7: stake 6 has 35 ids, stakes 1..5 have 36 each, so the
    // cut falls inside stake 1 after 35 + 4 * 36 + 21 = 200 entries.
    try testing.expectEqual(@as(u64, 6), top.items[0].val_id);
    try testing.expectEqual(@as(u64, 13), top.items[1].val_id);
    try testing.expectEqual(@as(u64, 1), top.items[179].val_id);
    try testing.expectEqual(@as(u64, 141), top.items[199].val_id);
    var ones: usize = 0;
    for (top.items[0..top.len]) |c| ones += @intFromBool(c.stake == 1);
    try testing.expectEqual(@as(usize, 21), ones);
}
