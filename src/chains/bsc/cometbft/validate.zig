//! `LightBlockFromProto` + `LightBlock.ValidateBasic` structural rules from
//! greenfield-cometbft v1.3.2 (`types/light.go`, `types/block.go`,
//! `types/validator.go`, `types/validator_set.go`, `crypto/encoding/codec.go`),
//! plus early rejection of inputs that upstream always rejects later:
//! more than 99 validators or a non-ed25519 validator key (`EncodeConsensusState`
//! fails), and a signature count that differs from the validator count
//! (`VerifyCommitLight` fails). Hash equalities are checked in `apply.zig`.

const std = @import("std");
const messages = @import("messages.zig");
const hashing = @import("hashing.zig");

/// Structural validation failure.
pub const Error = error{Invalid};

/// `types.MaxTotalVotingPower` = MaxInt64 / 8.
pub const max_total_voting_power: i64 = std.math.maxInt(i64) / 8;
/// `version.BlockProtocol`.
pub const block_protocol: u64 = 11;
/// `types.MaxChainIDLen`.
pub const max_chain_id_len = 50;

/// A light block whose structure passed every upstream basic check.
pub const Block = struct {
    header: *const messages.Header,
    commit: *const messages.Commit,
    validators: []const messages.Validator,
};

fn require(ok: bool) Error!void {
    if (!ok) return error.Invalid;
}

/// `types.ValidateHash`: empty or 32 bytes.
fn validHash(h: []const u8) bool {
    return h.len == 0 or h.len == 32;
}

fn validBlockId(id: messages.BlockId) bool {
    return validHash(id.hash) and validHash(id.parts.hash);
}

/// `Header.ValidateBasic`, plus non-empty `ValidatorsHash` (upstream fails the
/// light-block validator hash comparison otherwise).
pub fn checkHeader(h: *const messages.Header) Error!void {
    try require(h.version.block == block_protocol);
    try require(h.chain_id.len <= max_chain_id_len);
    try require(h.height > 0);
    try require(validBlockId(h.last_block_id));
    try require(validHash(h.last_commit_hash));
    try require(validHash(h.data_hash));
    try require(validHash(h.evidence_hash));
    try require(h.proposer_address.len == 20);
    try require(h.validators_hash.len == 32);
    try require(validHash(h.next_validators_hash));
    try require(validHash(h.consensus_hash));
    try require(validHash(h.last_results_hash));
    try require(h.randao_mix.len == 0 or h.randao_mix.len == 64);
}

/// `CommitSig.ValidateBasic` for the Go `BlockIDFlag` byte.
pub fn checkCommitSig(s: messages.CommitSig) Error!void {
    switch (s.flag) {
        1 => {
            try require(s.validator_address.len == 0);
            try require(s.timestamp.isZero());
            try require(s.signature.len == 0);
        },
        2, 3 => {
            try require(s.validator_address.len == 20);
            try require(s.signature.len > 0 and s.signature.len <= 64);
        },
        else => return error.Invalid,
    }
}

/// `CommitFromProto` + `Commit.ValidateBasic`.
pub fn checkCommit(c: *const messages.Commit) Error!void {
    try require(validBlockId(c.block_id));
    for (c.signatures.items) |s| try checkCommitSig(s);
    try require(c.height >= 0);
    try require(c.round >= 0);
    if (c.height >= 1) {
        try require(!c.block_id.isZero());
        try require(c.signatures.items.len > 0);
    }
}

/// `ValidatorFromProto` + `Validator.ValidateBasic`.
pub fn checkValidator(v: messages.Validator) Error!void {
    switch (v.pub_key.kind) {
        .none => return error.Invalid,
        .ed25519 => try require(v.pub_key.bytes.len == 32),
        .secp256k1 => try require(v.pub_key.bytes.len == 33),
    }
    try require(v.voting_power >= 0);
    try require(v.address.len == 20);
    try require(v.bls_key.len == 0 or v.bls_key.len == 48);
    try require(v.relayer_address.len == 0 or v.relayer_address.len == 20);
}

/// `ValidatorSetFromProto` + `ValidatorSet.ValidateBasic` + early rejections.
pub fn checkValidatorSet(set: *const messages.ValidatorSet) Error!void {
    const vals = set.validators.items;
    try require(vals.len > 0);
    try require(vals.len <= hashing.max_validators);
    var total: i64 = 0;
    for (vals) |v| {
        try checkValidator(v);
        try require(v.pub_key.kind == .ed25519);
        total = std.math.add(i64, total, v.voting_power) catch return error.Invalid;
        try require(total <= max_total_voting_power);
    }
    const proposer = set.proposer orelse return error.Invalid;
    try checkValidator(proposer);
}

