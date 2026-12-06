//! `addValidator` and the shared `delegate` helper.
//!
//! Mirrors `StakingContract::precompile_add_validator`, `StakingContract::delegate` and
//! `StakingContract::precompile_delegate` in
//! `category/execution/monad/staking/staking_contract.cpp`.
//! The precompile never moves `msg.value` itself: the host's CALL value transfer has
//! already credited `STAKING_CA` (upstream EVM semantics). EIP-7708 native-transfer
//! logs (`emit_native_transfer_logs`) are Amsterdam-only and are not emitted here.

const std = @import("std");
const constants = @import("constants.zig");
const keys = @import("keys.zig");
const math = @import("math.zig");
const events = @import("events.zig");
const abi = @import("abi.zig");
const crypto = @import("crypto.zig");
const rewards = @import("rewards.zig");
const linked_list = @import("linked_list.zig");
const validator = @import("validator.zig");
const delegator_mod = @import("delegator.zig");
const call_mod = @import("call.zig");

pub const State = keys.State;
pub const Address = keys.Address;
pub const MonadRevision = constants.MonadRevision;
const Call = call_mod.Call;
const ValExecution = validator.ValExecution;
const Delegator = delegator_mod.Delegator;
const limits = constants.limits;
const flags = constants.flags;

/// Flag updates and valset insertion at the end of `delegate`.
fn updateStatus(
    state: State,
    rev: MonadRevision,
    val: ValExecution,
    val_id: u64,
    del: Delegator,
    address: Address,
    new_val_stake: u256,
) anyerror!void {
    const old_flags = try val.getFlags();
    if (new_val_stake >= limits.activeValidatorStake(rev)) try val.clearFlag(flags.stake_too_low);
    if ((try val.authAddress()).equals(address) and
        (try del.getNextEpochStake()) >= limits.min_auth_address_stake)
    {
        try val.clearFlag(flags.withdrawn);
    }
    if ((try val.getFlags()) != old_flags) {
        try events.validatorStatusChanged(state, val_id, try val.getFlags());
    }
    if ((try val.getFlags()) == flags.ok) {
        if (try rewards.addToValset(state, val_id)) try keys.valsetExecution(state).push(val_id);
    }
}

/// `delegate<traits>(val_id, stake, address)`.
pub fn delegate(state: State, rev: MonadRevision, val_id: u64, stake: u256, address: Address) anyerror!void {
    const val = ValExecution.at(state, val_id);
    if (!(try val.exists())) return error.StakingUnknownValidator;
    if (stake < limits.dust_threshold) return error.StakingDelegationTooSmall;

    const del = Delegator.at(state, val_id, address);
    try rewards.pullDelegatorUpToDate(state, val_id, del);

    var need_future_accumulator = false;
    const active_epoch = try rewards.getActivationEpoch(state);
    if (try keys.inEpochDelayPeriod(state).load()) {
        need_future_accumulator = (try del.getNextDeltaEpoch()) == 0;
        try del.nextDeltaStake().store(try math.add(try del.nextDeltaStake().load(), stake));
        try del.setNextDeltaEpoch(active_epoch);
    } else {
        need_future_accumulator = (try del.getDeltaEpoch()) == 0;
        try del.deltaStake().store(try math.add(try del.deltaStake().load(), stake));
        try del.setDeltaEpoch(active_epoch);
    }
    if (need_future_accumulator) try rewards.incrementAccumulatorRefcount(state, val_id);
    try events.delegation(state, val_id, address, stake, active_epoch);

    const new_val_stake = try math.add(try val.stake().load(), stake);
    try val.stake().store(new_val_stake);
    try updateStatus(state, rev, val, val_id, del, address, new_val_stake);

    try linked_list.insert(linked_list.DelegatorsOfValidator, state, val_id, address);
    try linked_list.insert(linked_list.ValidatorsOfDelegator, state, address, val_id);
}

/// `precompile_delegate`: payable; a zero value is a successful no-op.
pub fn precompileDelegate(c: Call) anyerror![]u8 {
    var r = c.reader();
    const val_id = try r.u64Word();
    try r.expectEnd();
    if (c.value != 0) try delegate(c.state, c.rev, val_id, c.value, c.sender);
    return c.ok();
}

