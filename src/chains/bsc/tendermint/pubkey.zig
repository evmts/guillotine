//! Tendermint v0.31 `crypto.PubKey` amino interface: decode, encode and `VerifyBytes`.
//!
//! The lightclient codec (`cryptoAmino.RegisterAmino`) registers three public keys:
//! `PubKeyEd25519` ([32]byte), `PubKeySecp256k1` ([]byte in the bnb-chain fork) and
//! `PubKeyMultisigThreshold` (nested keys). Any other prefix or disfix fails, as does a
//! private-key disfix (Go panics in `reflect.Set`).

const std = @import("std");
const amino = @import("amino.zig");
const ed25519 = @import("ed25519.zig");
const secp256k1 = @import("secp256k1.zig");

const Error = amino.Error;

/// Maximum multisig nesting depth accepted (Go is bounded only by its 1 GB stack).
pub const max_depth: u32 = 32;

/// Amino prefix bytes of `tendermint/PubKeyEd25519`.
pub const prefix_ed25519 = [4]u8{ 0x16, 0x24, 0xde, 0x64 };
/// Amino prefix bytes of `tendermint/PubKeySecp256k1`.
pub const prefix_secp256k1 = [4]u8{ 0xeb, 0x5a, 0xe9, 0x87 };
/// Amino prefix bytes of `tendermint/PubKeyMultisigThreshold`.
pub const prefix_multisig = [4]u8{ 0x22, 0xc1, 0xf7, 0xe2 };
const disamb_ed25519 = [3]u8{ 0xac, 0x26, 0x79 };
const disamb_secp256k1 = [3]u8{ 0xf8, 0xcc, 0xea };
const disamb_multisig = [3]u8{ 0xb4, 0x49, 0xae };

/// A decoded public key.
pub const PubKey = union(enum) {
    ed25519: [32]u8,
    secp256k1: []const u8,
    multisig: Multisig,
};

/// `PubKeyMultisigThreshold{K uint, PubKeys []crypto.PubKey}`; nil keys are `null`.
pub const Multisig = struct { k: u64 = 0, keys: []const ?PubKey = &.{} };

const Kind = enum { ed25519, secp256k1, multisig };

fn kindFromPrefix(p: []const u8) ?Kind {
    if (std.mem.eql(u8, p, &prefix_ed25519)) return .ed25519;
    if (std.mem.eql(u8, p, &prefix_secp256k1)) return .secp256k1;
    if (std.mem.eql(u8, p, &prefix_multisig)) return .multisig;
    return null;
}

fn kindFromDisfix(d: []const u8) ?Kind {
    const kind = kindFromPrefix(d[3..7]) orelse return null;
    const want: []const u8 = switch (kind) {
        .ed25519 => &disamb_ed25519,
        .secp256k1 => &disamb_secp256k1,
        .multisig => &disamb_multisig,
    };
    if (!std.mem.eql(u8, d[0..3], want)) return null;
    return kind;
}

/// Amino `decodeReflectBinaryInterface` (non-bare) into `out`; returns the reported `n`.
pub fn decodeInterface(gpa: std.mem.Allocator, bz: []const u8, depth: u32, out: *PubKey) Error!usize {
    if (depth > max_depth) return error.Invalid;
    const buf = try amino.decodeByteSlice(bz);
    var rest = buf.bytes;
    var n: usize = amino.uvarintSize(buf.bytes.len);
    if (rest.len < 4) return error.Invalid;
    var kind: Kind = undefined;
    if (rest[0] == 0x00) {
        if (rest.len < 8) return error.Invalid;
        kind = kindFromDisfix(rest[1..8]) orelse return error.Invalid;
        try amino.slide(&rest, &n, 8);
    } else {
        kind = kindFromPrefix(rest[0..4]) orelse return error.Invalid;
        try amino.slide(&rest, &n, 4);
    }
    const m = try decodeConcrete(gpa, kind, rest, depth, out);
    try amino.slide(&rest, &n, m);
    if (rest.len > 0) return error.Invalid;
    return n;
}