/// Every structural check `DecodeLightBlockValidationInput` and
/// `LightBlock.ValidateBasic` perform, except hash equalities.
pub fn checkLightBlock(lb: *const messages.LightBlock, chain_id: []const u8) Error!Block {
    const sh = if (lb.signed_header) |*s| s else return error.Invalid;
    const set = if (lb.validator_set) |*s| s else return error.Invalid;
    const header = if (sh.header) |*h| h else return error.Invalid;
    const commit = if (sh.commit) |*c| c else return error.Invalid;
    try checkHeader(header);
    try checkCommit(commit);
    try checkValidatorSet(set);
    try require(std.mem.eql(u8, header.chain_id, chain_id));
    try require(commit.height == header.height);
    try require(commit.signatures.items.len == set.validators.items.len);
    return .{ .header = header, .commit = commit, .validators = set.validators.items };
}

const testing = std.testing;

test "checkCommitSig enforces absent, commit and nil flag rules" {
    const addr: [20]u8 = @splat(1);
    const sig: [64]u8 = @splat(2);
    try checkCommitSig(.{ .flag = 1 });
    try testing.expectError(error.Invalid, checkCommitSig(.{ .flag = 1, .validator_address = &addr }));
    try testing.expectError(error.Invalid, checkCommitSig(.{ .flag = 1, .timestamp = .{ .seconds = 0 } }));
    try checkCommitSig(.{ .flag = 2, .validator_address = &addr, .signature = &sig });
    try checkCommitSig(.{ .flag = 3, .validator_address = &addr, .signature = sig[0..1] });
    try testing.expectError(error.Invalid, checkCommitSig(.{ .flag = 2, .validator_address = &addr }));
    const unknown_low = messages.CommitSig{ .flag = 0, .validator_address = &addr, .signature = &sig };
    try testing.expectError(error.Invalid, checkCommitSig(unknown_low));
    const unknown_high = messages.CommitSig{ .flag = 4, .validator_address = &addr, .signature = &sig };
    try testing.expectError(error.Invalid, checkCommitSig(unknown_high));
}

test "checkValidator enforces key, power, address and bridge key sizes" {
    const addr: [20]u8 = @splat(1);
    const key: [33]u8 = @splat(3);
    const bls: [48]u8 = @splat(4);
    const ok = messages.Validator{ .address = &addr, .pub_key = .{ .kind = .ed25519, .bytes = key[0..32] } };
    try checkValidator(ok);
    var v = ok;
    v.pub_key = .{ .kind = .secp256k1, .bytes = &key };
    try checkValidator(v);
    v.pub_key = .{};
    try testing.expectError(error.Invalid, checkValidator(v));
    v = ok;
    v.voting_power = -1;
    try testing.expectError(error.Invalid, checkValidator(v));
    v = ok;
    v.bls_key = bls[0..47];
    try testing.expectError(error.Invalid, checkValidator(v));
    v.bls_key = &bls;
    try checkValidator(v);
    v.relayer_address = addr[0..19];
    try testing.expectError(error.Invalid, checkValidator(v));
}

test "checkValidatorSet rejects empty, oversized power, secp256k1 member and missing proposer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const addr: [20]u8 = @splat(1);
    const key: [33]u8 = @splat(3);
    const val = messages.Validator{ .address = &addr, .pub_key = .{ .kind = .ed25519, .bytes = key[0..32] } };
    var set: messages.ValidatorSet = .{};
    try testing.expectError(error.Invalid, checkValidatorSet(&set));
    try set.validators.append(arena, val);
    try testing.expectError(error.Invalid, checkValidatorSet(&set));
    set.proposer = .{ .address = &addr, .pub_key = .{ .kind = .secp256k1, .bytes = &key } };
    try checkValidatorSet(&set);
    set.validators.items[0].voting_power = max_total_voting_power + 1;
    try testing.expectError(error.Invalid, checkValidatorSet(&set));
    set.validators.items[0].voting_power = max_total_voting_power;
    try checkValidatorSet(&set);
    set.validators.items[0].pub_key = .{ .kind = .secp256k1, .bytes = &key };
    try testing.expectError(error.Invalid, checkValidatorSet(&set));
}
