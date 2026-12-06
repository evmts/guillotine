//! Tendermint v0.31 hashing and sign bytes: `merkle.SimpleHashFromByteSlices`,
//! `Header.Hash`, `ValidatorSet.Hash` and `Vote.SignBytes` (amino `CanonicalVote`).

const std = @import("std");
const amino = @import("amino.zig");
const pubkey = @import("pubkey.zig");
const types = @import("types.zig");

const Error = amino.Error;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Encoder = amino.Encoder;

/// A 32-byte tmhash digest.
pub const Digest = [32]u8;

/// `leafHash(item) = SHA256(0x00 || item)`.
pub fn leafHash(item: []const u8) Digest {
    var h = Sha256.init(.{});
    h.update(&.{0x00});
    h.update(item);
    return h.finalResult();
}

fn innerHash(left: Digest, right: Digest) Digest {
    var h = Sha256.init(.{});
    h.update(&.{0x01});
    h.update(&left);
    h.update(&right);
    return h.finalResult();
}

/// `getSplitPoint`: the largest power of two strictly below `len` (len >= 2).
fn splitPoint(len: usize) usize {
    const bits: u6 = @intCast(63 - @clz(@as(u64, len)));
    const k = @as(usize, 1) << bits;
    return if (k == len) k >> 1 else k;
}

/// `SimpleHashFromByteSlices` over already leaf-hashed items; `null` for zero items.
pub fn simpleHash(leaves: []const Digest) ?Digest {
    if (leaves.len == 0) return null;
    if (leaves.len == 1) return leaves[0];
    const k = splitPoint(leaves.len);
    const left = simpleHash(leaves[0..k]) orelse return null;
    const right = simpleHash(leaves[k..]) orelse return null;
    return innerHash(left, right);
}

fn encodeBlockId(gpa: std.mem.Allocator, id: types.BlockId) Error![]const u8 {
    var parts = Encoder{ .gpa = gpa };
    try parts.fieldUvarint(1, @bitCast(id.parts.total));
    try parts.fieldBytes(2, id.parts.hash);
    var enc = Encoder{ .gpa = gpa };
    try enc.fieldBytes(1, id.hash);
    try enc.fieldStruct(2, parts.list.items);
    return enc.list.items;
}

fn uvarintLeaf(v: i64) Digest {
    var buf: [10]u8 = undefined;
    var x: u64 = @bitCast(v);
    var i: usize = 0;
    while (x >= 0x80) : (x >>= 7) {
        buf[i] = @as(u8, @truncate(x)) | 0x80;
        i += 1;
    }
    buf[i] = @truncate(x);
    return leafHash(buf[0 .. i + 1]);
}

fn bytesLeaf(gpa: std.mem.Allocator, b: []const u8) Error!Digest {
    if (b.len == 0) return leafHash(&.{});
    var enc = Encoder{ .gpa = gpa };
    try enc.putBytes(b);
    return leafHash(enc.list.items);
}

/// `Header.Hash()`: `null` when `ValidatorsHash` is empty.
pub fn headerHash(gpa: std.mem.Allocator, h: types.Header) Error!?Digest {
    if (h.validators_hash.len == 0) return null;
    var leaves: [16]Digest = undefined;
    var version = Encoder{ .gpa = gpa };
    try version.fieldUvarint(1, h.version.block);
    try version.fieldUvarint(2, h.version.app);
    leaves[0] = leafHash(version.list.items);
    leaves[1] = try bytesLeaf(gpa, h.chain_id);
    leaves[2] = uvarintLeaf(h.height);
    var time = Encoder{ .gpa = gpa };
    try time.timeBody(h.time);
    leaves[3] = leafHash(time.list.items);
    leaves[4] = uvarintLeaf(h.num_txs);
    leaves[5] = uvarintLeaf(h.total_txs);
    leaves[6] = leafHash(try encodeBlockId(gpa, h.last_block_id));
    const hashes = [_][]const u8{
        h.last_commit_hash,     h.data_hash,      h.validators_hash,
        h.next_validators_hash, h.consensus_hash, h.app_hash,
        h.last_results_hash,    h.evidence_hash,  h.proposer_address,
    };
    for (hashes, 7..) |b, i| leaves[i] = try bytesLeaf(gpa, b);
    return simpleHash(&leaves);
}

