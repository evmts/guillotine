//! bnb-chain/ics23 v0.1.0 existence proofs for the BSC Plato `CommitmentOp`.
//!
//! `CommitmentOp.Run([value])` succeeds iff the proof is an `ExistenceProof` whose leaf
//! and path pass `CheckAgainstSpec` (including the fork's IAVL prefix check `z`), whose
//! key equals the op key and whose value equals `value`. Passing the spec check forces
//! SHA-256 / VAR_PROTO everywhere, so the unchecked `Calculate()` Go runs first computes
//! the same root and other hash ops never need implementing.

const std = @import("std");
const proto = @import("proto.zig");

const Error = proto.Error;
const Sha256 = std.crypto.hash.sha2.Sha256;

const hash_sha256: i32 = 1;
const hash_none: i32 = 0;
const length_var_proto: i32 = 1;

/// The two proof specs `CommitmentOpDecoder` maps op types to.
pub const Spec = enum {
    /// `ics23.IavlSpec` for `ics23:iavl`.
    iavl,
    /// `ics23.TendermintSpec` for `ics23:simple`.
    tendermint,

    fn minPrefix(self: Spec) usize {
        return if (self == .iavl) 4 else 1;
    }
    fn maxPrefix(self: Spec) usize {
        return if (self == .iavl) 12 else 1;
    }
    fn childSize(self: Spec) usize {
        return if (self == .iavl) 33 else 32;
    }
};

/// `LeafOp`; enum fields keep gogo's `int32` truncation of the varint.
const LeafOp = struct {
    hash: i32 = 0,
    prehash_key: i32 = 0,
    prehash_value: i32 = 0,
    length: i32 = 0,
    prefix: []const u8 = &.{},
};

/// `InnerOp`.
const InnerOp = struct { hash: i32 = 0, prefix: []const u8 = &.{}, suffix: []const u8 = &.{} };

fn enumValue(v: u64) i32 {
    return @bitCast(@as(u32, @truncate(v)));
}

/// Merge one `LeafOp` occurrence into `leaf` (gogo merges repeated embedded messages).
fn mergeLeaf(leaf: *LeafOp, data: []const u8) Error!void {
    var it = proto.FieldIterator{ .data = data };
    while (try it.next()) |f| {
        switch (f.field) {
            1 => leaf.hash = enumValue(f.varint),
            2 => leaf.prehash_key = enumValue(f.varint),
            3 => leaf.prehash_value = enumValue(f.varint),
            4 => leaf.length = enumValue(f.varint),
            5 => leaf.prefix = f.value,
            else => {},
        }
    }
}

fn parseInner(data: []const u8) Error!InnerOp {
    var op = InnerOp{};
    var it = proto.FieldIterator{ .data = data };
    while (try it.next()) |f| {
        switch (f.field) {
            1 => op.hash = enumValue(f.varint),
            2 => op.prefix = f.value,
            3 => op.suffix = f.value,
            else => {},
        }
    }
    return op;
}

/// A validated `ExistenceProof` view.
const ExistenceProof = struct {
    key: []const u8 = &.{},
    value: []const u8 = &.{},
    leaf: ?LeafOp = null,
    data: []const u8,

    fn parse(data: []const u8) Error!ExistenceProof {
        var ep = ExistenceProof{ .data = data };
        var it = proto.FieldIterator{ .data = data };
        while (try it.next()) |f| {
            switch (f.field) {
                1 => ep.key = f.value,
                2 => ep.value = f.value,
                3 => {
                    if (ep.leaf == null) ep.leaf = LeafOp{};
                    try mergeLeaf(&ep.leaf.?, f.value);
                },
                else => {},
            }
        }
        return ep;
    }
};

