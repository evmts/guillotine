//! CometBFT `tendermint.types.LightBlock` protobuf decoding with gogoproto
//! semantics: repeated messages append, singular messages merge into the
//! existing value, scalars and bytes are last-wins, `stdtime` timestamps are
//! replaced and validated by `TimestampFromProto`, and every bytes field is a
//! zero-copy view into the input.

const std = @import("std");
const proto = @import("proto.zig");

const Reader = proto.Reader;

/// Decoding failure or arena exhaustion.
pub const Error = proto.Error || std.mem.Allocator.Error;

/// Longest validator or signature list kept while decoding. Upstream always
/// rejects a light block with more (`EncodeConsensusState` caps the new set at 99
/// validators and `VerifyCommitLight` requires one signature per validator), so
/// failing early only bounds arena memory and never changes the outcome.
pub const max_list_len: usize = 99;

/// Unix seconds of Go's zero `time.Time` (0001-01-01T00:00:00Z).
pub const zero_time_seconds: i64 = -62135596800;
/// First Unix second rejected by gogoproto (10000-01-01T00:00:00Z).
pub const max_time_seconds: i64 = 253402300800;

/// A `time.Time` decoded from a `google.protobuf.Timestamp`.
pub const Time = struct {
    seconds: i64 = zero_time_seconds,
    nanos: i32 = 0,

    /// Go `time.Time.IsZero`.
    pub fn isZero(t: Time) bool {
        return t.seconds == zero_time_seconds and t.nanos == 0;
    }
};

/// `tendermint.types.PartSetHeader`.
pub const PartSetHeader = struct {
    total: u32 = 0,
    hash: []const u8 = "",
};

/// `tendermint.types.BlockID`.
pub const BlockId = struct {
    hash: []const u8 = "",
    parts: PartSetHeader = .{},

    /// Go `BlockID.IsZero`.
    pub fn isZero(b: BlockId) bool {
        return b.hash.len == 0 and b.parts.total == 0 and b.parts.hash.len == 0;
    }
};

/// `tendermint.version.Consensus`.
pub const Version = struct {
    block: u64 = 0,
    app: u64 = 0,
};

/// `tendermint.types.Header` (greenfield fork with `randao_mix`).
pub const Header = struct {
    version: Version = .{},
    chain_id: []const u8 = "",
    height: i64 = 0,
    time: Time = .{},
    last_block_id: BlockId = .{},
    last_commit_hash: []const u8 = "",
    data_hash: []const u8 = "",
    validators_hash: []const u8 = "",
    next_validators_hash: []const u8 = "",
    consensus_hash: []const u8 = "",
    app_hash: []const u8 = "",
    last_results_hash: []const u8 = "",
    evidence_hash: []const u8 = "",
    proposer_address: []const u8 = "",
    randao_mix: []const u8 = "",
};

/// `tendermint.types.CommitSig`; `flag` is the Go `types.BlockIDFlag` byte.
pub const CommitSig = struct {
    flag: u8 = 0,
    validator_address: []const u8 = "",
    timestamp: Time = .{},
    signature: []const u8 = "",
};

/// `tendermint.types.Commit`.
pub const Commit = struct {
    height: i64 = 0,
    round: i32 = 0,
    block_id: BlockId = .{},
    signatures: std.ArrayList(CommitSig) = .empty,
};

/// `tendermint.types.SignedHeader`.
pub const SignedHeader = struct {
    header: ?Header = null,
    commit: ?Commit = null,
};

/// Which `tendermint.crypto.PublicKey` oneof member is set.
pub const KeyKind = enum { none, ed25519, secp256k1 };

/// `tendermint.crypto.PublicKey`.
pub const PublicKey = struct {
    kind: KeyKind = .none,
    bytes: []const u8 = "",
};

/// `tendermint.types.Validator` (greenfield fork with BLS key and relayer).
pub const Validator = struct {
    address: []const u8 = "",
    pub_key: PublicKey = .{},
    voting_power: i64 = 0,
    proposer_priority: i64 = 0,
    bls_key: []const u8 = "",
    relayer_address: []const u8 = "",
};

