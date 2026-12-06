//! Constants of the Monad staking precompile.
//!
//! Mirrors `category/execution/monad/staking/util/constants.{hpp,cpp}` (addresses, MON,
//! UNIT_BIAS, `limits::*`, syscall selectors, validator flags), the selector and gas tables
//! at the top of `category/execution/monad/staking/staking_contract.cpp`, and
//! `category/execution/monad/system_sender.hpp` (`SYSTEM_SENDER`).

const std = @import("std");
const hardforks = @import("../hardforks.zig");
const Address = @import("voltaire").Address;

pub const MonadRevision = hardforks.MonadRevision;

/// `STAKING_CA{0x1000}`.
pub const STAKING_CA: Address = Address.fromU256(0x1000);

/// `SYSTEM_SENDER = 0x6f49a8F621353f12378d0046E7d7e4b9B249DC9e`.
pub const SYSTEM_SENDER: Address = Address.fromU256(0x6f49a8F621353f12378d0046E7d7e4b9B249DC9e);

/// `PRIORITY_FEE_DIST_ADDRESS` (only used by in-protocol `distribute_priority_fees`).
pub const PRIORITY_FEE_DIST_ADDRESS: Address = Address.fromU256(0xfee5fee5fee5fee5fee5fee5fee5fee5fee5fee5);

/// MON has the same 18-decimal denomination as ether.
pub const MON: u256 = 1_000_000_000_000_000_000;

/// Accumulator precision (1e36).
pub const UNIT_BIAS: u256 = 1_000_000_000_000_000_000_000_000_000_000_000_000;

/// `limits` namespace: constants that can be forked in future releases.
pub const limits = struct {
    /// `1_gwei`.
    pub const dust_threshold: u256 = 1_000_000_000;
    pub const max_commission: u256 = MON;
    pub const min_auth_address_stake: u256 = 100_000 * MON;
    pub const min_external_reward: u256 = dust_threshold;
    /// 1e25.
    pub const max_external_reward: u256 = 10_000_000_000_000_000_000_000_000;
    pub const active_valset_size: u64 = 200;
    pub const array_pagination: u32 = 100;
    pub const maximum_block_reward: u256 = 25 * MON;
    pub const withdrawal_delay: u64 = 1;
    /// Largest `linkedListPagination` over all revisions (fixed result buffers).
    pub const max_linked_list_pagination: u32 = 100;

    /// 10M MON from MONAD_FIVE, 25M MON before.
    pub fn activeValidatorStake(rev: MonadRevision) u256 {
        if (rev.isAtLeast(.MONAD_FIVE)) return 10_000_000 * MON;
        return 25_000_000 * MON;
    }

    /// 100 before MONAD_EIGHT, 50 from MONAD_EIGHT (each list node occupies two slots).
    pub fn linkedListPagination(rev: MonadRevision) u32 {
        if (rev.isBefore(.MONAD_EIGHT)) return 100;
        return 50;
    }
};

/// `staking::tracks_proposer_val_id<traits>()`: MONAD_FIVE onward.
pub fn tracksProposerValId(rev: MonadRevision) bool {
    return rev.tracksProposerValId();
}

/// Validator flags (`ValidatorFlags*` enum).
pub const flags = struct {
    pub const ok: u64 = 0;
    pub const stake_too_low: u64 = 1 << 0;
    pub const withdrawn: u64 = 1 << 1;
    pub const double_sign: u64 = 1 << 2;
};

/// User-callable precompile selectors (`PrecompileSelector`).
pub const selector = struct {
    pub const ADD_VALIDATOR: u32 = 0xf145204c;
    pub const DELEGATE: u32 = 0x84994fec;
    pub const UNDELEGATE: u32 = 0x5cf41514;
    pub const COMPOUND: u32 = 0xb34fea67;
    pub const WITHDRAW: u32 = 0xaed2ee73;
    pub const CLAIM_REWARDS: u32 = 0xa76e2ca5;
    pub const CHANGE_COMMISSION: u32 = 0x9bdcc3c8;
    pub const EXTERNAL_REWARD: u32 = 0xe4b3303b;
    pub const GET_EPOCH: u32 = 0x757991a8;
    pub const GET_PROPOSER_VAL_ID: u32 = 0xfbacb0be;
    pub const GET_VALIDATOR: u32 = 0x2b6d639a;
    pub const GET_DELEGATOR: u32 = 0x573c1ce0;
    pub const GET_WITHDRAWAL_REQUEST: u32 = 0x56fa2045;
    pub const GET_CONSENSUS_VALIDATOR_SET: u32 = 0xfb29b729;
    pub const GET_SNAPSHOT_VALIDATOR_SET: u32 = 0xde66a368;
    pub const GET_EXECUTION_VALIDATOR_SET: u32 = 0x7cb074df;
    pub const GET_DELEGATIONS: u32 = 0x4fd66050;
    pub const GET_DELEGATORS: u32 = 0xa0843a26;
    /// System-call selectors (`staking::selector`).
    pub const REWARD: u32 = 0x791bdcf3;
    pub const SNAPSHOT: u32 = 0x157eeb21;
    pub const ON_EPOCH_CHANGE: u32 = 0x1d4e9f02;
};

