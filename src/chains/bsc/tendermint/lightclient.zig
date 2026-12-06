//! BSC lightclient v1 `ConsensusState` and `ApplyHeader` with Tendermint v0.31
//! `SignedHeader.ValidateBasic`, `ValidatorSet.VerifyCommit` and `VerifyFutureCommit`.

const std = @import("std");
const amino = @import("amino.zig");
const hash = @import("hash.zig");
const pubkey = @import("pubkey.zig");
const types = @import("types.zig");

const Error = amino.Error;
const Allocator = std.mem.Allocator;

const chain_id_length = 32;
const fixed_length = 32 + 8 + 32 + 32;
const validator_length = 32 + 8;
const max_consensus_state_length = 32 * (128 - 1);
const precommit_type: u8 = 0x02;
const max_total_voting_power: i64 = std.math.maxInt(i64) / 8;

/// Lightclient v1 `ConsensusState`.
pub const ConsensusState = struct {
    chain_id: []const u8,
    height: u64,
    app_hash: []const u8,
    cur_validator_set_hash: []const u8,
    next_validators: []const ?types.Validator,
};

/// `DecodeConsensusState`: fixed fields, then `{ed25519 pubkey, voting power}` entries.
pub fn decodeConsensusState(gpa: Allocator, input: []const u8) Error!ConsensusState {
    if (input.len <= fixed_length or (input.len - fixed_length) % validator_length != 0) return error.Invalid;
    const count = (input.len - fixed_length) / validator_length;
    const validators = try gpa.alloc(?types.Validator, count);
    for (validators, 0..) |*slot, i| {
        const entry = input[fixed_length + i * validator_length ..][0..validator_length];
        const key: [32]u8 = entry[0..32].*;
        const address = try gpa.alloc(u8, 20);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&key, &digest, .{});
        @memcpy(address, digest[0..20]);
        slot.* = .{
            .address = address,
            .pub_key = .{ .ed25519 = key },
            .voting_power = @bitCast(std.mem.readInt(u64, entry[32..40], .big)),
        };
    }
    return .{
        .chain_id = std.mem.trim(u8, input[0..chain_id_length], &.{0}),
        .height = std.mem.readInt(u64, input[32..40], .big),
        .app_hash = input[40..72],
        .cur_validator_set_hash = input[72..104],
        .next_validators = validators,
    };
}

fn copyPadded(dst: []u8, src: []const u8) void {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
}

/// `EncodeConsensusState`, written after the 32-byte result header into a buffer
/// allocated with `out_gpa`. Byte 0 is the validator-set-changed flag.
pub fn encodeResult(out_gpa: Allocator, cs: ConsensusState, changed: bool) Error![]u8 {
    if (cs.next_validators.len > (max_consensus_state_length - fixed_length) / validator_length) {
        return error.Invalid;
    }
    if (cs.chain_id.len > chain_id_length) return error.Invalid;
    for (cs.next_validators) |maybe| {
        const v = maybe orelse return error.Invalid;
        const key = v.pub_key orelse return error.Invalid;
        if (key != .ed25519) return error.Invalid;
    }
    const length = fixed_length + cs.next_validators.len * validator_length;
    const out = try out_gpa.alloc(u8, 32 + length);
    @memset(out, 0);
    if (changed) out[0] = 0x01;
    std.mem.writeInt(u64, out[24..32], length, .big);
    const body = out[32..];
    copyPadded(body[0..32], cs.chain_id);
    std.mem.writeInt(u64, body[32..40], cs.height, .big);
    copyPadded(body[40..72], cs.app_hash);
    copyPadded(body[72..104], cs.cur_validator_set_hash);
    for (cs.next_validators, 0..) |maybe, i| {
        const entry = body[fixed_length + i * validator_length ..][0..validator_length];
        const v = maybe orelse return error.Invalid;
        const key = v.pub_key orelse return error.Invalid;
        switch (key) {
            .ed25519 => |k| @memcpy(entry[0..32], &k),
            else => return error.Invalid,
        }
        std.mem.writeInt(u64, entry[32..40], @bitCast(v.voting_power), .big);
    }
    return out;
}

const HeightRound = struct { height: i64 = 0, round: i64 = 0 };

/// `Commit.memoizeHeightRound`: the first non-nil precommit's height and round.
fn heightRound(commit: types.Commit) HeightRound {
    for (commit.precommits) |maybe| {
        if (maybe) |p| return .{ .height = p.height, .round = p.round };
    }
    return .{};
}

fn bytesEql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn optDigestEql(digest: ?hash.Digest, b: []const u8) bool {
    if (digest) |d| return bytesEql(&d, b);
    return b.len == 0;
}

fn blockIdEql(a: types.BlockId, b: types.BlockId) bool {
    return bytesEql(a.hash, b.hash) and a.parts.total == b.parts.total and bytesEql(a.parts.hash, b.parts.hash);
}

