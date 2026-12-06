//! Tendermint v0.31 block types and their amino decoders (bnb-chain/tendermint v0.31.17
//! `types/block.go`, `types/vote.go`, `types/validator*.go`, lightclient v1 `Header`).
//!
//! Byte slices are zero-copy views into the precompile input; lists live in the arena.
//! Field numbers follow amino: exported fields numbered from 1 in declaration order.

const std = @import("std");
const amino = @import("amino.zig");
const pubkey = @import("pubkey.zig");

const Error = amino.Error;
const FieldSpec = amino.FieldSpec;
const varint = amino.typ_varint;
const bytes_typ = amino.typ_bytes;

/// `PartSetHeader{Total int, Hash HexBytes}`.
pub const PartSetHeader = struct { total: i64 = 0, hash: []const u8 = &.{} };

/// `BlockID{Hash HexBytes, PartsHeader PartSetHeader}`.
pub const BlockId = struct { hash: []const u8 = &.{}, parts: PartSetHeader = .{} };

/// `version.Consensus{Block, App Protocol}`.
pub const Version = struct { block: u64 = 0, app: u64 = 0 };

/// `types.Header` (16 fields).
pub const Header = struct {
    version: Version = .{},
    chain_id: []const u8 = &.{},
    height: i64 = 0,
    time: amino.Time = .{},
    num_txs: i64 = 0,
    total_txs: i64 = 0,
    last_block_id: BlockId = .{},
    last_commit_hash: []const u8 = &.{},
    data_hash: []const u8 = &.{},
    validators_hash: []const u8 = &.{},
    next_validators_hash: []const u8 = &.{},
    consensus_hash: []const u8 = &.{},
    app_hash: []const u8 = &.{},
    last_results_hash: []const u8 = &.{},
    evidence_hash: []const u8 = &.{},
    proposer_address: []const u8 = &.{},
};

/// `types.Vote` / `CommitSig`.
pub const Vote = struct {
    type: u8 = 0,
    height: i64 = 0,
    round: i64 = 0,
    block_id: BlockId = .{},
    timestamp: amino.Time = .{},
    validator_address: []const u8 = &.{},
    validator_index: i64 = 0,
    signature: []const u8 = &.{},
};

/// `types.Commit`; nil precommits are `null`.
pub const Commit = struct { block_id: BlockId = .{}, precommits: []const ?Vote = &.{} };

/// `types.Validator`.
pub const Validator = struct {
    address: []const u8 = &.{},
    pub_key: ?pubkey.PubKey = null,
    voting_power: i64 = 0,
    proposer_priority: i64 = 0,
};

/// `types.ValidatorSet`; nil validators are `null`.
pub const ValidatorSet = struct { validators: []const ?Validator = &.{}, proposer: ?Validator = null };

/// Lightclient v1 `Header{SignedHeader{*Header, *Commit}, *ValidatorSet, *ValidatorSet}`.
pub const LightHeader = struct {
    header: ?Header = null,
    commit: ?Commit = null,
    validator_set: ?ValidatorSet = null,
    next_validator_set: ?ValidatorSet = null,
};

fn decodeI64(bz: []const u8, out: *i64) Error!usize {
    const v = try amino.uvarint(bz);
    out.* = @bitCast(v.value);
    return v.len;
}

fn decodeU64(bz: []const u8, out: *u64) Error!usize {
    const v = try amino.uvarint(bz);
    out.* = v.value;
    return v.len;
}

fn decodeBytes(bz: []const u8, out: *[]const u8) Error!usize {
    const b = try amino.decodeByteSlice(bz);
    out.* = b.bytes;
    return b.n;
}

const VersionCtx = struct {
    out: *Version,
    const specs = [_]FieldSpec{ .{ .num = 1, .typ = varint }, .{ .num = 2, .typ = varint } };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: VersionCtx, comptime i: usize, bz: []const u8) Error!usize {
        return decodeU64(bz, if (i == 0) &self.out.block else &self.out.app);
    }
};

