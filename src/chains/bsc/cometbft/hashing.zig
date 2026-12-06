//! CometBFT hashing and sign-bytes encoders (greenfield-cometbft v1.3.2):
//! RFC-6962 merkle (`crypto/merkle`), `Header.Hash`, `ValidatorSet.Hash` over
//! proto `SimpleValidator`, and `VoteSignBytes` (length-delimited proto
//! `CanonicalVote`). Encoders reproduce gogoproto `Marshal` byte for byte.

const std = @import("std");
const messages = @import("messages.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

/// A SHA-256 digest.
pub const Hash = [32]u8;

/// Fields of proto `SimpleValidator` for an ed25519 validator.
pub const SimpleValidator = struct {
    pub_key: *const [32]u8,
    voting_power: i64,
    bls_key: []const u8,
    relayer_address: []const u8,
};

/// Append-only encoder over a fixed buffer sized by the caller's bound.
const Buf = struct {
    data: [256]u8 = undefined,
    len: usize = 0,

    /// Callers bound every field so the buffer never fills; the clamp keeps a broken
    /// bound from writing out of range in unchecked build modes.
    fn byte(b: *Buf, v: u8) void {
        if (b.len >= b.data.len) return;
        b.data[b.len] = v;
        b.len += 1;
    }

    fn put(b: *Buf, s: []const u8) void {
        const n = @min(s.len, b.data.len - b.len);
        @memcpy(b.data[b.len..][0..n], s[0..n]);
        b.len += n;
    }

    fn varint(b: *Buf, value: u64) void {
        var v = value;
        while (v >= 0x80) : (v >>= 7) b.byte(@as(u8, @truncate(v)) | 0x80);
        b.byte(@truncate(v));
    }

    /// Length-delimited field; omitted when empty (proto3 bytes/string).
    fn bytesField(b: *Buf, tag: u8, s: []const u8) void {
        if (s.len == 0) return;
        b.byte(tag);
        b.varint(s.len);
        b.put(s);
    }

    /// Varint field; omitted when zero.
    fn varintField(b: *Buf, tag: u8, v: u64) void {
        if (v == 0) return;
        b.byte(tag);
        b.varint(v);
    }

    /// Embedded message field; always emitted (non-nullable or set pointer).
    fn messageField(b: *Buf, tag: u8, inner: *const Buf) void {
        b.byte(tag);
        b.varint(inner.len);
        b.put(inner.data[0..inner.len]);
    }

    fn slice(b: *const Buf) []const u8 {
        return b.data[0..b.len];
    }
};

fn varintInto(h: *Sha256, value: u64) void {
    var b: Buf = .{};
    b.varint(value);
    h.update(b.slice());
}

/// Leaf hash: SHA-256(0x00 || leaf).
pub fn leafHash(leaf: []const u8) Hash {
    var h = Sha256.init(.{});
    h.update(&.{0x00});
    h.update(leaf);
    return h.finalResult();
}

fn innerHash(left: *const Hash, right: *const Hash) Hash {
    var h = Sha256.init(.{});
    h.update(&.{0x01});
    h.update(left);
    h.update(right);
    return h.finalResult();
}

/// Largest power of two strictly less than `n` (`getSplitPoint`, n >= 2).
fn splitPoint(n: usize) usize {
    var k: usize = 1;
    while (k * 2 < n) k *= 2;
    return k;
}

/// `merkle.HashFromByteSlices` given precomputed leaf hashes (non-empty).
pub fn merkleRoot(leaves: []const Hash) Hash {
    if (leaves.len == 1) return leaves[0];
    const k = splitPoint(leaves.len);
    const left = merkleRoot(leaves[0..k]);
    const right = merkleRoot(leaves[k..]);
    return innerHash(&left, &right);
}

/// Leaf hash of `cdcEncode(bytes)`: proto `BytesValue`/`StringValue`, nil when empty.
fn cdcBytesLeaf(value: []const u8) Hash {
    var h = Sha256.init(.{});
    h.update(&.{0x00});
    if (value.len > 0) {
        h.update(&.{0x0a});
        varintInto(&h, value.len);
        h.update(value);
    }
    return h.finalResult();
}

/// gogoproto `Timestamp` encoding of a validated time (`StdTimeMarshal`).
fn encodeTime(b: *Buf, t: messages.Time) void {
    b.varintField(0x08, @bitCast(t.seconds));
    b.varintField(0x10, @bitCast(@as(i64, t.nanos)));
}

/// gogoproto `BlockID` (or `CanonicalBlockID`, same wire layout) encoding.
fn encodeBlockId(b: *Buf, id: messages.BlockId) void {
    b.bytesField(0x0a, id.hash);
    var parts: Buf = .{};
    parts.varintField(0x08, id.parts.total);
    parts.bytesField(0x12, id.parts.hash);
    b.messageField(0x12, &parts);
}

/// `Header.Hash`. Caller guarantees `validators_hash` is non-empty and every
/// fixed-size field was validated (hashes <= 32 bytes, chain ID <= 50 bytes).
pub fn headerHash(h: *const messages.Header) Hash {
    var leaves: [15]Hash = undefined;
    var version: Buf = .{};
    version.varintField(0x08, h.version.block);
    version.varintField(0x10, h.version.app);
    leaves[0] = leafHash(version.slice());
    leaves[1] = cdcBytesLeaf(h.chain_id);
    var height: Buf = .{};
    height.varintField(0x08, @bitCast(h.height));
    leaves[2] = leafHash(height.slice());
    var time: Buf = .{};
    encodeTime(&time, h.time);
    leaves[3] = leafHash(time.slice());
    var block_id: Buf = .{};
    encodeBlockId(&block_id, h.last_block_id);
    leaves[4] = leafHash(block_id.slice());
    leaves[5] = cdcBytesLeaf(h.last_commit_hash);
    leaves[6] = cdcBytesLeaf(h.data_hash);
    leaves[7] = cdcBytesLeaf(h.validators_hash);
    leaves[8] = cdcBytesLeaf(h.next_validators_hash);
    leaves[9] = cdcBytesLeaf(h.consensus_hash);
    leaves[10] = cdcBytesLeaf(h.app_hash);
    leaves[11] = cdcBytesLeaf(h.last_results_hash);
    leaves[12] = cdcBytesLeaf(h.evidence_hash);
    leaves[13] = cdcBytesLeaf(h.proposer_address);
    leaves[14] = cdcBytesLeaf(h.randao_mix);
    return merkleRoot(&leaves);
}

/// Leaf hash of `Validator.Bytes()` (proto `SimpleValidator`, ed25519 key).
/// Caller guarantees `bls_key` <= 48 bytes and `relayer_address` <= 20 bytes.
pub fn validatorLeaf(v: SimpleValidator) Hash {
    var b: Buf = .{};
    var key: Buf = .{};
    key.byte(0x0a);
    key.varint(32);
    key.put(v.pub_key);
    b.messageField(0x0a, &key);
    b.varintField(0x10, @bitCast(v.voting_power));
    b.bytesField(0x1a, v.bls_key);
    b.bytesField(0x22, v.relayer_address);
    return leafHash(b.slice());
}

/// Upper bound on validators hashed by this precompile (consensus state limit).
pub const max_validators = 99;

/// `ValidatorSet.Hash` from per-validator leaf hashes (1..99 validators).
pub fn validatorSetHash(leaves: []const Hash) Hash {
    return merkleRoot(leaves);
}

/// `VoteSignBytes` for a precommit in `commit` signed with `timestamp`.
/// Caller guarantees `block_id` is non-zero and validated and `chain_id` <= 50 bytes.
pub fn voteSignBytes(
    out: *[256]u8,
    chain_id: []const u8,
    height: i64,
    round: i32,
    block_id: messages.BlockId,
    timestamp: messages.Time,
) []const u8 {
    var vote: Buf = .{};
    vote.varintField(0x08, 2);
    if (height != 0) {
        vote.byte(0x11);
        var le: [8]u8 = undefined;
        std.mem.writeInt(i64, &le, height, .little);
        vote.put(&le);
    }
    if (round != 0) {
        vote.byte(0x19);
        var le: [8]u8 = undefined;
        std.mem.writeInt(i64, &le, round, .little);
        vote.put(&le);
    }
    var id: Buf = .{};
    encodeBlockId(&id, block_id);
    vote.messageField(0x22, &id);
    var time: Buf = .{};
    encodeTime(&time, timestamp);
    vote.messageField(0x2a, &time);
    vote.bytesField(0x32, chain_id);
    var framed: Buf = .{};
    framed.varint(vote.len);
    framed.put(vote.slice());
    @memcpy(out[0..framed.len], framed.slice());
    return out[0..framed.len];
}

const testing = std.testing;

test "merkle root matches RFC-6962 split for 1, 2 and 3 leaves" {
    const a = leafHash("a");
    const b = leafHash("b");
    const c = leafHash("c");
    try testing.expectEqualSlices(u8, &a, &merkleRoot(&.{a}));
    const ab = innerHash(&a, &b);
    try testing.expectEqualSlices(u8, &ab, &merkleRoot(&.{ a, b }));
    const abc = innerHash(&ab, &c);
    try testing.expectEqualSlices(u8, &abc, &merkleRoot(&.{ a, b, c }));
    try testing.expectEqual(@as(usize, 4), splitPoint(5));
    try testing.expectEqual(@as(usize, 4), splitPoint(8));
    try testing.expectEqual(@as(usize, 1), splitPoint(2));
}

test "voteSignBytes encodes length-delimited CanonicalVote" {
    var out: [256]u8 = undefined;
    const hash: [32]u8 = @splat(0xaa);
    const parts: [32]u8 = @splat(0xbb);
    const id = messages.BlockId{ .hash = &hash, .parts = .{ .total = 1, .hash = &parts } };
    const bytes = voteSignBytes(&out, "c", 2, 0, id, .{ .seconds = 1, .nanos = 0 });
    var expected: [256]u8 = undefined;
    var n: usize = 0;
    const head = [_]u8{ 0x08, 0x02, 0x11, 2, 0, 0, 0, 0, 0, 0, 0, 0x22, 0x48, 0x0a, 0x20 };
    @memcpy(expected[1..][0..head.len], &head);
    n = 1 + head.len;
    @memcpy(expected[n..][0..32], &hash);
    n += 32;
    @memcpy(expected[n..][0..6], &[_]u8{ 0x12, 0x24, 0x08, 0x01, 0x12, 0x20 });
    n += 6;
    @memcpy(expected[n..][0..32], &parts);
    n += 32;
    @memcpy(expected[n..][0..7], &[_]u8{ 0x2a, 0x02, 0x08, 0x01, 0x32, 0x01, 'c' });
    n += 7;
    expected[0] = @intCast(n - 1);
    try testing.expectEqualSlices(u8, expected[0..n], bytes);
}

test "validatorLeaf omits zero voting power and empty bridge keys" {
    const pk: [32]u8 = @splat(7);
    const bare = validatorLeaf(.{ .pub_key = &pk, .voting_power = 0, .bls_key = "", .relayer_address = "" });
    var enc: [36]u8 = undefined;
    @memcpy(enc[0..4], &[_]u8{ 0x0a, 0x22, 0x0a, 0x20 });
    @memcpy(enc[4..36], &pk);
    try testing.expectEqualSlices(u8, &leafHash(&enc), &bare);
}