/// keccak256 of an ABI signature string (`abi_encode_event_signature`).
pub fn keccak(comptime text: []const u8) [32]u8 {
    @setEvalBranchQuota(1_000_000);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(text, &out, .{});
    return out;
}

/// First four keccak bytes, big-endian (`abi_encode_selector`).
pub fn selectorOf(comptime text: []const u8) u32 {
    const h = comptime keccak(text);
    return std.mem.readInt(u32, h[0..4], .big);
}

comptime {
    const pairs = .{
        .{ "addValidator(bytes,bytes,bytes)", selector.ADD_VALIDATOR },
        .{ "delegate(uint64)", selector.DELEGATE },
        .{ "undelegate(uint64,uint256,uint8)", selector.UNDELEGATE },
        .{ "compound(uint64)", selector.COMPOUND },
        .{ "withdraw(uint64,uint8)", selector.WITHDRAW },
        .{ "claimRewards(uint64)", selector.CLAIM_REWARDS },
        .{ "changeCommission(uint64,uint256)", selector.CHANGE_COMMISSION },
        .{ "externalReward(uint64)", selector.EXTERNAL_REWARD },
        .{ "getEpoch()", selector.GET_EPOCH },
        .{ "getProposerValId()", selector.GET_PROPOSER_VAL_ID },
        .{ "getValidator(uint64)", selector.GET_VALIDATOR },
        .{ "getDelegator(uint64,address)", selector.GET_DELEGATOR },
        .{ "getWithdrawalRequest(uint64,address,uint8)", selector.GET_WITHDRAWAL_REQUEST },
        .{ "getConsensusValidatorSet(uint32)", selector.GET_CONSENSUS_VALIDATOR_SET },
        .{ "getSnapshotValidatorSet(uint32)", selector.GET_SNAPSHOT_VALIDATOR_SET },
        .{ "getExecutionValidatorSet(uint32)", selector.GET_EXECUTION_VALIDATOR_SET },
        .{ "getDelegations(address,uint64)", selector.GET_DELEGATIONS },
        .{ "getDelegators(uint64,address)", selector.GET_DELEGATORS },
        .{ "syscallReward(address)", selector.REWARD },
        .{ "syscallSnapshot()", selector.SNAPSHOT },
        .{ "syscallOnEpochChange(uint64)", selector.ON_EPOCH_CHANGE },
    };
    for (pairs) |pair| {
        if (selectorOf(pair[0]) != pair[1]) @compileError("selector mismatch: " ++ pair[0]);
    }
}

/// Gas per operation class (`WARM_SLOAD` .. `MEMORY_EXPANSION_COST`).
pub const op_gas = struct {
    pub const WARM_SLOAD: u64 = 100;
    pub const COLD_SLOAD: u64 = 8100;
    pub const WARM_SSTORE: u64 = 2900;
    pub const WARM_SSTORE_NONZERO: u64 = 2900;
    pub const COLD_SSTORE: u64 = 2900 + 8000;
    pub const EVENT_COSTS: u64 = 4275;
    pub const TRANSFER_COSTS: u64 = 11800;
    pub const EC_RECOVER_COST: u64 = 3000;
    pub const BLS_VERIFY_COST: u64 = 150000;
    pub const MEMORY_EXPANSION_COST: u64 = 4000;
};

/// `OpCount` = [warm sloads, cold sloads, warm sstores, warm nonzero sstores,
/// cold sstores, events, transfers].
fn computeCosts(comptime ops: [7]u64) u64 {
    const g = op_gas;
    return g.WARM_SLOAD * ops[0] + g.COLD_SLOAD * ops[1] + g.WARM_SSTORE * ops[2] +
        g.WARM_SSTORE_NONZERO * ops[3] + g.COLD_SSTORE * ops[4] + g.EVENT_COSTS * ops[5] +
        g.TRANSFER_COSTS * ops[6];
}