const PartsCtx = struct {
    out: *PartSetHeader,
    const specs = [_]FieldSpec{ .{ .num = 1, .typ = varint }, .{ .num = 2, .typ = bytes_typ } };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: PartsCtx, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 0) return decodeI64(bz, &self.out.total);
        return decodeBytes(bz, &self.out.hash);
    }
};

const BlockIdCtx = struct {
    out: *BlockId,
    const specs = [_]FieldSpec{ .{ .num = 1, .typ = bytes_typ }, .{ .num = 2, .typ = bytes_typ } };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: BlockIdCtx, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 0) return decodeBytes(bz, &self.out.hash);
        return amino.decodeStruct(&PartsCtx.specs, PartsCtx{ .out = &self.out.parts }, bz);
    }
};

fn decodeBlockId(bz: []const u8, out: *BlockId) Error!usize {
    return amino.decodeStruct(&BlockIdCtx.specs, BlockIdCtx{ .out = out }, bz);
}

const HeaderCtx = struct {
    out: *Header,
    const specs = blk: {
        var s: [16]FieldSpec = undefined;
        for (&s, 0..) |*f, i| {
            const typ = switch (i) {
                2, 4, 5 => varint,
                else => bytes_typ,
            };
            f.* = .{ .num = @intCast(i + 1), .typ = typ };
        }
        break :blk s;
    };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: HeaderCtx, comptime i: usize, bz: []const u8) Error!usize {
        const h = self.out;
        return switch (i) {
            0 => amino.decodeStruct(&VersionCtx.specs, VersionCtx{ .out = &h.version }, bz),
            1 => decodeBytes(bz, &h.chain_id),
            2 => decodeI64(bz, &h.height),
            3 => amino.decodeTime(bz, &h.time),
            4 => decodeI64(bz, &h.num_txs),
            5 => decodeI64(bz, &h.total_txs),
            6 => decodeBlockId(bz, &h.last_block_id),
            7 => decodeBytes(bz, &h.last_commit_hash),
            8 => decodeBytes(bz, &h.data_hash),
            9 => decodeBytes(bz, &h.validators_hash),
            10 => decodeBytes(bz, &h.next_validators_hash),
            11 => decodeBytes(bz, &h.consensus_hash),
            12 => decodeBytes(bz, &h.app_hash),
            13 => decodeBytes(bz, &h.last_results_hash),
            14 => decodeBytes(bz, &h.evidence_hash),
            15 => decodeBytes(bz, &h.proposer_address),
            else => @compileError("Header has 16 fields"),
        };
    }
};

const VoteCtx = struct {
    out: *Vote,
    const specs = [_]FieldSpec{
        .{ .num = 1, .typ = varint },    .{ .num = 2, .typ = varint },
        .{ .num = 3, .typ = varint },    .{ .num = 4, .typ = bytes_typ },
        .{ .num = 5, .typ = bytes_typ }, .{ .num = 6, .typ = bytes_typ },
        .{ .num = 7, .typ = varint },    .{ .num = 8, .typ = bytes_typ },
    };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: VoteCtx, comptime i: usize, bz: []const u8) Error!usize {
        const v = self.out;
        switch (i) {
            0 => {
                const t = try amino.decodeUint8(bz);
                v.type = t.value;
                return t.n;
            },
            1 => return decodeI64(bz, &v.height),
            2 => return decodeI64(bz, &v.round),
            3 => return decodeBlockId(bz, &v.block_id),
            4 => return amino.decodeTime(bz, &v.timestamp),
            5 => return decodeBytes(bz, &v.validator_address),
            6 => return decodeI64(bz, &v.validator_index),
            7 => return decodeBytes(bz, &v.signature),
            else => @compileError("Vote has 8 fields"),
        }
    }
};