/// `tendermint.types.ValidatorSet`.
pub const ValidatorSet = struct {
    validators: std.ArrayList(Validator) = .empty,
    proposer: ?Validator = null,
    total_voting_power: i64 = 0,
};

/// `tendermint.types.LightBlock`.
pub const LightBlock = struct {
    signed_header: ?SignedHeader = null,
    validator_set: ?ValidatorSet = null,
};

fn low32(v: u64) i32 {
    return @bitCast(@as(u32, @truncate(v)));
}

/// Decode a `stdtime` timestamp exactly like gogoproto `StdTimeUnmarshal`.
pub fn decodeTime(data: []const u8) proto.Error!Time {
    var seconds: i64 = 0;
    var nanos: i32 = 0;
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => seconds = @bitCast(try r.fieldVarint(k)),
            2 => nanos = low32(try r.fieldVarint(k)),
            else => try r.skip(k),
        }
    }
    if (seconds < zero_time_seconds or seconds >= max_time_seconds) return error.Malformed;
    if (nanos < 0 or nanos >= 1_000_000_000) return error.Malformed;
    return .{ .seconds = seconds, .nanos = nanos };
}

fn decodeVersion(data: []const u8, v: *Version) proto.Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => v.block = try r.fieldVarint(k),
            2 => v.app = try r.fieldVarint(k),
            else => try r.skip(k),
        }
    }
}

fn decodePartSetHeader(data: []const u8, p: *PartSetHeader) proto.Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => p.total = @truncate(try r.fieldVarint(k)),
            2 => p.hash = try r.fieldBytes(k),
            else => try r.skip(k),
        }
    }
}

/// Merge a `BlockID` message into `b`.
pub fn decodeBlockId(data: []const u8, b: *BlockId) proto.Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => b.hash = try r.fieldBytes(k),
            2 => try decodePartSetHeader(try r.fieldBytes(k), &b.parts),
            else => try r.skip(k),
        }
    }
}

/// Merge a `Header` message into `h`.
pub fn decodeHeader(data: []const u8, h: *Header) proto.Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => try decodeVersion(try r.fieldBytes(k), &h.version),
            2 => h.chain_id = try r.fieldBytes(k),
            3 => h.height = @bitCast(try r.fieldVarint(k)),
            4 => h.time = try decodeTime(try r.fieldBytes(k)),
            5 => try decodeBlockId(try r.fieldBytes(k), &h.last_block_id),
            6 => h.last_commit_hash = try r.fieldBytes(k),
            7 => h.data_hash = try r.fieldBytes(k),
            8 => h.validators_hash = try r.fieldBytes(k),
            9 => h.next_validators_hash = try r.fieldBytes(k),
            10 => h.consensus_hash = try r.fieldBytes(k),
            11 => h.app_hash = try r.fieldBytes(k),
            12 => h.last_results_hash = try r.fieldBytes(k),
            13 => h.evidence_hash = try r.fieldBytes(k),
            14 => h.proposer_address = try r.fieldBytes(k),
            15 => h.randao_mix = try r.fieldBytes(k),
            else => try r.skip(k),
        }
    }
}

fn decodeCommitSig(data: []const u8, s: *CommitSig) proto.Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => s.flag = @truncate(try r.fieldVarint(k)),
            2 => s.validator_address = try r.fieldBytes(k),
            3 => s.timestamp = try decodeTime(try r.fieldBytes(k)),
            4 => s.signature = try r.fieldBytes(k),
            else => try r.skip(k),
        }
    }
}

fn decodeCommit(arena: std.mem.Allocator, data: []const u8, c: *Commit) Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => c.height = @bitCast(try r.fieldVarint(k)),
            2 => c.round = low32(try r.fieldVarint(k)),
            3 => try decodeBlockId(try r.fieldBytes(k), &c.block_id),
            4 => {
                const payload = try r.fieldBytes(k);
                if (c.signatures.items.len >= max_list_len) return error.Malformed;
                try c.signatures.append(arena, .{});
                try decodeCommitSig(payload, &c.signatures.items[c.signatures.items.len - 1]);
            },
            else => try r.skip(k),
        }
    }
}