/// Go `binary.ReadVarint` over a `bytes.Reader`.
fn readGoVarint(bytes: []const u8, pos: *usize) Error!i64 {
    var x: u64 = 0;
    var shift: u32 = 0;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        if (pos.* >= bytes.len) return error.Invalid;
        const b = bytes[pos.*];
        pos.* += 1;
        if (b < 0x80) {
            if (i == 9 and b > 1) return error.Invalid;
            x |= @as(u64, b) << @intCast(shift);
            const half: i64 = @bitCast(x >> 1);
            return if (x & 1 != 0) ~half else half;
        }
        x |= @as(u64, b & 0x7f) << @intCast(shift);
        shift += 7;
    }
    return error.Invalid;
}

/// The fork's `z(op, b)`: height byte >= b, two non-negative zigzag varints, then
/// nothing left for leaves (b = 0) or exactly 1 or 34 bytes plus SHA-256 for inners.
fn checkIavlPrefix(prefix: []const u8, b: u64, hash: i32) Error!void {
    if (prefix.len < 1) return error.Invalid;
    const rest = prefix[1..];
    var pos: usize = 0;
    for (0..2) |_| {
        if (try readGoVarint(rest, &pos) < 0) return error.Invalid;
    }
    if (prefix[0] < b) return error.Invalid;
    const remaining = rest.len - pos;
    if (b == 0) {
        if (remaining != 0) return error.Invalid;
        return;
    }
    if (remaining != 1 and remaining != 34) return error.Invalid;
    if (hash ^ 1 != 0) return error.Invalid;
}

fn checkLeaf(leaf: LeafOp, spec: Spec) Error!void {
    if (spec == .iavl) try checkIavlPrefix(leaf.prefix, 0, leaf.hash);
    if (leaf.hash != hash_sha256 or leaf.prehash_key != hash_none) return error.Invalid;
    if (leaf.prehash_value != hash_sha256 or leaf.length != length_var_proto) return error.Invalid;
    if (leaf.prefix.len < 1 or leaf.prefix[0] != 0) return error.Invalid;
}

fn checkInner(op: InnerOp, spec: Spec, layer: u64) Error!void {
    if (op.hash != hash_sha256) return error.Invalid;
    if (spec == .iavl) try checkIavlPrefix(op.prefix, layer, op.hash);
    if (op.prefix.len >= 1 and op.prefix[0] == 0) return error.Invalid;
    if (op.prefix.len < spec.minPrefix()) return error.Invalid;
    if (op.prefix.len > spec.maxPrefix() + spec.childSize()) return error.Invalid;
    if (op.suffix.len % spec.childSize() != 0) return error.Invalid;
}

fn varProto(len: usize, out: *[10]u8) []const u8 {
    var v = len;
    var i: usize = 0;
    while (v >= 0x80) : (v >>= 7) {
        out[i] = @as(u8, @truncate(v)) | 0x80;
        i += 1;
    }
    out[i] = @truncate(v);
    return out[0 .. i + 1];
}

/// `CheckAgainstSpec` then the root: leaf `SHA256(prefix || len(key) || key || 0x20 ||
/// SHA256(value))`, each inner `SHA256(prefix || child || suffix)`.
fn checkedRoot(ep: ExistenceProof, leaf: LeafOp, spec: Spec) Error![32]u8 {
    try checkLeaf(leaf, spec);
    var it = proto.FieldIterator{ .data = ep.data };
    var layer: u64 = 1;
    while (try it.next()) |f| {
        if (f.field != 4) continue;
        try checkInner(try parseInner(f.value), spec, layer);
        layer += 1;
    }
    if (ep.key.len == 0 or ep.value.len == 0) return error.Invalid;
    var value_hash: [32]u8 = undefined;
    Sha256.hash(ep.value, &value_hash, .{});
    var scratch: [10]u8 = undefined;
    var h = Sha256.init(.{});
    h.update(leaf.prefix);
    h.update(varProto(ep.key.len, &scratch));
    h.update(ep.key);
    h.update(&.{32});
    h.update(&value_hash);
    var root = h.finalResult();
    it = proto.FieldIterator{ .data = ep.data };
    while (try it.next()) |f| {
        if (f.field != 4) continue;
        const op = try parseInner(f.value);
        var inner = Sha256.init(.{});
        inner.update(op.prefix);
        inner.update(&root);
        inner.update(op.suffix);
        root = inner.finalResult();
    }
    return root;
}

