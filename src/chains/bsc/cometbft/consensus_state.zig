//! BSC light-client consensus state codec (`core/vm/lightclient/v2/lightclient.go`
//! at bnb-chain/bsc 26d60afe): `DecodeConsensusState`, `validateUniqueValidatorSet`,
//! `EncodeConsensusState` and `EncodeLightBlockValidationResult`.
//!
//! Layout: | chainID 32 | height 8 | nextValidatorSetHash 32 |
//!         [{ pubkey 32 | voting power 8 | relayer address 20 | relayer BLS key 48 }]

const std = @import("std");
const messages = @import("messages.zig");
const hashing = @import("hashing.zig");

/// Consensus state decoding or uniqueness failure.
pub const Error = error{Invalid};

/// Bytes before the validator list.
pub const header_len: usize = 72;
/// Bytes per encoded validator.
pub const validator_len: usize = 108;
/// Maximum validators in an encoded consensus state.
pub const max_validators: usize = hashing.max_validators;
/// Maximum encoded consensus state length (99 validators).
pub const max_len: usize = header_len + max_validators * validator_len;
/// Bytes of the result prefix (changed flag, padding, big-endian length).
pub const result_prefix_len: usize = 32;

/// A decoded consensus state viewing the caller's input bytes.
pub const ConsensusState = struct {
    /// Chain ID with leading and trailing NUL bytes trimmed (`bytes.Trim`).
    chain_id: []const u8,
    height: u64,
    next_validator_set_hash: *const [32]u8,
    /// `count() * validator_len` raw validator records.
    validators: []const u8,

    /// Number of validators.
    pub fn count(cs: *const ConsensusState) usize {
        return cs.validators.len / validator_len;
    }

    /// Raw 108-byte record of validator `i`.
    pub fn record(cs: *const ConsensusState, i: usize) *const [validator_len]u8 {
        return cs.validators[i * validator_len ..][0..validator_len];
    }

    /// Ed25519 public key of validator `i`.
    pub fn pubKey(cs: *const ConsensusState, i: usize) *const [32]u8 {
        return cs.record(i)[0..32];
    }

    /// Voting power of validator `i` (`int64(binary.BigEndian.Uint64(..))`).
    pub fn votingPower(cs: *const ConsensusState, i: usize) i64 {
        return @bitCast(std.mem.readInt(u64, cs.record(i)[32..40], .big));
    }

    /// Relayer address of validator `i` (always 20 bytes).
    pub fn relayer(cs: *const ConsensusState, i: usize) []const u8 {
        return cs.record(i)[40..60];
    }

    /// Relayer BLS key of validator `i` (always 48 bytes).
    pub fn blsKey(cs: *const ConsensusState, i: usize) []const u8 {
        return cs.record(i)[60..108];
    }

    /// `tmhash.SumTruncated(pubkey)`: first 20 bytes of SHA-256.
    pub fn address(cs: *const ConsensusState, i: usize) [20]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(cs.pubKey(i), &digest, .{});
        return digest[0..20].*;
    }

    /// `ValidatorSet.Hash` of this consensus state's validators.
    pub fn validatorSetHash(cs: *const ConsensusState) hashing.Hash {
        var leaves: [max_validators]hashing.Hash = undefined;
        const n = cs.count();
        for (0..n) |i| {
            leaves[i] = hashing.validatorLeaf(.{
                .pub_key = cs.pubKey(i),
                .voting_power = cs.votingPower(i),
                .bls_key = cs.blsKey(i),
                .relayer_address = cs.relayer(i),
            });
        }
        return hashing.validatorSetHash(leaves[0..n]);
    }
};

/// Per-validator identity fields compared by `validateUniqueValidatorSet`.
pub const Identity = struct {
    address: []const u8,
    pub_key: []const u8,
    bls_key: []const u8,
    relayer_address: []const u8,
};