fn decodePublicKey(data: []const u8, p: *PublicKey) proto.Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => p.* = .{ .kind = .ed25519, .bytes = try r.fieldBytes(k) },
            2 => p.* = .{ .kind = .secp256k1, .bytes = try r.fieldBytes(k) },
            else => try r.skip(k),
        }
    }
}

fn decodeValidator(data: []const u8, v: *Validator) proto.Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => v.address = try r.fieldBytes(k),
            2 => try decodePublicKey(try r.fieldBytes(k), &v.pub_key),
            3 => v.voting_power = @bitCast(try r.fieldVarint(k)),
            4 => v.proposer_priority = @bitCast(try r.fieldVarint(k)),
            5 => v.bls_key = try r.fieldBytes(k),
            6 => v.relayer_address = try r.fieldBytes(k),
            else => try r.skip(k),
        }
    }
}

fn decodeValidatorSet(arena: std.mem.Allocator, data: []const u8, s: *ValidatorSet) Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => {
                const payload = try r.fieldBytes(k);
                if (s.validators.items.len >= max_list_len) return error.Malformed;
                try s.validators.append(arena, .{});
                try decodeValidator(payload, &s.validators.items[s.validators.items.len - 1]);
            },
            2 => {
                const payload = try r.fieldBytes(k);
                if (s.proposer == null) s.proposer = .{};
                try decodeValidator(payload, &s.proposer.?);
            },
            3 => s.total_voting_power = @bitCast(try r.fieldVarint(k)),
            else => try r.skip(k),
        }
    }
}

fn decodeSignedHeader(arena: std.mem.Allocator, data: []const u8, s: *SignedHeader) Error!void {
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => {
                const payload = try r.fieldBytes(k);
                if (s.header == null) s.header = .{};
                try decodeHeader(payload, &s.header.?);
            },
            2 => {
                const payload = try r.fieldBytes(k);
                if (s.commit == null) s.commit = .{};
                try decodeCommit(arena, payload, &s.commit.?);
            },
            else => try r.skip(k),
        }
    }
}

/// Decode a `LightBlock` (gogoproto `LightBlock.Unmarshal` on a fresh value).
/// Lists are allocated in `arena`; bytes fields borrow `data`.
pub fn decodeLightBlock(arena: std.mem.Allocator, data: []const u8) Error!LightBlock {
    var lb: LightBlock = .{};
    var r = Reader{ .buf = data };
    while (!r.done()) {
        const k = try r.key();
        switch (k.field) {
            1 => {
                const payload = try r.fieldBytes(k);
                if (lb.signed_header == null) lb.signed_header = .{};
                try decodeSignedHeader(arena, payload, &lb.signed_header.?);
            },
            2 => {
                const payload = try r.fieldBytes(k);
                if (lb.validator_set == null) lb.validator_set = .{};
                try decodeValidatorSet(arena, payload, &lb.validator_set.?);
            },
            else => try r.skip(k),
        }
    }
    return lb;
}

const testing = std.testing;

test "decodeTime validates range like gogoproto TimestampFromProto" {
    const epoch = try decodeTime(&.{});
    try testing.expectEqual(@as(i64, 0), epoch.seconds);
    try testing.expect(!epoch.isZero());

    // seconds = -62135596800 (Go zero time) is valid and IsZero.
    const zero = try decodeTime(&.{ 0x08, 0x80, 0x92, 0xb8, 0xc3, 0x98, 0xfe, 0xff, 0xff, 0xff, 0x01 });
    try testing.expect(zero.isZero());

    // one second earlier is rejected.
    const before_zero = [_]u8{ 0x08, 0xff, 0x91, 0xb8, 0xc3, 0x98, 0xfe, 0xff, 0xff, 0xff, 0x01 };
    try testing.expectError(error.Malformed, decodeTime(&before_zero));
    // nanos = 1e9 is rejected, nanos = -1 (int32 truncation) is rejected.
    try testing.expectError(error.Malformed, decodeTime(&.{ 0x10, 0x80, 0x94, 0xeb, 0xdc, 0x03 }));
    try testing.expectError(error.Malformed, decodeTime(&.{ 0x10, 0xff, 0xff, 0xff, 0xff, 0x0f }));
    // nanos high bits beyond int32 are dropped: 2^32 + 5 decodes as 5.
    const wrapped = try decodeTime(&.{ 0x10, 0x85, 0x80, 0x80, 0x80, 0x10 });
    try testing.expectEqual(@as(i32, 5), wrapped.nanos);
}