/// `Validator.Bytes()`: amino of `struct{PubKey crypto.PubKey; VotingPower int64}`.
fn validatorBytes(gpa: std.mem.Allocator, v: types.Validator) Error![]const u8 {
    var enc = Encoder{ .gpa = gpa };
    if (v.pub_key) |key| {
        var inner = Encoder{ .gpa = gpa };
        try pubkey.encodeBare(&inner, key);
        try enc.putKey(1, amino.typ_bytes);
        try enc.putBytes(inner.list.items);
    }
    try enc.fieldUvarint(2, @bitCast(v.voting_power));
    return enc.list.items;
}

/// `ValidatorSet.Hash()`: `null` for an empty set; a nil validator panics in Go.
pub fn validatorSetHash(gpa: std.mem.Allocator, validators: []const ?types.Validator) Error!?Digest {
    if (validators.len == 0) return null;
    const leaves = try gpa.alloc(Digest, validators.len);
    for (validators, leaves) |maybe, *leaf| {
        const v = maybe orelse return error.Invalid;
        leaf.* = leafHash(try validatorBytes(gpa, v));
    }
    return simpleHash(leaves);
}

/// `Commit.VoteSignBytes(chainID, idx)`: length-prefixed amino `CanonicalVote` with
/// `Type = PrecommitType` and the commit's memoized height and round.
pub fn voteSignBytes(
    gpa: std.mem.Allocator,
    chain_id: []const u8,
    height: i64,
    round: i64,
    vote: types.Vote,
) Error![]const u8 {
    var parts = Encoder{ .gpa = gpa };
    try parts.fieldBytes(1, vote.block_id.parts.hash);
    try parts.fieldUvarint(2, @bitCast(vote.block_id.parts.total));
    var id = Encoder{ .gpa = gpa };
    try id.fieldBytes(1, vote.block_id.hash);
    try id.fieldStruct(2, parts.list.items);
    var time = Encoder{ .gpa = gpa };
    try time.timeBody(vote.timestamp);
    var body = Encoder{ .gpa = gpa };
    try body.fieldUvarint(1, 0x02);
    try body.fieldFixed64(2, height);
    try body.fieldFixed64(3, round);
    try body.fieldStruct(4, id.list.items);
    try body.fieldStruct(5, time.list.items);
    try body.fieldBytes(6, chain_id);
    var out = Encoder{ .gpa = gpa };
    try out.putBytes(body.list.items);
    return out.list.items;
}

test "simpleHash matches the Tendermint split rule" {
    const a = leafHash("a");
    const b = leafHash("b");
    const c = leafHash("c");
    try std.testing.expect(simpleHash(&.{}) == null);
    try std.testing.expectEqual(a, simpleHash(&.{a}).?);
    try std.testing.expectEqual(innerHash(innerHash(a, b), c), simpleHash(&.{ a, b, c }).?);
    try std.testing.expectEqual(@as(usize, 4), splitPoint(5));
    try std.testing.expectEqual(@as(usize, 2), splitPoint(4));
    try std.testing.expectEqual(@as(usize, 1), splitPoint(2));
}

test "voteSignBytes encodes CanonicalVote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const vote = types.Vote{
        .block_id = .{ .hash = &.{0xaa}, .parts = .{ .total = 1, .hash = &.{0xbb} } },
        .timestamp = .{ .sec = 1, .nsec = 2 },
    };
    const got = try voteSignBytes(arena.allocator(), "c", 3, 0, vote);
    const want = [_]u8{
        0x20, 0x08, 0x02, 0x11, 3,    0,    0,    0,    0,    0,    0,    0,
        0x22, 0x0a, 0x0a, 0x01, 0xaa, 0x12, 0x05, 0x0a, 0x01, 0xbb, 0x10, 0x01,
        0x2a, 0x04, 0x08, 0x01, 0x10, 0x02, 0x32, 0x01, 'c',
    };
    try std.testing.expectEqualSlices(u8, &want, got);
}

test "validatorSetHash encodes ed25519 keys and rejects nil validators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const v = types.Validator{ .pub_key = .{ .ed25519 = @as([32]u8, @splat(1)) }, .voting_power = 10 };
    const bytes = try validatorBytes(gpa, v);
    const want = [_]u8{ 0x0a, 0x25, 0x16, 0x24, 0xde, 0x64, 0x20 } ++ @as([32]u8, @splat(1)) ++ [_]u8{ 0x10, 0x0a };
    try std.testing.expectEqualSlices(u8, &want, bytes);
    try std.testing.expectEqual(leafHash(&want), (try validatorSetHash(gpa, &.{v})).?);
    try std.testing.expectError(error.Invalid, validatorSetHash(gpa, &.{ v, null }));
    try std.testing.expect((try validatorSetHash(gpa, &.{})) == null);
}
