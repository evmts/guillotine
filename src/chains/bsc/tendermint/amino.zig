//! go-amino v0.14.1 binary primitives, mirroring `binary-decode.go` and `decoder.go`.
//!
//! Every decoder returns the byte count amino *reports* (`n`), not necessarily the count
//! it read: non-bare structs, times and interfaces report `UvarintSize(len(buf))` for
//! their length prefix, and `DecodeTime` may leave bytes unread. Parents slide by the
//! reported count exactly like amino, so malformed inputs misalign identically.

const std = @import("std");

/// Decoding failure (any Go error or recovered panic) or allocation failure.
pub const Error = error{ Invalid, OutOfMemory };

/// Amino `Typ3_Varint`.
pub const typ_varint: u3 = 0;
/// Amino `Typ3_8Byte`.
pub const typ_8byte: u3 = 1;
/// Amino `Typ3_ByteLength`.
pub const typ_bytes: u3 = 2;
/// Amino `Typ3_4Byte`.
pub const typ_4byte: u3 = 5;

/// A decoded unsigned varint and the bytes it occupied.
pub const Uvarint = struct { value: u64, len: usize };

/// Go `binary.Uvarint`: fails on a truncated varint or on 64-bit overflow.
pub fn uvarint(bz: []const u8) Error!Uvarint {
    var x: u64 = 0;
    var shift: u32 = 0;
    for (bz, 0..) |b, i| {
        if (i == 10) return error.Invalid;
        if (b < 0x80) {
            if (i == 9 and b > 1) return error.Invalid;
            return .{ .value = x | (@as(u64, b) << @intCast(shift)), .len = i + 1 };
        }
        x |= @as(u64, b & 0x7f) << @intCast(shift);
        shift += 7;
    }
    return error.Invalid;
}

/// Amino `UvarintSize`: the minimal encoded length of `u`.
pub fn uvarintSize(u: u64) usize {
    if (u == 0) return 1;
    const bits: usize = 64 - @as(usize, @clz(u));
    return (bits + 6) / 7;
}

/// A length-prefixed byte slice and the bytes it occupied.
pub const Bytes = struct { bytes: []const u8, n: usize };

/// Amino `DecodeByteSlice`: uvarint length (must fit `int`) followed by that many bytes.
pub fn decodeByteSlice(bz: []const u8) Error!Bytes {
    const count = try uvarint(bz);
    if (count.value > std.math.maxInt(i64)) return error.Invalid;
    const rest = bz[count.len..];
    if (rest.len < count.value) return error.Invalid;
    const len: usize = @intCast(count.value);
    return .{ .bytes = rest[0..len], .n = count.len + len };
}

/// A decoded field key.
pub const Key = struct { num: u32, typ: u3, len: usize };

/// Amino `decodeFieldNumberAndTyp3`.
pub fn fieldKey(bz: []const u8) Error!Key {
    const v = try uvarint(bz);
    const num = v.value >> 3;
    if (num > (1 << 29) - 1) return error.Invalid;
    return .{ .num = @intCast(num), .typ = @truncate(v.value), .len = v.len };
}

/// Amino `DecodeUint8`: a uvarint that must fit in a byte.
pub fn decodeUint8(bz: []const u8) Error!struct { value: u8, n: usize } {
    const v = try uvarint(bz);
    if (v.value > 255) return error.Invalid;
    return .{ .value = @intCast(v.value), .n = v.len };
}

/// Amino `slide`: advance `rest` by `m` and add it to `n` (Go panics when `m` overshoots).
pub fn slide(rest: *[]const u8, n: *usize, m: usize) Error!void {
    if (m > rest.len) return error.Invalid;
    rest.* = rest.*[m..];
    n.* += m;
}

/// Amino `consumeAny`: skip one value of wire type `typ`.
pub fn consumeAny(typ: u3, bz: []const u8) Error!usize {
    switch (typ) {
        typ_varint => return (try uvarint(bz)).len,
        typ_8byte => return if (bz.len < 8) error.Invalid else 8,
        typ_bytes => return (try decodeByteSlice(bz)).n,
        typ_4byte => return if (bz.len < 4) error.Invalid else 4,
        else => return error.Invalid,
    }
}

/// A `time.Time` as amino sees it: Unix seconds and nanoseconds.
pub const Time = struct { sec: i64 = 0, nsec: u32 = 0 };

const min_seconds: i64 = -62135596800;
const max_seconds: i64 = 253402300800;
const max_nanos: u64 = 999999999;