test "decodeLightBlock merges repeated singular messages and appends repeated ones" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // validator_set{validators[{voting_power:1}]}, then validator_set{validators[{}], proposer{vp:7}},
    // then signed_header{header{height:3}}, then signed_header{header{chain_id:"a"}}.
    const data = [_]u8{
        0x12, 0x04, 0x0a, 0x02, 0x18, 0x01,
        0x12, 0x06, 0x0a, 0x00, 0x12, 0x02,
        0x18, 0x07, 0x0a, 0x04, 0x0a, 0x02,
        0x18, 0x03, 0x0a, 0x05, 0x0a, 0x03,
        0x12, 0x01, 'a',
    };
    const lb = try decodeLightBlock(arena, &data);
    const set = lb.validator_set.?;
    try testing.expectEqual(@as(usize, 2), set.validators.items.len);
    try testing.expectEqual(@as(i64, 1), set.validators.items[0].voting_power);
    try testing.expectEqual(@as(i64, 7), set.proposer.?.voting_power);
    const header = lb.signed_header.?.header.?;
    try testing.expectEqual(@as(i64, 3), header.height);
    try testing.expectEqualStrings("a", header.chain_id);
    try testing.expect(lb.signed_header.?.commit == null);
}

test "decodeLightBlock public key oneof is last-wins and flag keeps the low byte" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // validator_set{proposer{pub_key{ed25519:"x"}, pub_key{secp256k1:"yz"}}}
    const keys = [_]u8{
        0x12, 0x0d, 0x12, 0x0b,
        0x12, 0x03, 0x0a, 0x01,
        'x',  0x12, 0x04, 0x12,
        0x02, 'y',  'z',
    };
    const lb = try decodeLightBlock(arena, &keys);
    const proposer = lb.validator_set.?.proposer.?;
    try testing.expectEqual(KeyKind.secp256k1, proposer.pub_key.kind);
    try testing.expectEqualStrings("yz", proposer.pub_key.bytes);

    // signed_header{commit{signatures[{block_id_flag: 0x102}]}} -> flag byte 2.
    const flags = [_]u8{ 0x0a, 0x07, 0x12, 0x05, 0x22, 0x03, 0x08, 0x82, 0x02 };
    const lb2 = try decodeLightBlock(arena, &flags);
    try testing.expectEqual(@as(u8, 2), lb2.signed_header.?.commit.?.signatures.items[0].flag);
}

test "decodeLightBlock caps validator and signature lists at 99 entries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // validator_set { 100 x validators {} }: tag, 2-byte length, 100 empty entries.
    var data: [3 + 100 * 2]u8 = undefined;
    data[0] = 0x12;
    data[1] = 0xc8;
    data[2] = 0x01;
    for (0..100) |i| {
        data[3 + 2 * i] = 0x0a;
        data[4 + 2 * i] = 0x00;
    }
    try testing.expectError(error.Malformed, decodeLightBlock(arena, &data));
    data[1] = 0xc6;
    const ok = try decodeLightBlock(arena, data[0 .. data.len - 2]);
    try testing.expectEqual(@as(usize, 99), ok.validator_set.?.validators.items.len);
}

test "decodeLightBlock rejects wrong wire types and truncated nested messages" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.Malformed, decodeLightBlock(arena, &.{ 0x08, 0x01 }));
    try testing.expectError(error.Malformed, decodeLightBlock(arena, &.{ 0x12, 0x02, 0x1a, 0x00 }));
    try testing.expectError(error.Malformed, decodeLightBlock(arena, &.{ 0x12, 0x03, 0x0a, 0x00 }));
    try testing.expectError(error.Malformed, decodeLightBlock(arena, &.{ 0x12, 0x02, 0x0a, 0x05 }));
    const unknown = try decodeLightBlock(arena, &.{ 0x18, 0x01, 0x22, 0x00 });
    try testing.expect(unknown.signed_header == null and unknown.validator_set == null);
}
