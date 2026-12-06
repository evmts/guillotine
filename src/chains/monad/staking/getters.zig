//! Read-side precompile methods.
//!
//! Mirrors `precompile_get_validator`, `precompile_get_delegator`, `get_valset`,
//! `precompile_get_{consensus,snapshot,execution}_valset`, `precompile_get_delegations`,
//! `precompile_get_delegators`, `precompile_get_epoch`, `precompile_get_proposer_val_id`
//! and `precompile_get_withdrawal_request` in
//! `category/execution/monad/staking/staking_contract.cpp`.
//! `getDelegator` is not read-only: like upstream it pulls the delegator up to date.
//! Pages are collected into fixed stack buffers bounded by the pagination limits.

const std = @import("std");
const constants = @import("constants.zig");
const keys = @import("keys.zig");
const abi = @import("abi.zig");
const rewards = @import("rewards.zig");
const storage = @import("storage.zig");
const linked_list = @import("linked_list.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");
const call_mod = @import("call.zig");

pub const State = keys.State;
pub const Address = keys.Address;
const Call = call_mod.Call;
const ValExecution = validator.ValExecution;
const ConsensusView = validator.ConsensusView;
const Delegator = delegator_mod.Delegator;
const limits = constants.limits;

/// `precompile_get_validator`.
pub fn getValidator(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    try r.expectEnd();

    const val = ValExecution.at(c.state, val_id);
    const consensus = ConsensusView.consensus(c.state, val_id);
    const snapshot = ConsensusView.snapshot(c.state, val_id);
    var enc = abi.Encoder.init(c.allocator);
    defer enc.deinit();
    const af = try val.loadAddressFlags();
    try enc.addAddress(af.auth_address);
    try enc.addUint(af.flags);
    try enc.addUint(try val.stake().load());
    try enc.addUint(try val.accumulatedRewardPerToken().load());
    try enc.addUint(try val.commission().load());
    try enc.addUint(try val.unclaimedRewards().load());
    try enc.addUint(try consensus.stake().load());
    try enc.addUint(try consensus.commission().load());
    try enc.addUint(try snapshot.stake().load());
    try enc.addUint(try snapshot.commission().load());
    const k = try val.loadKeys();
    try enc.addBytes(&k.secp_pubkey);
    try enc.addBytes(&k.bls_pubkey);
    return enc.finish();
}

/// `precompile_get_delegator`.
pub fn getDelegator(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    const address = try r.address();
    try r.expectEnd();

    const del = Delegator.at(c.state, val_id, address);
    try rewards.pullDelegatorUpToDate(c.state, val_id, del);
    var enc = abi.Encoder.init(c.allocator);
    defer enc.deinit();
    try enc.addUint(try del.stake().load());
    try enc.addUint(try del.accumulatedRewardPerToken().load());
    try enc.addUint(try del.rewards().load());
    try enc.addUint(try del.deltaStake().load());
    try enc.addUint(try del.nextDeltaStake().load());
    const e = try del.loadEpochs();
    try enc.addUint(e.delta_epoch);
    try enc.addUint(e.next_delta_epoch);
    return enc.finish();
}

pub const ValsetPage = struct {
    done: bool,
    next_index: u32,
    items: []const u64,
};

/// `get_valset(valset, start_index, limit)`.
pub fn valsetPage(
    valset: storage.U64Array,
    start_index: u32,
    limit: u32,
    buffer: *[limits.array_pagination]u64,
) anyerror!ValsetPage {
    if (limit > buffer.len) return error.StakingInvariantViolated;
    const len = try valset.length();
    const end = @min(len, @as(u64, start_index) + limit);
    var i: u64 = start_index;
    var n: usize = 0;
    while (i < end) : (i += 1) {
        buffer[n] = try valset.get(i).load();
        n += 1;
    }
    return .{ .done = end == len, .next_index = @truncate(i), .items = buffer[0..n] };
}

