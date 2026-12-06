//! `DecodeLightBlockValidationInput` + `ConsensusState.ApplyLightBlock(block, isHertz=true)`
//! from bnb-chain/bsc 26d60afe `core/vm/lightclient/v2/lightclient.go`.
//!
//! Input: | consensus state length (32 bytes, big-endian u64 in the last 8) |
//!        | consensus state | protobuf `tendermint.types.LightBlock` |

const std = @import("std");
const messages = @import("messages.zig");
const hashing = @import("hashing.zig");
const validate = @import("validate.zig");
const verify = @import("verify.zig");
const consensus_state = @import("consensus_state.zig");

const ConsensusState = consensus_state.ConsensusState;

/// Any upstream failure, or arena exhaustion.
pub const Error = error{Invalid} || std.mem.Allocator.Error;

/// Bytes of the consensus state length prefix.
pub const length_prefix_len: usize = 32;

/// Decoded and structurally validated precompile input.
pub const Decoded = struct {
    cs: ConsensusState,
    block: validate.Block,
};

/// Successful `ApplyLightBlock` result.
pub const Applied = struct {
    changed: bool,
    chain_id: []const u8,
    height: u64,
    next_validator_set_hash: []const u8,
    validators: []const messages.Validator,
};

fn require(ok: bool) Error!void {
    if (!ok) return error.Invalid;
}

/// Split the input and decode the consensus state (`DecodeLightBlockValidationInput` framing).
pub fn splitInput(input: []const u8, require_unique: bool) Error!struct { cs: ConsensusState, block: []const u8 } {
    try require(input.len > length_prefix_len);
    const cs_len = std.mem.readInt(u64, input[24..32], .big);
    const rest = input.len - length_prefix_len;
    try require(cs_len < rest);
    const end = length_prefix_len + @as(usize, @intCast(cs_len));
    const cs = consensus_state.decode(input[length_prefix_len..end], require_unique) catch return error.Invalid;
    return .{ .cs = cs, .block = input[end..] };
}

fn checkUniqueBlock(validators: []const messages.Validator) Error!void {
    var ids: [hashing.max_validators]consensus_state.Identity = undefined;
    for (validators, 0..) |v, i| {
        ids[i] = .{
            .address = v.address,
            .pub_key = v.pub_key.bytes,
            .bls_key = v.bls_key,
            .relayer_address = v.relayer_address,
        };
    }
    consensus_state.checkUnique(ids[0..validators.len]) catch return error.Invalid;
}

/// `DecodeLightBlockValidationInput` plus every structural `ValidateBasic` rule.
/// `light_block` is allocated in `arena` and must outlive the returned view.
pub fn decodeInput(
    arena: std.mem.Allocator,
    input: []const u8,
    require_unique: bool,
    light_block: *messages.LightBlock,
) Error!Decoded {
    const parts = try splitInput(input, require_unique);
    light_block.* = messages.decodeLightBlock(arena, parts.block) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return error.Invalid,
    };
    const block = validate.checkLightBlock(light_block, parts.cs.chain_id) catch return error.Invalid;
    if (require_unique) try checkUniqueBlock(block.validators);
    return .{ .cs = parts.cs, .block = block };
}

fn validatorSetHash(validators: []const messages.Validator) hashing.Hash {
    var leaves: [hashing.max_validators]hashing.Hash = undefined;
    for (validators, 0..) |v, i| {
        leaves[i] = hashing.validatorLeaf(.{
            .pub_key = v.pub_key.bytes[0..32],
            .voting_power = v.voting_power,
            .bls_key = v.bls_key,
            .relayer_address = v.relayer_address,
        });
    }
    return hashing.validatorSetHash(leaves[0..validators.len]);
}

/// `ConsensusState.ApplyLightBlock(block, isHertz=true)`.
pub fn applyLightBlock(d: *const Decoded) Error!Applied {
    const cs = &d.cs;
    const header = d.block.header;
    const commit = d.block.commit;
    const height: u64 = @intCast(header.height);
    try require(height > cs.height);

    const block_hash = hashing.headerHash(header);
    try require(std.mem.eql(u8, &block_hash, commit.block_id.hash));
    const set_hash = validatorSetHash(d.block.validators);
    try require(std.mem.eql(u8, &set_hash, header.validators_hash));

    if (cs.height == height - 1) {
        try require(std.mem.eql(u8, cs.next_validator_set_hash, header.validators_hash));
    } else {
        verify.verifyCommitLightTrusting(cs.chain_id, commit, cs) catch return error.Invalid;
    }
    verify.verifyCommitLight(cs.chain_id, commit, d.block.validators) catch return error.Invalid;

    const trusted_hash = cs.validatorSetHash();
    return .{
        .changed = !std.mem.eql(u8, &trusted_hash, header.validators_hash),
        .chain_id = cs.chain_id,
        .height = height,
        .next_validator_set_hash = header.next_validators_hash,
        .validators = d.block.validators,
    };
}

/// Full precompile computation; the output is allocated with `allocator`.
pub fn run(allocator: std.mem.Allocator, input: []const u8, require_unique: bool) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var light_block: messages.LightBlock = .{};
    const decoded = try decodeInput(arena_state.allocator(), input, require_unique, &light_block);
    const applied = try applyLightBlock(&decoded);
    return consensus_state.encodeResult(
        allocator,
        applied.changed,
        applied.chain_id,
        applied.height,
        applied.next_validator_set_hash,
        applied.validators,
    );
}