pub const gas = struct {
    pub const ADD_VALIDATOR: u64 = computeCosts(.{ 21, 22, 6, 15, 9, 3, 0 }) +
        op_gas.EC_RECOVER_COST + op_gas.BLS_VERIFY_COST;
    pub const DELEGATE: u64 = computeCosts(.{ 21, 17, 6, 14, 5, 2, 0 });
    pub const UNDELEGATE: u64 = computeCosts(.{ 15, 11, 8, 5, 1, 2, 0 });
    pub const WITHDRAW: u64 = computeCosts(.{ 11, 6, 1, 0, 0, 1, 1 });
    pub const COMPOUND: u64 = computeCosts(.{ 46, 17, 6, 29, 3, 3, 0 });
    pub const CLAIM_REWARDS: u64 = computeCosts(.{ 16, 11, 2, 11, 1, 1, 1 });
    pub const CHANGE_COMMISSION: u64 = computeCosts(.{ 0, 3, 0, 0, 1, 1, 0 });
    pub const EXTERNAL_REWARDS: u64 = computeCosts(.{ 0, 5, 0, 0, 2, 1, 0 });
    pub const GET_PROPOSER_VAL_ID: u64 = computeCosts(.{ 1, 0, 0, 0, 0, 0, 0 });
    pub const GET_EPOCH: u64 = computeCosts(.{ 2, 0, 0, 0, 0, 0, 0 });
    pub const GET_VALIDATOR: u64 = computeCosts(.{ 0, 12, 0, 0, 0, 0, 0 });
    pub const GET_DELEGATOR: u64 = computeCosts(.{ 15, 17, 1, 11, 1, 0, 0 });
    pub const GET_WITHDRAWAL_REQUEST: u64 = computeCosts(.{ 0, 3, 0, 0, 0, 0, 0 });
    pub const GET_VALIDATOR_SET: u64 = computeCosts(.{ 0, 100, 0, 0, 0, 0, 0 }) +
        op_gas.MEMORY_EXPANSION_COST;
    pub const LINKED_LIST_GETTER: u64 = computeCosts(.{ 0, 100, 0, 0, 0, 0, 0 }) +
        op_gas.MEMORY_EXPANSION_COST;
    /// `precompile_fallback` cost (short input, unknown or gated selector).
    pub const FALLBACK: u64 = 40000;
};

comptime {
    const expected = .{
        .{ gas.ADD_VALIDATOR, 505125 },         .{ gas.DELEGATE, 260850 },
        .{ gas.UNDELEGATE, 147750 },            .{ gas.WITHDRAW, 68675 },
        .{ gas.COMPOUND, 289325 },              .{ gas.CLAIM_REWARDS, 155375 },
        .{ gas.CHANGE_COMMISSION, 39475 },      .{ gas.EXTERNAL_REWARDS, 66575 },
        .{ gas.GET_EPOCH, 200 },                .{ gas.GET_PROPOSER_VAL_ID, 100 },
        .{ gas.GET_VALIDATOR, 97200 },          .{ gas.GET_DELEGATOR, 184900 },
        .{ gas.GET_WITHDRAWAL_REQUEST, 24300 }, .{ gas.GET_VALIDATOR_SET, 814000 },
        .{ gas.LINKED_LIST_GETTER, 814000 },
    };
    for (expected) |pair| {
        if (pair[0] != pair[1]) @compileError("staking gas cost mismatch");
    }
    if (limits.max_commission > MON) @compileError("max_commission must not exceed MON");
}

const testing = std.testing;

test "Monad staking: constants, limits and revision gating" {
    try testing.expectEqual(@as(u256, 0x1000), STAKING_CA.toU256());
    try testing.expectEqual(@as(u8, 0x6f), SYSTEM_SENDER.bytes[0]);
    try testing.expectEqual(@as(u8, 0x9e), SYSTEM_SENDER.bytes[19]);
    try testing.expectEqual(@as(u256, 25_000_000 * MON), limits.activeValidatorStake(.MONAD_FOUR));
    try testing.expectEqual(@as(u256, 10_000_000 * MON), limits.activeValidatorStake(.MONAD_FIVE));
    try testing.expectEqual(@as(u256, 10_000_000 * MON), limits.activeValidatorStake(.MONAD_TEN));
    try testing.expectEqual(@as(u32, 100), limits.linkedListPagination(.MONAD_SEVEN));
    try testing.expectEqual(@as(u32, 50), limits.linkedListPagination(.MONAD_EIGHT));
    try testing.expect(!tracksProposerValId(.MONAD_FOUR));
    try testing.expect(tracksProposerValId(.MONAD_FIVE));
    try testing.expectEqual(@as(u256, 1_000_000_000), limits.dust_threshold);
    try testing.expectEqual(@as(u64, 505125), gas.ADD_VALIDATOR);
    try testing.expectEqual(selector.DELEGATE, selectorOf("delegate(uint64)"));
}