/// 33 (secp pubkey) + 48 (bls pubkey) + 20 (auth address) + 32 (stake) + 32 (commission).
pub const MESSAGE_SIZE = 33 + 48 + 20 + 32 + 32;

const Signed = struct {
    message: [MESSAGE_SIZE]u8,
    secp_sig: [64]u8,
    bls_sig: [96]u8,
};

fn decodeAddValidator(c: Call) anyerror!Signed {
    var r = c.reader();
    _ = try r.u256Word(); // message tail offset
    _ = try r.u256Word(); // secp signature tail offset
    _ = try r.u256Word(); // bls signature tail offset
    const message = try r.bytesTail(MESSAGE_SIZE);
    const secp_sig = try r.bytesTail(64);
    const bls_sig = try r.bytesTail(96);
    try r.expectEnd();
    return .{ .message = message, .secp_sig = secp_sig, .bls_sig = bls_sig };
}

const Keys = struct {
    secp_eth_address: Address,
    bls_eth_address: Address,
};

/// Signature checks in upstream order; returns the derived key addresses.
fn verifyKeys(signed: *const Signed) anyerror!Keys {
    const m = &signed.message;
    const secp_pubkey = crypto.SecpPubkey.parse(m[0..33].*) orelse return error.StakingInvalidSecpPubkey;
    const secp_sig = crypto.SecpSignature.parse(signed.secp_sig) orelse return error.StakingInvalidSecpSignature;
    if (!secp_sig.verify(secp_pubkey, m)) return error.StakingSecpSignatureVerificationFailed;
    const bls_pubkey = crypto.BlsPubkey.parse(m[33..81].*) orelse return error.StakingInvalidBlsPubkey;
    const bls_sig = crypto.BlsSignature.parse(signed.bls_sig) orelse return error.StakingInvalidBlsSignature;
    if (!bls_sig.verify(bls_pubkey, m)) return error.StakingBlsSignatureVerificationFailed;
    const commission = std.mem.readInt(u256, m[133..165], .big);
    if (commission > limits.max_commission) return error.StakingCommissionTooHigh;
    return .{
        .secp_eth_address = crypto.addressFromSecpKey(secp_pubkey.serializeUncompressed()),
        .bls_eth_address = crypto.addressFromBlsKey(bls_pubkey.serialize()),
    };
}

/// `precompile_add_validator<traits>`.
pub fn precompileAddValidator(c: Call) anyerror![]u8 {
    const signed = try decodeAddValidator(c);
    const m = &signed.message;
    const auth_address = Address{ .bytes = m[81..101].* };
    const signed_stake = std.mem.readInt(u256, m[101..133], .big);
    const commission = std.mem.readInt(u256, m[133..165], .big);
    if (signed_stake != c.value) return error.StakingInvalidInput;
    const stake = c.value;
    if (stake < limits.min_auth_address_stake) return error.StakingInsufficientStake;
    const derived = try verifyKeys(&signed);

    const val_id_cell = keys.U64Cell{ .state = c.state, .key = keys.valId(derived.secp_eth_address) };
    const val_id_bls_cell = keys.U64Cell{ .state = c.state, .key = keys.valIdBls(derived.bls_eth_address) };
    if ((try val_id_cell.loadChecked()) != null or (try val_id_bls_cell.loadChecked()) != null) {
        return error.StakingValidatorExists;
    }
    const val_id = (try keys.lastValId(c.state).load()) +% 1;
    try val_id_cell.store(val_id);
    try val_id_bls_cell.store(val_id);
    try keys.lastValId(c.state).store(val_id);

    const val = ValExecution.at(c.state, val_id);
    try val.storeKeys(.{ .secp_pubkey = m[0..33].*, .bls_pubkey = m[33..81].* });
    try val.storeAddressFlags(.{ .auth_address = auth_address, .flags = flags.stake_too_low });
    try val.commission().store(commission);
    try events.validatorCreated(c.state, val_id, auth_address, commission);

    try delegate(c.state, c.rev, val_id, stake, auth_address);
    return abi.encodeWord(c.allocator, abi.uintWord(val_id));
}