const testing = std.testing;

test "splitInput enforces framing boundaries and overflow-safe lengths" {
    var buf: [40]u8 = @splat(0);
    try testing.expectError(error.Invalid, splitInput(buf[0..32], false));
    std.mem.writeInt(u64, buf[24..32], std.math.maxInt(u64), .big);
    try testing.expectError(error.Invalid, splitInput(&buf, false));
    std.mem.writeInt(u64, buf[24..32], 8, .big);
    try testing.expectError(error.Invalid, splitInput(&buf, false));
    std.mem.writeInt(u64, buf[24..32], 7, .big);
    try testing.expectError(error.Invalid, splitInput(&buf, false));
}

const vectors = @import("test_vectors.zig");

/// Test-only: `| 32-byte length | cs | block |` from hex.
fn framedForTest(cs_hex: []const u8, block_hex: []const u8) ![]u8 {
    const cs_len = cs_hex.len / 2;
    const out = try testing.allocator.alloc(u8, 32 + cs_len + block_hex.len / 2);
    @memset(out[0..32], 0);
    std.mem.writeInt(u64, out[24..32], cs_len, .big);
    _ = try std.fmt.hexToBytes(out[32..][0..cs_len], cs_hex);
    _ = try std.fmt.hexToBytes(out[32 + cs_len ..], block_hex);
    return out;
}

test "negative: truncation at every length and a trailing byte are rejected" {
    const input = try framedForTest(vectors.apply_adjacent_cs, vectors.apply_adjacent_block);
    defer testing.allocator.free(input);
    for (0..input.len) |n| {
        try testing.expectError(error.Invalid, run(testing.allocator, input[0..n], false));
        try testing.expectError(error.Invalid, run(testing.allocator, input[0..n], true));
    }
    const longer = try testing.allocator.alloc(u8, input.len + 1);
    defer testing.allocator.free(longer);
    @memcpy(longer[0..input.len], input);
    longer[input.len] = 0;
    try testing.expectError(error.Invalid, run(testing.allocator, longer, false));
}

test "negative: tampered signature, validator set, flag and consensus state are rejected" {
    const input = try framedForTest(vectors.apply_adjacent_cs, vectors.apply_adjacent_block);
    defer testing.allocator.free(input);
    const ok = try run(testing.allocator, input, true);
    testing.allocator.free(ok);
    const block_start = 32 + std.mem.readInt(u64, input[24..32], .big);
    const sig_at = std.mem.indexOfPos(u8, input, block_start, &.{ 0x22, 0x40, 0x80, 0x71, 0x30, 0x27 }).? + 2;
    const flag_at = std.mem.indexOfPos(u8, input, block_start, &.{ 0x08, 0x02, 0x12, 0x14, 0x05, 0x0c }).? + 1;
    const bls_at = std.mem.indexOfPos(u8, input, block_start, &.{ 0xa0, 0x80, 0x55, 0x21, 0xb5, 0xb7 }).?;
    const cases = [_]struct { at: usize, xor: u8 }{
        .{ .at = sig_at, .xor = 0x01 }, // R of signature 0
        .{ .at = sig_at + 40, .xor = 0x01 }, // S of signature 0
        .{ .at = flag_at, .xor = 0x01 }, // commit -> nil vote: 2/3 power is not +2/3
        .{ .at = bls_at, .xor = 0x01 }, // validator set no longer matches header hash
        .{ .at = 32 + 39, .xor = 0x03 }, // consensus height 1 -> 2: not below block height
        .{ .at = 32 + 40, .xor = 0x01 }, // next validator set hash mismatch
        .{ .at = 32, .xor = 0x01 }, // chain ID mismatch
    };
    for (cases) |c| {
        input[c.at] ^= c.xor;
        defer input[c.at] ^= c.xor;
        try testing.expectError(error.Invalid, run(testing.allocator, input, false));
    }
}

test "negative: non-adjacent block with no trusted voting power is rejected" {
    const input = try framedForTest(vectors.apply_skipping_cs, vectors.apply_skipping_block);
    defer testing.allocator.free(input);
    const ok = try run(testing.allocator, input, true);
    testing.allocator.free(ok);
    const n = (std.mem.readInt(u64, input[24..32], .big) - consensus_state.header_len) / consensus_state.validator_len;
    for (0..n) |i| {
        const at = 32 + consensus_state.header_len + i * consensus_state.validator_len + 32;
        std.mem.writeInt(u64, input[at..][0..8], 0, .big);
    }
    try testing.expectError(error.Invalid, run(testing.allocator, input, false));
}

test "robustness: every single-byte inversion returns a result or error.Invalid" {
    const input = try framedForTest(vectors.apply_adjacent_cs, vectors.apply_adjacent_block);
    defer testing.allocator.free(input);
    for (0..input.len) |i| {
        input[i] ^= 0xff;
        defer input[i] ^= 0xff;
        if (run(testing.allocator, input, true)) |out| {
            testing.allocator.free(out);
        } else |err| {
            try testing.expectEqual(error.Invalid, err);
        }
    }
}
