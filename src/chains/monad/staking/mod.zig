//! Monad staking precompile (`0x1000`) and staking system calls.
//!
//! Mirrors `StakingContract::precompile_dispatch` in
//! `category/execution/monad/staking/staking_contract.cpp`, the method invocation and
//! revert shape of `check_call_monad_precompile` in
//! `category/execution/monad/monad_precompiles.cpp`, and `execute_staking_syscall` in
//! `category/execution/monad/execute_system_transaction.cpp`.
//!
//! Host contract (not done here): reject any call kind other than CALL and any static
//! call (`CallStatus::Rejected`); compare `dispatch().gas_cost` with the available gas
//! before `execute` (`OutOfGas`); on `.success` charge exactly `gas_cost`; on `.revert`
//! roll back state, return the message bytes as revert data and leave ZERO gas.

const std = @import("std");
const constants = @import("constants.zig");
const errors = @import("errors.zig");
const call_mod = @import("call.zig");
const delegate_mod = @import("delegate.zig");
const mutations = @import("mutations.zig");
const getters = @import("getters.zig");
const syscalls = @import("syscalls.zig");
const state_mod = @import("state.zig");

pub const Address = state_mod.Address;
pub const State = state_mod.State;
pub const MonadRevision = constants.MonadRevision;
pub const StakingError = errors.StakingError;
pub const STAKING_CA = constants.STAKING_CA;
pub const SYSTEM_SENDER = constants.SYSTEM_SENDER;
pub const limits = constants.limits;
pub const selector = constants.selector;
pub const gas = constants.gas;
pub const MemoryState = @import("memory_state.zig").MemoryState;

pub const Method = enum {
    add_validator,
    delegate,
    undelegate,
    compound,
    withdraw,
    claim_rewards,
    change_commission,
    external_reward,
    get_epoch,
    get_proposer_val_id,
    get_validator,
    get_delegator,
    get_withdrawal_request,
    get_consensus_valset,
    get_snapshot_valset,
    get_execution_valset,
    get_delegations,
    get_delegators,
    fallback,
};

pub const Dispatch = struct { method: Method, gas_cost: u64 };

/// `precompile_dispatch<traits>(input)`.
pub fn dispatch(rev: MonadRevision, input: []const u8) Dispatch {
    const fallback = Dispatch{ .method = .fallback, .gas_cost = constants.gas.FALLBACK };
    if (input.len < 4) return fallback;
    const s = constants.selector;
    const g = constants.gas;
    return switch (std.mem.readInt(u32, input[0..4], .big)) {
        s.ADD_VALIDATOR => .{ .method = .add_validator, .gas_cost = g.ADD_VALIDATOR },
        s.DELEGATE => .{ .method = .delegate, .gas_cost = g.DELEGATE },
        s.UNDELEGATE => .{ .method = .undelegate, .gas_cost = g.UNDELEGATE },
        s.COMPOUND => .{ .method = .compound, .gas_cost = g.COMPOUND },
        s.WITHDRAW => .{ .method = .withdraw, .gas_cost = g.WITHDRAW },
        s.CLAIM_REWARDS => .{ .method = .claim_rewards, .gas_cost = g.CLAIM_REWARDS },
        s.CHANGE_COMMISSION => .{ .method = .change_commission, .gas_cost = g.CHANGE_COMMISSION },
        s.EXTERNAL_REWARD => .{ .method = .external_reward, .gas_cost = g.EXTERNAL_REWARDS },
        s.GET_EPOCH => .{ .method = .get_epoch, .gas_cost = g.GET_EPOCH },
        s.GET_PROPOSER_VAL_ID => if (constants.tracksProposerValId(rev))
            .{ .method = .get_proposer_val_id, .gas_cost = g.GET_PROPOSER_VAL_ID }
        else
            fallback,
        s.GET_VALIDATOR => .{ .method = .get_validator, .gas_cost = g.GET_VALIDATOR },
        s.GET_DELEGATOR => .{ .method = .get_delegator, .gas_cost = g.GET_DELEGATOR },
        s.GET_WITHDRAWAL_REQUEST => .{ .method = .get_withdrawal_request, .gas_cost = g.GET_WITHDRAWAL_REQUEST },
        s.GET_CONSENSUS_VALIDATOR_SET => .{ .method = .get_consensus_valset, .gas_cost = g.GET_VALIDATOR_SET },
        s.GET_SNAPSHOT_VALIDATOR_SET => .{ .method = .get_snapshot_valset, .gas_cost = g.GET_VALIDATOR_SET },
        s.GET_EXECUTION_VALIDATOR_SET => .{ .method = .get_execution_valset, .gas_cost = g.GET_VALIDATOR_SET },
        s.GET_DELEGATIONS => .{ .method = .get_delegations, .gas_cost = g.LINKED_LIST_GETTER },
        s.GET_DELEGATORS => .{ .method = .get_delegators, .gas_cost = g.LINKED_LIST_GETTER },
        else => fallback,
    };
}

