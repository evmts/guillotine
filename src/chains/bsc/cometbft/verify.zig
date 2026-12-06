//! Commit verification from greenfield-cometbft v1.3.2 `types/validator_set.go`:
//! `VerifyCommitLight` (by index, +2/3 of the light block's validators) and
//! `VerifyCommitLightTrusting` (by address, +1/3 of the trusted consensus-state
//! validators, `light.DefaultTrustLevel`). Both return as soon as the tally
//! exceeds the threshold, so signatures after that point are never checked.

const std = @import("std");
const messages = @import("messages.zig");
const hashing = @import("hashing.zig");
const ed25519 = @import("ed25519.zig");
const consensus_state = @import("consensus_state.zig");
const validate = @import("validate.zig");

const ConsensusState = consensus_state.ConsensusState;

/// Commit verification failure.
pub const Error = error{Invalid};

const max_total_voting_power = validate.max_total_voting_power;
/// `types.BlockIDFlagCommit`.
const flag_commit: u8 = 2;

/// Go `safeAddClip`.
fn addClip(a: i64, b: i64) i64 {
    const sum, const overflow = @addWithOverflow(a, b);
    if (overflow == 0) return sum;
    if (b < 0) return std.math.minInt(i64);
    return std.math.maxInt(i64);
}

/// Go `ValidatorSet.updateTotalVotingPower` over possibly negative powers;
/// the upstream panic (sum above the maximum) becomes an error.
pub fn trustedTotalVotingPower(cs: *const ConsensusState) Error!i64 {
    var sum: i64 = 0;
    for (0..cs.count()) |i| {
        sum = addClip(sum, cs.votingPower(i));
        if (sum > max_total_voting_power) return error.Invalid;
    }
    return sum;
}

fn checkSignature(
    chain_id: []const u8,
    commit: *const messages.Commit,
    index: usize,
    pub_key: *const [32]u8,
) Error!void {
    const sig = commit.signatures.items[index];
    var buf: [256]u8 = undefined;
    const msg = hashing.voteSignBytes(&buf, chain_id, commit.height, commit.round, commit.block_id, sig.timestamp);
    ed25519.verify(pub_key, msg, sig.signature) catch return error.Invalid;
}

/// `ValidatorSet.VerifyCommitLight` for the light block's own validators.
/// Caller guarantees one signature per validator, all keys ed25519, and a
/// non-negative total no larger than `MaxTotalVotingPower`.
pub fn verifyCommitLight(
    chain_id: []const u8,
    commit: *const messages.Commit,
    validators: []const messages.Validator,
) Error!void {
    if (validators.len != commit.signatures.items.len) return error.Invalid;
    var total: i64 = 0;
    for (validators) |v| total += v.voting_power;
    const needed = @divTrunc(total * 2, 3);
    var tallied: i64 = 0;
    for (commit.signatures.items, 0..) |sig, i| {
        if (sig.flag != flag_commit) continue;
        const v = validators[i];
        try checkSignature(chain_id, commit, i, v.pub_key.bytes[0..32]);
        tallied += v.voting_power;
        if (tallied > needed) return;
    }
    return error.Invalid;
}

fn findByAddress(cs: *const ConsensusState, addresses: []const [20]u8, address: []const u8) ?usize {
    for (addresses[0..cs.count()], 0..) |a, i| {
        if (std.mem.eql(u8, &a, address)) return i;
    }
    return null;
}

/// `ValidatorSet.VerifyCommitLightTrusting(chainID, commit, 1/3)` against the
/// trusted consensus-state validators (Go wrapping int64 tally).
pub fn verifyCommitLightTrusting(
    chain_id: []const u8,
    commit: *const messages.Commit,
    cs: *const ConsensusState,
) Error!void {
    const total = try trustedTotalVotingPower(cs);
    const needed = @divTrunc(total, 3);
    var addresses: [consensus_state.max_validators][20]u8 = undefined;
    for (0..cs.count()) |i| addresses[i] = cs.address(i);
    var seen: [consensus_state.max_validators]bool = @splat(false);
    var tallied: i64 = 0;
    for (commit.signatures.items, 0..) |sig, i| {
        if (sig.flag != flag_commit) continue;
        const index = findByAddress(cs, &addresses, sig.validator_address) orelse continue;
        if (seen[index]) return error.Invalid;
        seen[index] = true;
        try checkSignature(chain_id, commit, i, cs.pubKey(index));
        tallied +%= cs.votingPower(index);
        if (tallied > needed) return;
    }
    return error.Invalid;
}

const testing = std.testing;

test "trustedTotalVotingPower clips negatives and rejects totals above the maximum" {
    var buf: [consensus_state.header_len + 3 * consensus_state.validator_len]u8 = @splat(0);
    const rec = consensus_state.header_len;
    const len = consensus_state.validator_len;
    std.mem.writeInt(u64, buf[rec + 32 ..][0..8], @as(u64, 1 << 63), .big);
    std.mem.writeInt(u64, buf[rec + len + 32 ..][0..8], @as(u64, 1 << 63), .big);
    std.mem.writeInt(u64, buf[rec + 2 * len + 32 ..][0..8], 5, .big);
    const cs = try consensus_state.decode(&buf, false);
    try testing.expectEqual(std.math.minInt(i64) + 5, try trustedTotalVotingPower(&cs));

    std.mem.writeInt(u64, buf[rec + 32 ..][0..8], @intCast(max_total_voting_power), .big);
    std.mem.writeInt(u64, buf[rec + len + 32 ..][0..8], 0, .big);
    std.mem.writeInt(u64, buf[rec + 2 * len + 32 ..][0..8], 1, .big);
    const over = try consensus_state.decode(&buf, false);
    try testing.expectError(error.Invalid, trustedTotalVotingPower(&over));
}