fn decodeConcrete(gpa: std.mem.Allocator, kind: Kind, bz: []const u8, depth: u32, out: *PubKey) Error!usize {
    switch (kind) {
        .ed25519 => {
            if (bz.len < 32) return error.Invalid;
            const b = try amino.decodeByteSlice(bz);
            if (b.bytes.len != 32) return error.Invalid;
            out.* = .{ .ed25519 = b.bytes[0..32].* };
            return b.n;
        },
        .secp256k1 => {
            const b = try amino.decodeByteSlice(bz);
            out.* = .{ .secp256k1 = b.bytes };
            return b.n;
        },
        .multisig => {
            var ctx = MultisigCtx{ .gpa = gpa, .depth = depth };
            const specs = [_]amino.FieldSpec{
                .{ .num = 1, .typ = amino.typ_varint },
                .{ .num = 2, .typ = amino.typ_bytes, .list = true },
            };
            const n = try amino.decodeStructBody(&specs, &ctx, bz);
            out.* = .{ .multisig = .{ .k = ctx.k, .keys = ctx.keys.items } };
            return n;
        },
    }
}

const MultisigCtx = struct {
    gpa: std.mem.Allocator,
    depth: u32,
    k: u64 = 0,
    keys: std.ArrayList(?PubKey) = .empty,

    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: *MultisigCtx, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 0) {
            const v = try amino.uvarint(bz);
            self.k = v.value;
            return v.len;
        }
        return amino.decodeList(2, self, bz);
    }

    /// Record a nil (`0x00`) list element.
    pub fn appendNil(self: *MultisigCtx) Error!void {
        try self.keys.append(self.gpa, null);
    }

    /// Decode one non-nil list element; returns the reported byte count.
    pub fn decodeElem(self: *MultisigCtx, bz: []const u8) Error!usize {
        var key: PubKey = undefined;
        const n = try decodeInterface(self.gpa, bz, self.depth + 1, &key);
        try self.keys.append(self.gpa, key);
        return n;
    }
};

/// Append the bare amino encoding (prefix + concrete value) of `key`.
pub fn encodeBare(enc: *amino.Encoder, key: PubKey) Error!void {
    switch (key) {
        .ed25519 => |k| {
            try enc.raw(&prefix_ed25519);
            try enc.putBytes(&k);
        },
        .secp256k1 => |k| {
            try enc.raw(&prefix_secp256k1);
            try enc.putBytes(k);
        },
        .multisig => |m| {
            try enc.raw(&prefix_multisig);
            try enc.fieldUvarint(1, m.k);
            for (m.keys) |sub| {
                try enc.putKey(2, amino.typ_bytes);
                const s = sub orelse {
                    try enc.raw(&.{0x00});
                    continue;
                };
                var inner = amino.Encoder{ .gpa = enc.gpa };
                try encodeBare(&inner, s);
                try enc.putBytes(inner.list.items);
            }
        },
    }
}

/// `PubKey.VerifyBytes`; any `false` or Go panic is `error.Invalid`.
pub fn verify(gpa: std.mem.Allocator, key: PubKey, msg: []const u8, sig: []const u8) Error!void {
    switch (key) {
        .ed25519 => |k| if (!ed25519.verify(k, msg, sig)) return error.Invalid,
        .secp256k1 => |k| if (!secp256k1.verify(k, msg, sig)) return error.Invalid,
        .multisig => |m| try verifyMultisig(gpa, m, msg, sig),
    }
}

/// `CompactBitArray{ExtraBitsStored byte, Elems []byte}`; `null` when the field is absent.
const BitArray = struct {
    extra: u8 = 0,
    elems: []const u8 = &.{},

    fn size(self: ?BitArray) i64 {
        const b = self orelse return 0;
        const len: i64 = @intCast(b.elems.len);
        if (b.extra == 0) return len * 8;
        return (len - 1) * 8 + b.extra;
    }

    fn getIndex(self: ?BitArray, i: i64) Error!bool {
        const b = self orelse return false;
        if (i >= size(self)) return false;
        const byte: usize = @intCast(i >> 3);
        if (byte >= b.elems.len) return error.Invalid;
        const shift: u3 = @intCast(7 - @mod(i, 8));
        return b.elems[byte] & (@as(u8, 1) << shift) > 0;
    }

    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: *BitArray, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 0) {
            const v = try amino.decodeUint8(bz);
            self.extra = v.value;
            return v.n;
        }
        const b = try amino.decodeByteSlice(bz);
        self.elems = b.bytes;
        return b.n;
    }
};