/// Amino `DecodeTime` over the bytes inside the time's length prefix.
pub fn decodeTimeBody(bz: []const u8) Error!struct { time: Time, n: usize } {
    var rest = bz;
    var n: usize = 0;
    var t = Time{};
    if (rest.len > 0) {
        const key = try fieldKey(rest);
        if (key.num == 1 and key.typ == typ_varint) {
            try slide(&rest, &n, key.len);
            const v = try uvarint(rest);
            try slide(&rest, &n, v.len);
            const sec: i64 = @bitCast(v.value);
            if (sec < min_seconds or sec >= max_seconds) return error.Invalid;
            t.sec = sec;
        } else if (!(key.num == 2 and key.typ == typ_varint)) {
            return error.Invalid;
        }
    }
    if (rest.len > 0) {
        const key = try fieldKey(rest);
        if (key.num == 2 and key.typ == typ_varint) {
            try slide(&rest, &n, key.len);
            const v = try uvarint(rest);
            try slide(&rest, &n, v.len);
            if (v.value > max_nanos) return error.Invalid;
            t.nsec = @intCast(v.value);
        }
    }
    return .{ .time = t, .n = n };
}

/// Decode a non-bare `time.Time` field value.
pub fn decodeTime(bz: []const u8, out: *Time) Error!usize {
    const buf = try decodeByteSlice(bz);
    const body = try decodeTimeBody(buf.bytes);
    out.* = body.time;
    return uvarintSize(buf.bytes.len) + body.n;
}

/// One exported struct field: amino field number, expected Typ3, unpacked-list flag.
pub const FieldSpec = struct { num: u32, typ: u3, list: bool = false };

/// Amino `decodeReflectBinaryStruct` body (bare). `ctx.decodeField(comptime i, bz)`
/// decodes field `i` (lists bare from the key, others from the value) and returns `n`.
pub fn decodeStructBody(comptime specs: []const FieldSpec, ctx: anytype, bz: []const u8) Error!usize {
    var rest = bz;
    var n: usize = 0;
    var last: u32 = 0;
    inline for (specs, 0..) |spec, i| {
        if (rest.len != 0) {
            if (spec.list) {
                try slide(&rest, &n, try ctx.decodeField(i, rest));
            } else {
                const key = try fieldKey(rest);
                if (spec.num >= key.num) {
                    if (key.num <= last) return error.Invalid;
                    last = key.num;
                    try slide(&rest, &n, key.len);
                    if (spec.num != key.num or spec.typ != key.typ) return error.Invalid;
                    try slide(&rest, &n, try ctx.decodeField(i, rest));
                }
            }
        }
    }
    while (rest.len > 0) {
        const key = try fieldKey(rest);
        try slide(&rest, &n, key.len);
        if (key.num <= last) return error.Invalid;
        last = key.num;
        try slide(&rest, &n, try consumeAny(key.typ, rest));
    }
    return n;
}

/// Decode a non-bare struct: length prefix, then `decodeStructBody`.
pub fn decodeStruct(comptime specs: []const FieldSpec, ctx: anytype, bz: []const u8) Error!usize {
    const buf = try decodeByteSlice(bz);
    return uvarintSize(buf.bytes.len) + try decodeStructBody(specs, ctx, buf.bytes);
}

/// Amino `decodeReflectBinarySlice` (bare, unpacked). `ctx.decodeElem(bz)` decodes one
/// non-nil element and returns `n`; `ctx.appendNil()` records a `0x00` (nil) element.
pub fn decodeList(field_num: u32, ctx: anytype, bz: []const u8) Error!usize {
    var rest = bz;
    var n: usize = 0;
    while (rest.len > 0) {
        const key = try fieldKey(rest);
        if (key.num < field_num) return error.Invalid;
        if (key.num > field_num) break;
        if (key.typ != typ_bytes) return error.Invalid;
        try slide(&rest, &n, key.len);
        if (rest.len > 0 and rest[0] == 0x00) {
            try slide(&rest, &n, 1);
            try ctx.appendNil();
            continue;
        }
        try slide(&rest, &n, try ctx.decodeElem(rest));
    }
    return n;
}