/// `Commit.ValidateBasic`.
fn validateCommit(commit: types.Commit) Error!void {
    const id = commit.block_id;
    if (id.hash.len == 0 and id.parts.total == 0 and id.parts.hash.len == 0) return error.Invalid;
    if (commit.precommits.len == 0) return error.Invalid;
    const hr = heightRound(commit);
    for (commit.precommits) |maybe| {
        const p = maybe orelse continue;
        if (p.type != precommit_type or p.height != hr.height or p.round != hr.round) return error.Invalid;
    }
}

/// `lightclient/v1 Header.Validate(chainID)` including `SignedHeader.ValidateBasic`.
fn validateHeader(gpa: Allocator, lh: types.LightHeader, chain_id: []const u8) Error!void {
    const h = lh.header orelse return error.Invalid;
    const commit = lh.commit orelse return error.Invalid;
    if (!bytesEql(h.chain_id, chain_id)) return error.Invalid;
    if (heightRound(commit).height != h.height) return error.Invalid;
    if (!optDigestEql(try hash.headerHash(gpa, h), commit.block_id.hash)) return error.Invalid;
    try validateCommit(commit);
    const vals = lh.validator_set orelse return error.Invalid;
    const next = lh.next_validator_set orelse return error.Invalid;
    if (!optDigestEql(try hash.validatorSetHash(gpa, vals.validators), h.validators_hash)) return error.Invalid;
    if (!optDigestEql(try hash.validatorSetHash(gpa, next.validators), h.next_validators_hash)) return error.Invalid;
}

/// Go `safeAddClip`.
fn safeAddClip(a: i64, b: i64) i64 {
    const sum = @addWithOverflow(a, b);
    if (sum[1] == 0) return sum[0];
    return if (b < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

/// `ValidatorSet.TotalVotingPower`; Go panics once the running sum exceeds the cap.
fn totalVotingPower(validators: []const ?types.Validator) Error!i64 {
    var sum: i64 = 0;
    for (validators) |maybe| {
        const v = maybe orelse return error.Invalid;
        sum = safeAddClip(sum, v.voting_power);
        if (sum > max_total_voting_power) return error.Invalid;
    }
    return sum;
}

fn twoThirds(total: i64) i64 {
    return @divTrunc(total *% 2, 3);
}

/// Everything a commit signature check needs.
const CommitCheck = struct {
    chain_id: []const u8,
    block_id: types.BlockId,
    height: i64,
    commit: types.Commit,
};

fn verifyPrecommit(gpa: Allocator, check: CommitCheck, key: ?pubkey.PubKey, vote: types.Vote) Error!void {
    const k = key orelse return error.Invalid;
    const hr = heightRound(check.commit);
    const msg = try hash.voteSignBytes(gpa, check.chain_id, hr.height, hr.round, vote);
    try pubkey.verify(gpa, k, msg, vote.signature);
}

/// `ValidatorSet.VerifyCommit`.
fn verifyCommit(gpa: Allocator, validators: []const ?types.Validator, check: CommitCheck) Error!void {
    const commit = check.commit;
    try validateCommit(commit);
    if (validators.len != commit.precommits.len) return error.Invalid;
    if (check.height != heightRound(commit).height) return error.Invalid;
    if (!blockIdEql(check.block_id, commit.block_id)) return error.Invalid;
    var tallied: i64 = 0;
    for (commit.precommits, 0..) |maybe, idx| {
        const p = maybe orelse continue;
        const v = validators[idx] orelse return error.Invalid;
        try verifyPrecommit(gpa, check, v.pub_key, p);
        if (blockIdEql(check.block_id, p.block_id)) tallied +%= v.voting_power;
    }
    if (tallied <= twoThirds(try totalVotingPower(validators))) return error.Invalid;
}

/// `ValidatorSet.GetByAddress`: Go `sort.Search` over the set in its given order.
fn indexByAddress(validators: []const ?types.Validator, address: []const u8) Error!?usize {
    var lo: usize = 0;
    var hi: usize = validators.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const v = validators[mid] orelse return error.Invalid;
        if (std.mem.order(u8, address, v.address) != .gt) hi = mid else lo = mid + 1;
    }
    if (lo >= validators.len) return null;
    const v = validators[lo] orelse return error.Invalid;
    return if (bytesEql(v.address, address)) lo else null;
}

/// `ValidatorSet.VerifyFutureCommit`: `new_set` must sign, and > 2/3 of `old` must too.
fn verifyFutureCommit(
    gpa: Allocator,
    old: []const ?types.Validator,
    new_set: []const ?types.Validator,
    check: CommitCheck,
) Error!void {
    try verifyCommit(gpa, new_set, check);
    const round = heightRound(check.commit).round;
    const seen = try gpa.alloc(bool, old.len);
    @memset(seen, false);
    var old_power: i64 = 0;
    for (check.commit.precommits) |maybe| {
        const p = maybe orelse continue;
        if (p.height != check.height or p.round != round or p.type != precommit_type) return error.Invalid;
        const idx = (try indexByAddress(old, p.validator_address)) orelse continue;
        if (seen[idx]) continue;
        seen[idx] = true;
        const v = old[idx] orelse return error.Invalid;
        try verifyPrecommit(gpa, check, v.pub_key, p);
        if (blockIdEql(check.block_id, p.block_id)) old_power +%= v.voting_power;
    }
    if (old_power <= twoThirds(try totalVotingPower(old))) return error.Invalid;
}

/// `ConsensusState.ApplyHeader`: verify `lh` and advance `cs`; returns `validatorSetChanged`.
pub fn applyHeader(gpa: Allocator, cs: *ConsensusState, lh: types.LightHeader) Error!bool {
    const h = lh.header orelse return error.Invalid;
    const height: u64 = @bitCast(h.height);
    if (height <= cs.height) return error.Invalid;
    try validateHeader(gpa, lh, cs.chain_id);
    const commit = lh.commit orelse return error.Invalid;
    const trusted = try hash.validatorSetHash(gpa, cs.next_validators);
    const check = CommitCheck{
        .chain_id = cs.chain_id,
        .block_id = commit.block_id,
        .height = h.height,
        .commit = commit,
    };
    if (cs.height == @as(u64, @bitCast(h.height -% 1))) {
        if (!optDigestEql(trusted, h.validators_hash)) return error.Invalid;
        try verifyCommit(gpa, cs.next_validators, check);
    } else {
        const new_set = lh.validator_set orelse return error.Invalid;
        try verifyFutureCommit(gpa, cs.next_validators, new_set.validators, check);
    }
    const changed = !bytesEql(cs.cur_validator_set_hash, h.validators_hash) or
        !optDigestEql(trusted, h.next_validators_hash);
    const next = lh.next_validator_set orelse return error.Invalid;
    cs.height = height;
    cs.app_hash = h.app_hash;
    cs.cur_validator_set_hash = h.validators_hash;
    cs.next_validators = next.validators;
    return changed;
}

test "decodeConsensusState validates length and trims the chain id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var input = @as([fixed_length + validator_length]u8, @splat(0));
    input[0] = 0;
    input[1] = 'b';
    input[2] = 'c';
    input[39] = 9;
    input[fixed_length + 39] = 7;
    const cs = try decodeConsensusState(gpa, &input);
    try std.testing.expectEqualSlices(u8, "bc", cs.chain_id);
    try std.testing.expectEqual(@as(u64, 9), cs.height);
    try std.testing.expectEqual(@as(i64, 7), cs.next_validators[0].?.voting_power);
    try std.testing.expectError(error.Invalid, decodeConsensusState(gpa, input[0..fixed_length]));
    try std.testing.expectError(error.Invalid, decodeConsensusState(gpa, input[0 .. input.len - 1]));
}