const MultisigSigCtx = struct {
    gpa: std.mem.Allocator,
    bits: ?BitArray = null,
    sigs: std.ArrayList([]const u8) = .empty,

    /// Decode field `i` (amino struct callback); returns the reported byte count.
    pub fn decodeField(self: *MultisigSigCtx, comptime i: usize, bz: []const u8) Error!usize {
        if (i == 0) {
            var bits = BitArray{};
            const specs = [_]amino.FieldSpec{
                .{ .num = 1, .typ = amino.typ_varint },
                .{ .num = 2, .typ = amino.typ_bytes },
            };
            const n = try amino.decodeStruct(&specs, &bits, bz);
            self.bits = bits;
            return n;
        }
        return amino.decodeList(2, self, bz);
    }

    /// Record a nil (`0x00`) list element.
    pub fn appendNil(self: *MultisigSigCtx) Error!void {
        try self.sigs.append(self.gpa, &.{});
    }

    /// Decode one non-nil list element; returns the reported byte count.
    pub fn decodeElem(self: *MultisigSigCtx, bz: []const u8) Error!usize {
        const b = try amino.decodeByteSlice(bz);
        try self.sigs.append(self.gpa, b.bytes);
        return b.n;
    }
};

fn verifyMultisig(gpa: std.mem.Allocator, m: Multisig, msg: []const u8, sig: []const u8) Error!void {
    var ctx = MultisigSigCtx{ .gpa = gpa };
    const specs = [_]amino.FieldSpec{
        .{ .num = 1, .typ = amino.typ_bytes },
        .{ .num = 2, .typ = amino.typ_bytes, .list = true },
    };
    if (try amino.decodeStructBody(&specs, &ctx, sig) != sig.len) return error.Invalid;
    const size = BitArray.size(ctx.bits);
    const k: i64 = @bitCast(m.k);
    const nsigs: i64 = @intCast(ctx.sigs.items.len);
    if (@as(i64, @intCast(m.keys.len)) != size) return error.Invalid;
    if (nsigs < k or nsigs > size) return error.Invalid;
    var set: i64 = 0;
    var i: i64 = 0;
    while (i < size) : (i += 1) {
        if (try BitArray.getIndex(ctx.bits, i)) set += 1;
    }
    if (set < k) return error.Invalid;
    var sig_index: usize = 0;
    i = 0;
    while (i < size) : (i += 1) {
        if (!try BitArray.getIndex(ctx.bits, i)) continue;
        if (sig_index >= ctx.sigs.items.len) return error.Invalid;
        const sub = m.keys[@intCast(i)] orelse return error.Invalid;
        try verify(gpa, sub, msg, ctx.sigs.items[sig_index]);
        sig_index += 1;
    }
}

test "decodeInterface reads prefix and disfix encodings and rejects leftovers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const raw: [32]u8 = @splat(9);
    const by_prefix = [_]u8{0x25} ++ prefix_ed25519 ++ [_]u8{0x20} ++ raw;
    var key: PubKey = undefined;
    try std.testing.expectEqual(@as(usize, 38), try decodeInterface(gpa, &by_prefix, 0, &key));
    try std.testing.expectEqualSlices(u8, &raw, &key.ed25519);
    const by_disfix = [_]u8{ 0x29, 0x00 } ++ disamb_ed25519 ++ prefix_ed25519 ++ [_]u8{0x20} ++ raw;
    try std.testing.expectEqual(@as(usize, 42), try decodeInterface(gpa, &by_disfix, 0, &key));
    var wrong_disamb = by_disfix;
    wrong_disamb[2] ^= 1;
    try std.testing.expectError(error.Invalid, decodeInterface(gpa, &wrong_disamb, 0, &key));
    const short = [_]u8{0x24} ++ prefix_ed25519 ++ [_]u8{0x1f} ++ raw[0..31].*;
    try std.testing.expectError(error.Invalid, decodeInterface(gpa, &short, 0, &key));
    const leftover = [_]u8{0x26} ++ prefix_ed25519 ++ [_]u8{0x20} ++ raw ++ [_]u8{0};
    try std.testing.expectError(error.Invalid, decodeInterface(gpa, &leftover, 0, &key));
    const unknown = [_]u8{ 0x05, 0x01, 0x02, 0x03, 0x04, 0x00 };
    try std.testing.expectError(error.Invalid, decodeInterface(gpa, &unknown, 0, &key));
    const secp = [_]u8{0x05} ++ prefix_secp256k1 ++ [_]u8{0x00};
    try std.testing.expectEqual(@as(usize, 6), try decodeInterface(gpa, &secp, 0, &key));
    try std.testing.expectEqual(@as(usize, 0), key.secp256k1.len);
}