/// Append-only amino encoder over an arena-backed byte list.
pub const Encoder = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,

    /// Append raw bytes.
    pub fn raw(self: *Encoder, bytes: []const u8) Error!void {
        try self.list.appendSlice(self.gpa, bytes);
    }

    /// Append a uvarint.
    pub fn putUvarint(self: *Encoder, value: u64) Error!void {
        var v = value;
        while (v >= 0x80) : (v >>= 7) try self.list.append(self.gpa, @as(u8, @truncate(v)) | 0x80);
        try self.list.append(self.gpa, @truncate(v));
    }

    /// Append a field key.
    pub fn putKey(self: *Encoder, num: u32, typ: u3) Error!void {
        try self.putUvarint((@as(u64, num) << 3) | typ);
    }

    /// Append a uvarint-length-prefixed byte slice.
    pub fn putBytes(self: *Encoder, bytes: []const u8) Error!void {
        try self.putUvarint(bytes.len);
        try self.raw(bytes);
    }

    /// Varint field, omitted when zero.
    pub fn fieldUvarint(self: *Encoder, num: u32, value: u64) Error!void {
        if (value == 0) return;
        try self.putKey(num, typ_varint);
        try self.putUvarint(value);
    }

    /// Byte-slice or string field, omitted when empty.
    pub fn fieldBytes(self: *Encoder, num: u32, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        try self.putKey(num, typ_bytes);
        try self.putBytes(bytes);
    }

    /// `binary:"fixed64"` int64 field, omitted when zero.
    pub fn fieldFixed64(self: *Encoder, num: u32, value: i64) Error!void {
        if (value == 0) return;
        try self.putKey(num, typ_8byte);
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, @bitCast(value), .little);
        try self.raw(&buf);
    }

    /// Non-pointer struct field: amino rolls back the key when the body is empty.
    pub fn fieldStruct(self: *Encoder, num: u32, body: []const u8) Error!void {
        if (body.len == 0) return;
        try self.putKey(num, typ_bytes);
        try self.putBytes(body);
    }

    /// Amino `EncodeTime` body (no length prefix).
    pub fn timeBody(self: *Encoder, t: Time) Error!void {
        try self.fieldUvarint(1, @bitCast(t.sec));
        try self.fieldUvarint(2, t.nsec);
    }
};

test "uvarint matches Go binary.Uvarint" {
    try std.testing.expectEqual(@as(u64, 300), (try uvarint(&.{ 0xac, 0x02 })).value);
    try std.testing.expectEqual(@as(usize, 2), (try uvarint(&.{ 0x80, 0x00 })).len);
    try std.testing.expectError(error.Invalid, uvarint(&.{0x80}));
    try std.testing.expectError(error.Invalid, uvarint(&.{}));
    const max = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 };
    try std.testing.expectEqual(std.math.maxInt(u64), (try uvarint(&max)).value);
    const over = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02 };
    try std.testing.expectError(error.Invalid, uvarint(&over));
    const long = @as([10]u8, @splat(0x80)) ++ [_]u8{0x00};
    try std.testing.expectError(error.Invalid, uvarint(&long));
}

test "uvarintSize and byte slices" {
    try std.testing.expectEqual(@as(usize, 1), uvarintSize(0));
    try std.testing.expectEqual(@as(usize, 1), uvarintSize(127));
    try std.testing.expectEqual(@as(usize, 2), uvarintSize(128));
    try std.testing.expectEqual(@as(usize, 10), uvarintSize(std.math.maxInt(u64)));
    const ok = try decodeByteSlice(&.{ 0x02, 0xaa, 0xbb, 0xcc });
    try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, ok.bytes);
    try std.testing.expectEqual(@as(usize, 3), ok.n);
    try std.testing.expectError(error.Invalid, decodeByteSlice(&.{ 0x03, 0xaa }));
    const huge = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x80, 0x01 };
    try std.testing.expectError(error.Invalid, decodeByteSlice(&huge));
}

test "time decoding follows amino DecodeTime quirks" {
    const t = try decodeTimeBody(&.{ 0x08, 0x05, 0x10, 0x07 });
    try std.testing.expectEqual(@as(i64, 5), t.time.sec);
    try std.testing.expectEqual(@as(u32, 7), t.time.nsec);
    const only_nanos = try decodeTimeBody(&.{ 0x10, 0x07 });
    try std.testing.expectEqual(@as(i64, 0), only_nanos.time.sec);
    try std.testing.expectEqual(@as(usize, 2), only_nanos.n);
    const trailing = try decodeTimeBody(&.{ 0x08, 0x05, 0x18, 0x01 });
    try std.testing.expectEqual(@as(usize, 2), trailing.n);
    try std.testing.expectError(error.Invalid, decodeTimeBody(&.{ 0x18, 0x01 }));
    const big_nanos = [_]u8{ 0x10, 0x80, 0x94, 0xeb, 0xdc, 0x03 };
    try std.testing.expectError(error.Invalid, decodeTimeBody(&big_nanos));
}

test "encoder writes amino field encodings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var enc = Encoder{ .gpa = arena.allocator() };
    try enc.fieldUvarint(1, 0);
    try enc.fieldUvarint(2, 300);
    try enc.fieldBytes(3, "");
    try enc.fieldFixed64(4, -1);
    try enc.timeBody(.{ .sec = -1 });
    const ones: [9]u8 = @splat(0xff);
    const want = [_]u8{ 0x10, 0xac, 0x02, 0x21 } ++ ones[0..8].* ++ [_]u8{0x08} ++ ones ++ [_]u8{0x01};
    try std.testing.expectEqualSlices(u8, &want, enc.list.items);
}