/// `CommitmentOp.Run([][]byte{arg})` followed by `VerifyMembership`; returns the root.
pub fn runCommitmentOp(spec: Spec, op_key: []const u8, proof: []const u8, arg: []const u8) Error![32]u8 {
    const exist = (try proto.parseCommitmentProof(proof)) orelse return error.Invalid;
    const ep = try ExistenceProof.parse(exist);
    const leaf = ep.leaf orelse return error.Invalid;
    if (!std.mem.eql(u8, ep.key, op_key)) return error.Invalid;
    if (!std.mem.eql(u8, ep.value, arg)) return error.Invalid;
    return checkedRoot(ep, leaf, spec);
}

test "readGoVarint decodes zigzag and rejects overflow" {
    var pos: usize = 0;
    try std.testing.expectEqual(@as(i64, -1), try readGoVarint(&.{0x01}, &pos));
    pos = 0;
    try std.testing.expectEqual(@as(i64, 2), try readGoVarint(&.{0x04}, &pos));
    pos = 0;
    try std.testing.expectError(error.Invalid, readGoVarint(&.{0x80}, &pos));
    pos = 0;
    const over = @as([9]u8, @splat(0xff)) ++ [_]u8{0x02};
    try std.testing.expectError(error.Invalid, readGoVarint(&over, &pos));
}

test "IAVL prefix check (z) matches the fork rules" {
    try checkIavlPrefix(&.{ 0x00, 0x02, 0x02 }, 0, 0);
    try std.testing.expectError(error.Invalid, checkIavlPrefix(&.{ 0x00, 0x01, 0x02 }, 0, 0));
    try std.testing.expectError(error.Invalid, checkIavlPrefix(&.{ 0x00, 0x02, 0x02, 0x00 }, 0, 0));
    try checkIavlPrefix(&.{ 0x01, 0x02, 0x02, 0x20 }, 1, 1);
    try std.testing.expectError(error.Invalid, checkIavlPrefix(&.{ 0x01, 0x02, 0x02, 0x20 }, 2, 1));
    try std.testing.expectError(error.Invalid, checkIavlPrefix(&.{ 0x01, 0x02, 0x02, 0x20 }, 1, 2));
    try std.testing.expectError(error.Invalid, checkIavlPrefix(&.{ 0x01, 0x02, 0x02, 0x20, 0x00 }, 1, 1));
    try std.testing.expectError(error.Invalid, checkIavlPrefix(&.{}, 0, 1));
}

test "spec checks bound inner prefix and suffix sizes" {
    try checkInner(.{ .hash = 1, .prefix = &.{0x01} }, .tendermint, 1);
    try std.testing.expectError(error.Invalid, checkInner(.{ .hash = 1, .prefix = &.{0x00} }, .tendermint, 1));
    try std.testing.expectError(error.Invalid, checkInner(.{ .hash = 1, .prefix = &.{} }, .tendermint, 1));
    const long = @as([34]u8, @splat(1));
    try std.testing.expectError(error.Invalid, checkInner(.{ .hash = 1, .prefix = &long }, .tendermint, 1));
    const bad_suffix = @as([31]u8, @splat(1));
    const op = InnerOp{ .hash = 1, .prefix = &.{0x01}, .suffix = &bad_suffix };
    try std.testing.expectError(error.Invalid, checkInner(op, .tendermint, 1));
    try std.testing.expectError(error.Invalid, checkInner(.{ .hash = 2, .prefix = &.{0x01} }, .tendermint, 1));
}