fn isUnset(value: []const u8) bool {
    for (value) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn hasDuplicate(ids: []const Identity, comptime field: []const u8, comptime ignore_unset: bool) bool {
    for (ids, 0..) |a, i| {
        const lhs = @field(a, field);
        if (ignore_unset and isUnset(lhs)) continue;
        for (ids[i + 1 ..]) |b| {
            if (std.mem.eql(u8, lhs, @field(b, field))) return true;
        }
    }
    return false;
}

/// `validateUniqueValidatorSet`: addresses and public keys must be unique; BLS
/// keys and relayer addresses must be unique unless empty or all zero.
pub fn checkUnique(ids: []const Identity) Error!void {
    if (hasDuplicate(ids, "address", false)) return error.Invalid;
    if (hasDuplicate(ids, "pub_key", false)) return error.Invalid;
    if (hasDuplicate(ids, "bls_key", true)) return error.Invalid;
    if (hasDuplicate(ids, "relayer_address", true)) return error.Invalid;
}

/// `DecodeConsensusState(input, requireUniqueValidators)`.
pub fn decode(input: []const u8, require_unique: bool) Error!ConsensusState {
    if (input.len <= header_len) return error.Invalid;
    if ((input.len - header_len) % validator_len != 0) return error.Invalid;
    if (input.len > max_len) return error.Invalid;
    const cs = ConsensusState{
        .chain_id = std.mem.trim(u8, input[0..32], "\x00"),
        .height = std.mem.readInt(u64, input[32..40], .big),
        .next_validator_set_hash = input[40..72],
        .validators = input[header_len..],
    };
    if (require_unique) {
        var addresses: [max_validators][20]u8 = undefined;
        var ids: [max_validators]Identity = undefined;
        const n = cs.count();
        for (0..n) |i| {
            addresses[i] = cs.address(i);
            ids[i] = .{
                .address = &addresses[i],
                .pub_key = cs.pubKey(i),
                .bls_key = cs.blsKey(i),
                .relayer_address = cs.relayer(i),
            };
        }
        try checkUnique(ids[0..n]);
    }
    return cs;
}

/// `EncodeLightBlockValidationResult(changed, EncodeConsensusState(cs'))` where
/// cs' has `chain_id`, `height`, `next_hash` and the light block's validators.
/// Caller guarantees 1..99 ed25519 validators with validated field sizes and
/// `chain_id.len <= 32`. Returned slice is owned by the caller.
pub fn encodeResult(
    allocator: std.mem.Allocator,
    changed: bool,
    chain_id: []const u8,
    height: u64,
    next_hash: []const u8,
    validators: []const messages.Validator,
) std.mem.Allocator.Error![]u8 {
    const state_len = header_len + validators.len * validator_len;
    const out = try allocator.alloc(u8, result_prefix_len + state_len);
    @memset(out, 0);
    if (changed) out[0] = 1;
    std.mem.writeInt(u64, out[24..32], state_len, .big);
    const state = out[result_prefix_len..];
    @memcpy(state[0..chain_id.len], chain_id);
    std.mem.writeInt(u64, state[32..40], height, .big);
    @memcpy(state[40..][0..next_hash.len], next_hash);
    for (validators, 0..) |v, i| {
        const rec = state[header_len + i * validator_len ..][0..validator_len];
        @memcpy(rec[0..32], v.pub_key.bytes);
        std.mem.writeInt(u64, rec[32..40], @bitCast(v.voting_power), .big);
        @memcpy(rec[40..][0..v.relayer_address.len], v.relayer_address);
        @memcpy(rec[60..][0..v.bls_key.len], v.bls_key);
    }
    return out;
}

const testing = std.testing;

test "decode rejects bad lengths and trims NULs from both ends of the chain ID" {
    var buf: [header_len + validator_len]u8 = @splat(0);
    buf[1] = 'a';
    buf[2] = 0;
    buf[3] = 'b';
    std.mem.writeInt(u64, buf[32..40], 9, .big);
    const cs = try decode(&buf, true);
    try testing.expectEqualSlices(u8, "a\x00b", cs.chain_id);
    try testing.expectEqual(@as(u64, 9), cs.height);
    try testing.expectEqual(@as(usize, 1), cs.count());
    try testing.expectError(error.Invalid, decode(buf[0..header_len], false));
    try testing.expectError(error.Invalid, decode(buf[0 .. buf.len - 1], false));
}

test "decode rejects more than 99 validators" {
    const len = header_len + 100 * validator_len;
    const buf = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(buf);
    @memset(buf, 0);
    try testing.expectError(error.Invalid, decode(buf, false));
    _ = try decode(buf[0 .. len - validator_len], false);
}

test "checkUnique ignores unset bridge keys and rejects duplicates" {
    const zero_bls: [48]u8 = @splat(0);
    const bls: [48]u8 = @splat(5);
    var ids = [_]Identity{
        .{ .address = "a", .pub_key = "p", .bls_key = &zero_bls, .relayer_address = "" },
        .{ .address = "b", .pub_key = "q", .bls_key = &zero_bls, .relayer_address = "" },
    };
    try checkUnique(&ids);
    ids[1].address = "a";
    try testing.expectError(error.Invalid, checkUnique(&ids));
    ids[1].address = "b";
    ids[1].pub_key = "p";
    try testing.expectError(error.Invalid, checkUnique(&ids));
    ids[1].pub_key = "q";
    ids[0].bls_key = &bls;
    ids[1].bls_key = &bls;
    try testing.expectError(error.Invalid, checkUnique(&ids));
    ids[1].bls_key = "";
    ids[0].relayer_address = "r";
    ids[1].relayer_address = "r";
    try testing.expectError(error.Invalid, checkUnique(&ids));
}