/// `.success` output is owned by the `execute` allocator; `.revert` is a static message.
pub const Outcome = union(enum) { success: []u8, revert: []const u8 };

fn run(method: Method, c: call_mod.Call) anyerror![]u8 {
    return switch (method) {
        .add_validator => delegate_mod.precompileAddValidator(c),
        .delegate => delegate_mod.precompileDelegate(c),
        .undelegate => mutations.precompileUndelegate(c),
        .compound => mutations.precompileCompound(c),
        .withdraw => mutations.precompileWithdraw(c),
        .claim_rewards => mutations.precompileClaimRewards(c),
        .change_commission => mutations.precompileChangeCommission(c),
        .external_reward => mutations.precompileExternalReward(c),
        .get_epoch => getters.getEpoch(c),
        .get_proposer_val_id => getters.getProposerValId(c),
        .get_validator => getters.getValidator(c),
        .get_delegator => getters.getDelegator(c),
        .get_withdrawal_request => getters.getWithdrawalRequest(c),
        .get_consensus_valset => getters.getConsensusValset(c),
        .get_snapshot_valset => getters.getSnapshotValset(c),
        .get_execution_valset => getters.getExecutionValset(c),
        .get_delegations => getters.getDelegations(c),
        .get_delegators => getters.getDelegators(c),
        .fallback => error.StakingMethodNotSupported,
    };
}

/// Runs the dispatched method. Does not charge gas and does not snapshot state: the
/// caller checks `dispatch(rev, input).gas_cost` first and reverts state on `.revert`.
/// Host (`State`) errors and `error.StakingInvariantViolated` propagate as Zig errors.
pub fn execute(
    allocator: std.mem.Allocator,
    state: State,
    rev: MonadRevision,
    input: []const u8,
    sender: Address,
    value: u256,
) anyerror!Outcome {
    const d = dispatch(rev, input);
    const args = if (input.len < 4) input else input[4..];
    const c = call_mod.Call{
        .allocator = allocator,
        .state = state,
        .rev = rev,
        .input = args,
        .sender = sender,
        .value = value,
    };
    const output = run(d.method, c) catch |err| {
        const reason = errors.fromError(err) orelse return err;
        return .{ .revert = reason.message() };
    };
    return .{ .success = output };
}

/// `execute_staking_syscall(state, calldata, value)`: `null` on success. Creates the
/// staking account (zero balance credit) before inspecting calldata, like upstream.
pub fn syscall(state: State, rev: MonadRevision, input: []const u8, value: u256) anyerror!?StakingError {
    try state.addBalance(constants.STAKING_CA, 0);
    if (input.len < 4) return .invalid_input;
    const args = input[4..];
    const result = switch (std.mem.readInt(u32, input[0..4], .big)) {
        constants.selector.REWARD => syscalls.reward(state, rev, args, value),
        constants.selector.SNAPSHOT => syscalls.snapshot(state, args, value),
        constants.selector.ON_EPOCH_CHANGE => syscalls.onEpochChange(state, args, value),
        else => return .method_not_supported,
    };
    result catch |err| {
        if (errors.fromError(err)) |reason| return reason;
        return err;
    };
    return null;
}

const testing = std.testing;

fn expectDispatch(method: Method, gas_cost: u64, rev: MonadRevision, input: []const u8) !void {
    try testing.expectEqual(Dispatch{ .method = method, .gas_cost = gas_cost }, dispatch(rev, input));
}

test "Monad staking: dispatch selectors, gas and revision gating" {
    try expectDispatch(.fallback, 40000, .MONAD_TEN, &.{ 1, 2, 3 });
    try expectDispatch(.fallback, 40000, .MONAD_TEN, &.{ 0xff, 0xff, 0xff, 0xff });
    try expectDispatch(.add_validator, 505125, .MONAD_FOUR, &.{ 0xf1, 0x45, 0x20, 0x4c });
    try expectDispatch(.delegate, 260850, .MONAD_FOUR, &.{ 0x84, 0x99, 0x4f, 0xec, 9 });
    const proposer = [_]u8{ 0xfb, 0xac, 0xb0, 0xbe };
    try expectDispatch(.fallback, 40000, .MONAD_FOUR, &proposer);
    try expectDispatch(.get_proposer_val_id, 100, .MONAD_FIVE, &proposer);
    try expectDispatch(.get_delegators, 814000, .MONAD_FIVE, &.{ 0xa0, 0x84, 0x3a, 0x26 });
    try expectDispatch(.get_execution_valset, 814000, .MONAD_FIVE, &.{ 0x7c, 0xb0, 0x74, 0xdf });
    try expectDispatch(.undelegate, 147750, .MONAD_EIGHT, &.{ 0x5c, 0xf4, 0x15, 0x14 });
    try expectDispatch(.get_epoch, 200, .MONAD_EIGHT, &.{ 0x75, 0x79, 0x91, 0xa8 });
}