test "encodeResult rejects too many or non-ed25519 validators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const v = types.Validator{ .pub_key = .{ .ed25519 = @as([32]u8, @splat(3)) }, .voting_power = 1 };
    var many: [100]?types.Validator = undefined;
    @memset(&many, v);
    var cs = ConsensusState{
        .chain_id = "x",
        .height = 1,
        .app_hash = &(@as([40]u8, @splat(5))),
        .cur_validator_set_hash = &.{6},
        .next_validators = many[0..99],
    };
    const out = try encodeResult(gpa, cs, true);
    try std.testing.expectEqual(@as(usize, 32 + fixed_length + 99 * validator_length), out.len);
    try std.testing.expectEqual(@as(u8, 1), out[0]);
    try std.testing.expectEqual(@as(u8, 5), out[32 + 71]);
    try std.testing.expectEqual(@as(u8, 6), out[32 + 72]);
    try std.testing.expectEqual(@as(u8, 0), out[32 + 73]);
    cs.next_validators = &many;
    try std.testing.expectError(error.Invalid, encodeResult(gpa, cs, false));
    const secp = [_]?types.Validator{.{ .pub_key = .{ .secp256k1 = &.{2} } }};
    cs.next_validators = &secp;
    try std.testing.expectError(error.Invalid, encodeResult(gpa, cs, false));
}

test "indexByAddress mirrors sort.Search on unsorted sets" {
    const a = types.Validator{ .address = &.{0x30} };
    const b = types.Validator{ .address = &.{0x10} };
    const c = types.Validator{ .address = &.{0x20} };
    const set = [_]?types.Validator{ a, b, c };
    try std.testing.expectEqual(@as(?usize, 2), try indexByAddress(&set, &.{0x20}));
    // 0x30 sits at index 0 but binary search over the unsorted set misses it.
    try std.testing.expectEqual(@as(?usize, null), try indexByAddress(&set, &.{0x30}));
    try std.testing.expectEqual(@as(?usize, null), try indexByAddress(&set, &.{0x10}));
}