test "multisig keys round-trip and verify amino Multisignatures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // The ed25519 identity key accepts R = identity, S = 0 for any message (Go semantics).
    var identity: [32]u8 = @splat(0);
    identity[0] = 1;
    const sig = identity ++ @as([32]u8, @splat(0));
    const keys = [_]?PubKey{ .{ .ed25519 = identity }, .{ .ed25519 = identity } };
    const multi = PubKey{ .multisig = .{ .k = 2, .keys = &keys } };
    var enc = amino.Encoder{ .gpa = gpa };
    try encodeBare(&enc, multi);
    var framed = amino.Encoder{ .gpa = gpa };
    try framed.putBytes(enc.list.items);
    var decoded: PubKey = undefined;
    _ = try decodeInterface(gpa, framed.list.items, 0, &decoded);
    try std.testing.expectEqual(@as(u64, 2), decoded.multisig.k);
    try std.testing.expectEqual(@as(usize, 2), decoded.multisig.keys.len);
    const bits = [_]u8{ 0x0a, 0x05, 0x08, 0x02, 0x12, 0x01, 0xc0 };
    const sigs = [_]u8{ 0x12, 0x40 } ++ sig ++ [_]u8{ 0x12, 0x40 } ++ sig;
    try verify(gpa, decoded, "msg", &(bits ++ sigs));
    // Only one bit set while K = 2.
    const one_bit = [_]u8{ 0x0a, 0x05, 0x08, 0x02, 0x12, 0x01, 0x80 };
    try std.testing.expectError(error.Invalid, verify(gpa, decoded, "msg", &(one_bit ++ sigs)));
    // Bit array claims 9 bits but stores one byte: Go indexes out of range and panics.
    const oob = [_]u8{ 0x0a, 0x05, 0x08, 0x09, 0x12, 0x01, 0xff };
    const nine = PubKey{ .multisig = .{ .k = 1, .keys = &(keys ++ keys ++ keys ++ keys ++ [_]?PubKey{keys[0]}) } };
    try std.testing.expectError(error.Invalid, verify(gpa, nine, "msg", &(oob ++ sigs)));
    // Trailing garbage after the Multisignature.
    try std.testing.expectError(error.Invalid, verify(gpa, decoded, "msg", &(bits ++ sigs ++ [_]u8{0x00})));
}

test "multisig nesting beyond max_depth is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var key = PubKey{ .ed25519 = @splat(1) };
    var depth: u32 = 0;
    while (depth <= max_depth + 1) : (depth += 1) {
        const inner = try gpa.alloc(?PubKey, 1);
        inner[0] = key;
        key = .{ .multisig = .{ .k = 1, .keys = inner } };
        var enc = amino.Encoder{ .gpa = gpa };
        try encodeBare(&enc, key);
        var framed = amino.Encoder{ .gpa = gpa };
        try framed.putBytes(enc.list.items);
        var out: PubKey = undefined;
        const result = decodeInterface(gpa, framed.list.items, 0, &out);
        if (depth < max_depth) {
            _ = try result;
        } else {
            try std.testing.expectError(error.Invalid, result);
        }
    }
}