const CommitCtx = struct {
    gpa: std.mem.Allocator,
    out: *Commit,
    list: std.ArrayList(?Vote) = .empty,
    const specs = [_]FieldSpec{ .{ .num = 1, .typ = bytes_typ }, .{ .num = 2, .typ = bytes_typ, .list = true } };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: *CommitCtx, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 0) return decodeBlockId(bz, &self.out.block_id);
        const n = try amino.decodeList(2, self, bz);
        self.out.precommits = self.list.items;
        return n;
    }
    /// Record a nil (`0x00`) list element.
    pub fn appendNil(self: *CommitCtx) Error!void {
        try self.list.append(self.gpa, null);
    }
    /// Decode one non-nil list element; returns the reported byte count.
    pub fn decodeElem(self: *CommitCtx, bz: []const u8) Error!usize {
        var vote = Vote{};
        const n = try amino.decodeStruct(&VoteCtx.specs, VoteCtx{ .out = &vote }, bz);
        try self.list.append(self.gpa, vote);
        return n;
    }
};

const ValidatorCtx = struct {
    gpa: std.mem.Allocator,
    out: *Validator,
    const specs = [_]FieldSpec{
        .{ .num = 1, .typ = bytes_typ }, .{ .num = 2, .typ = bytes_typ },
        .{ .num = 3, .typ = varint },    .{ .num = 4, .typ = varint },
    };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: ValidatorCtx, comptime i: usize, bz: []const u8) Error!usize {
        const v = self.out;
        switch (i) {
            0 => return decodeBytes(bz, &v.address),
            1 => {
                var key: pubkey.PubKey = undefined;
                const n = try pubkey.decodeInterface(self.gpa, bz, 0, &key);
                v.pub_key = key;
                return n;
            },
            2 => return decodeI64(bz, &v.voting_power),
            3 => return decodeI64(bz, &v.proposer_priority),
            else => @compileError("Validator has 4 fields"),
        }
    }
};

fn decodeValidator(gpa: std.mem.Allocator, bz: []const u8, out: *Validator) Error!usize {
    return amino.decodeStruct(&ValidatorCtx.specs, ValidatorCtx{ .gpa = gpa, .out = out }, bz);
}

const ValidatorSetCtx = struct {
    gpa: std.mem.Allocator,
    out: *ValidatorSet,
    list: std.ArrayList(?Validator) = .empty,
    const specs = [_]FieldSpec{ .{ .num = 1, .typ = bytes_typ, .list = true }, .{ .num = 2, .typ = bytes_typ } };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: *ValidatorSetCtx, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 1) {
            var v = Validator{};
            const n = try decodeValidator(self.gpa, bz, &v);
            self.out.proposer = v;
            return n;
        }
        const n = try amino.decodeList(1, self, bz);
        self.out.validators = self.list.items;
        return n;
    }
    /// Record a nil (`0x00`) list element.
    pub fn appendNil(self: *ValidatorSetCtx) Error!void {
        try self.list.append(self.gpa, null);
    }
    /// Decode one non-nil list element; returns the reported byte count.
    pub fn decodeElem(self: *ValidatorSetCtx, bz: []const u8) Error!usize {
        var v = Validator{};
        const n = try decodeValidator(self.gpa, bz, &v);
        try self.list.append(self.gpa, v);
        return n;
    }
};

fn decodeValidatorSet(gpa: std.mem.Allocator, bz: []const u8, out: *?ValidatorSet) Error!usize {
    var set = ValidatorSet{};
    var ctx = ValidatorSetCtx{ .gpa = gpa, .out = &set };
    const n = try amino.decodeStruct(&ValidatorSetCtx.specs, &ctx, bz);
    out.* = set;
    return n;
}

const SignedHeaderCtx = struct {
    gpa: std.mem.Allocator,
    out: *LightHeader,
    const specs = [_]FieldSpec{ .{ .num = 1, .typ = bytes_typ }, .{ .num = 2, .typ = bytes_typ } };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: SignedHeaderCtx, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 0) {
            var h = Header{};
            const n = try amino.decodeStruct(&HeaderCtx.specs, HeaderCtx{ .out = &h }, bz);
            self.out.header = h;
            return n;
        }
        var c = Commit{};
        var ctx = CommitCtx{ .gpa = self.gpa, .out = &c };
        const n = try amino.decodeStruct(&CommitCtx.specs, &ctx, bz);
        self.out.commit = c;
        return n;
    }
};