/// `get_valset(input, valset)`: shared body of the three valset getters.
fn getValset(c: Call, valset: storage.U64Array) anyerror![]u8 {
    var r = c.reader();
    const start_index = try r.u32Word();
    try r.expectEnd();
    if ((try valset.length()) > std.math.maxInt(u32)) return error.StakingInternalError;

    var buffer: [limits.array_pagination]u64 = undefined;
    const page = try valsetPage(valset, start_index, limits.array_pagination, &buffer);
    var enc = abi.Encoder.init(c.allocator);
    defer enc.deinit();
    try enc.addBool(page.done);
    try enc.addUint(page.next_index);
    try enc.addUintArray(page.items);
    return enc.finish();
}

pub fn getConsensusValset(c: Call) anyerror![]u8 {
    try c.notPayable();
    return getValset(c, keys.valsetConsensus(c.state));
}

pub fn getSnapshotValset(c: Call) anyerror![]u8 {
    try c.notPayable();
    return getValset(c, keys.valsetSnapshot(c.state));
}

pub fn getExecutionValset(c: Call) anyerror![]u8 {
    try c.notPayable();
    return getValset(c, keys.valsetExecution(c.state));
}

/// `precompile_get_delegations<traits>`: validators of a delegator.
pub fn getDelegations(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const delegator = try r.address();
    const start_val_id = try r.u64Word();
    try r.expectEnd();

    const T = linked_list.ValidatorsOfDelegator;
    var buffer: [limits.max_linked_list_pagination]u64 = undefined;
    const limit = limits.linkedListPagination(c.rev);
    const page = try linked_list.traverse(T, c.state, delegator, start_val_id, limit, &buffer);
    var enc = abi.Encoder.init(c.allocator);
    defer enc.deinit();
    try enc.addBool(page.done);
    try enc.addUint(page.next);
    try enc.addUintArray(page.items);
    return enc.finish();
}

/// `precompile_get_delegators<traits>`: delegators of a validator.
pub fn getDelegators(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    const start = try r.address();
    try r.expectEnd();

    const T = linked_list.DelegatorsOfValidator;
    var buffer: [limits.max_linked_list_pagination]Address = undefined;
    const limit = limits.linkedListPagination(c.rev);
    const page = try linked_list.traverse(T, c.state, val_id, start, limit, &buffer);
    var enc = abi.Encoder.init(c.allocator);
    defer enc.deinit();
    try enc.addBool(page.done);
    try enc.addAddress(page.next);
    try enc.addAddressArray(page.items);
    return enc.finish();
}

/// `precompile_get_epoch`: ignores any calldata after the selector.
pub fn getEpoch(c: Call) anyerror![]u8 {
    try c.notPayable();
    var enc = abi.Encoder.init(c.allocator);
    defer enc.deinit();
    try enc.addUint(try keys.epoch(c.state).load());
    try enc.addBool(try keys.inEpochDelayPeriod(c.state).load());
    return enc.finish();
}

/// `precompile_get_proposer_val_id`: ignores any calldata after the selector.
pub fn getProposerValId(c: Call) anyerror![]u8 {
    try c.notPayable();
    return abi.encodeWord(c.allocator, abi.uintWord(try keys.proposerValId(c.state).load()));
}

/// `precompile_get_withdrawal_request`.
pub fn getWithdrawalRequest(c: Call) anyerror![]u8 {
    try c.notPayable();
    var r = c.reader();
    const val_id = try r.u64Word();
    const delegator = try r.address();
    const withdrawal_id = try r.u8Word();
    try r.expectEnd();

    const request = try delegator_mod.WithdrawalCell.at(c.state, val_id, delegator, withdrawal_id).load();
    var enc = abi.Encoder.init(c.allocator);
    defer enc.deinit();
    try enc.addUint(request.amount);
    try enc.addUint(request.acc);
    try enc.addUint(request.epoch);
    return enc.finish();
}