const LightHeaderCtx = struct {
    gpa: std.mem.Allocator,
    out: *LightHeader,
    const specs = [_]FieldSpec{
        .{ .num = 1, .typ = bytes_typ },
        .{ .num = 2, .typ = bytes_typ },
        .{ .num = 3, .typ = bytes_typ },
    };
    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: LightHeaderCtx, comptime i: usize, bz: []const u8) Error!usize {
        return switch (i) {
            0 => amino.decodeStruct(&SignedHeaderCtx.specs, SignedHeaderCtx{ .gpa = self.gpa, .out = self.out }, bz),
            1 => decodeValidatorSet(self.gpa, bz, &self.out.validator_set),
            2 => decodeValidatorSet(self.gpa, bz, &self.out.next_validator_set),
            else => @compileError("lightclient Header has 3 fields"),
        };
    }
};

/// `Cdc.UnmarshalBinaryLengthPrefixed(input, &header)` for the lightclient v1 `Header`.
pub fn decodeLightHeader(gpa: std.mem.Allocator, input: []const u8) Error!LightHeader {
    if (input.len == 0) return error.Invalid;
    const prefix = try amino.uvarint(input);
    if (prefix.value != input.len - prefix.len) return error.Invalid;
    const body = input[prefix.len..];
    var out = LightHeader{};
    const ctx = LightHeaderCtx{ .gpa = gpa, .out = &out };
    if (try amino.decodeStructBody(&LightHeaderCtx.specs, ctx, body) != body.len) return error.Invalid;
    return out;
}

test "decodeLightHeader rejects bad length prefixes and trailing bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try std.testing.expectError(error.Invalid, decodeLightHeader(gpa, &.{}));
    try std.testing.expectError(error.Invalid, decodeLightHeader(gpa, &.{0x80}));
    try std.testing.expectError(error.Invalid, decodeLightHeader(gpa, &.{ 0x02, 0x0a }));
    try std.testing.expectError(error.Invalid, decodeLightHeader(gpa, &.{ 0x00, 0x0a }));
    const empty = try decodeLightHeader(gpa, &.{0x00});
    try std.testing.expect(empty.header == null and empty.validator_set == null);
}

test "amino struct decoding enforces field order and skips unknown trailing fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // ValidatorSet{Validators: [nil, {VotingPower: 5}]}, unknown field 9, then one byte
    // outside the 8-byte struct.
    const input = [_]u8{ 0x08, 0x0a, 0x00, 0x0a, 0x02, 0x18, 0x05, 0x48, 0x07, 0x00 };
    var set: ?ValidatorSet = null;
    try std.testing.expectEqual(@as(usize, 9), try decodeValidatorSet(gpa, &input, &set));
    try std.testing.expectEqual(@as(usize, 2), set.?.validators.len);
    try std.testing.expect(set.?.validators[0] == null);
    try std.testing.expectEqual(@as(i64, 5), set.?.validators[1].?.voting_power);
    // Field 3 before field 1 inside a validator: out of order is rejected.
    var v = Validator{};
    try std.testing.expectError(error.Invalid, decodeValidator(gpa, &.{ 0x04, 0x18, 0x01, 0x0a, 0x00 }, &v));
    // Wrong Typ3 for VotingPower.
    try std.testing.expectError(error.Invalid, decodeValidator(gpa, &.{ 0x02, 0x1a, 0x00 }, &v));
}

test "non-minimal struct length prefixes misalign the parent like amino" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // Element prefix 0x80 0x00 (= 0 in two bytes) reports n = 1, so the parent re-reads
    // the 0x00 as field key 0, which is below the list field number: error.
    var set: ?ValidatorSet = null;
    try std.testing.expectError(error.Invalid, decodeValidatorSet(gpa, &.{ 0x04, 0x0a, 0x80, 0x00, 0x00 }, &set));
}
