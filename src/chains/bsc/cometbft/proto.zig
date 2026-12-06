//! Protobuf wire-format reader that reproduces gogoproto generated `Unmarshal`
//! accept/reject behavior (greenfield-cometbft v1.3.2, cosmos/gogoproto v1.4.1):
//! varints of at most 10 bytes with high bits silently dropped, field numbers
//! truncated to `int32`, wire type 4 and field numbers <= 0 rejected, and
//! unknown fields skipped with `skipTypes` semantics (including groups).

const std = @import("std");

/// Every malformed encoding maps to this error.
pub const Error = error{Malformed};

/// Wire type of a varint field.
pub const wire_varint: u3 = 0;
/// Wire type of a length-delimited field.
pub const wire_bytes: u3 = 2;

/// A decoded field key.
pub const Key = struct {
    field: i32,
    wire: u3,
    start: usize,

    /// Reject a known field whose wire type differs from `wire`.
    pub fn expect(k: Key, wire: u3) Error!void {
        if (k.wire != wire) return error.Malformed;
    }
};

/// Zero-copy cursor over one protobuf message.
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    /// True once every byte of the message has been consumed.
    pub fn done(r: *const Reader) bool {
        return r.pos >= r.buf.len;
    }

    /// Read a varint of at most 10 bytes; bits above 64 are dropped like Go.
    pub fn varint(r: *Reader) Error!u64 {
        var value: u64 = 0;
        var shift: u7 = 0;
        while (shift < 64) : (shift += 7) {
            if (r.pos >= r.buf.len) return error.Malformed;
            const b = r.buf[r.pos];
            r.pos += 1;
            value |= @as(u64, b & 0x7f) << @as(u6, @intCast(shift));
            if (b < 0x80) return value;
        }
        return error.Malformed;
    }

    /// Read a field key; rejects end-group wire type and field numbers <= 0.
    pub fn key(r: *Reader) Error!Key {
        const start = r.pos;
        const wire = try r.varint();
        const field: i32 = @bitCast(@as(u32, @truncate(wire >> 3)));
        const wt: u3 = @truncate(wire);
        if (wt == 4) return error.Malformed;
        if (field <= 0) return error.Malformed;
        return .{ .field = field, .wire = wt, .start = start };
    }

    /// Read a length prefix and return the in-bounds payload slice.
    pub fn bytes(r: *Reader) Error![]const u8 {
        const n = try r.varint();
        if (n > std.math.maxInt(i64)) return error.Malformed;
        if (n > r.buf.len - r.pos) return error.Malformed;
        const len: usize = @intCast(n);
        const out = r.buf[r.pos..][0..len];
        r.pos += len;
        return out;
    }

    /// Read a varint field after checking its wire type.
    pub fn fieldVarint(r: *Reader, k: Key) Error!u64 {
        try k.expect(wire_varint);
        return r.varint();
    }

    /// Read a length-delimited field after checking its wire type.
    pub fn fieldBytes(r: *Reader, k: Key) Error![]const u8 {
        try k.expect(wire_bytes);
        return r.bytes();
    }

    fn advance(r: *Reader, n: usize) Error!void {
        if (n > r.buf.len - r.pos) return error.Malformed;
        r.pos += n;
    }

    /// Skip an unknown field starting at `k`, mirroring gogoproto `skipTypes`.
    pub fn skip(r: *Reader, k: Key) Error!void {
        r.pos = k.start;
        var depth: u64 = 0;
        while (r.pos < r.buf.len) {
            const wire = try r.varint();
            switch (@as(u3, @truncate(wire))) {
                0 => _ = try r.varint(),
                1 => try r.advance(8),
                2 => _ = try r.bytes(),
                3 => depth += 1,
                4 => {
                    if (depth == 0) return error.Malformed;
                    depth -= 1;
                },
                5 => try r.advance(4),
                else => return error.Malformed,
            }
            if (depth == 0) return;
        }
        return error.Malformed;
    }
};

const testing = std.testing;

test "proto varint accepts 10 bytes, drops high bits, rejects 11 bytes and truncation" {
    var ten = Reader{ .buf = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f } };
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), try ten.varint());
    try testing.expect(ten.done());

    var eleven = Reader{ .buf = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 } };
    try testing.expectError(error.Malformed, eleven.varint());

    var truncated = Reader{ .buf = &.{ 0x80, 0x80 } };
    try testing.expectError(error.Malformed, truncated.varint());

    var empty = Reader{ .buf = &.{} };
    try testing.expectError(error.Malformed, empty.varint());
}

test "proto key rejects field zero and end-group, truncates field number to int32" {
    var zero = Reader{ .buf = &.{0x02} };
    try testing.expectError(error.Malformed, zero.key());

    var end_group = Reader{ .buf = &.{0x0c} };
    try testing.expectError(error.Malformed, end_group.key());

    // wire = (2^32 + 1) << 3 | 2 decodes as field 1 after int32 truncation.
    var wrapped = Reader{ .buf = &.{ 0x8a, 0x80, 0x80, 0x80, 0x80, 0x01 } };
    const k = try wrapped.key();
    try testing.expectEqual(@as(i32, 1), k.field);
    try testing.expectEqual(@as(u3, 2), k.wire);

    // field number 2^31 is negative as int32 and rejected.
    var negative = Reader{ .buf = &.{ 0x80, 0x80, 0x80, 0x80, 0x40 } };
    try testing.expectError(error.Malformed, negative.key());
}

test "proto bytes rejects oversize and negative lengths" {
    var ok = Reader{ .buf = &.{ 0x02, 0xaa, 0xbb } };
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, try ok.bytes());

    var short = Reader{ .buf = &.{ 0x03, 0xaa, 0xbb } };
    try testing.expectError(error.Malformed, short.bytes());

    var negative = Reader{ .buf = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 } };
    try testing.expectError(error.Malformed, negative.bytes());
}

test "proto wrong wire type on known field is rejected" {
    var r = Reader{ .buf = &.{ 0x08, 0x01 } };
    const k = try r.key();
    try testing.expectError(error.Malformed, r.fieldBytes(k));
}

test "proto skip handles every wire type and nested groups" {
    // field 9 fixed64, field 9 fixed32, field 9 bytes, group{varint, group{}}, then field 1 varint.
    const buf = [_]u8{
        0x49, 1,    2,    3,    4,    5,    6,    7,    8,
        0x4d, 1,    2,    3,    4,    0x4a, 0x01, 0xff, 0x4b,
        0x08, 0x05, 0x53, 0x54, 0x4c, 0x08, 0x07,
    };
    var r = Reader{ .buf = &buf };
    var skipped: usize = 0;
    while (!r.done()) {
        const k = try r.key();
        if (k.field == 1) {
            try testing.expectEqual(@as(u64, 7), try r.fieldVarint(k));
            continue;
        }
        try r.skip(k);
        skipped += 1;
    }
    try testing.expectEqual(@as(usize, 4), skipped);
}

test "proto skip rejects unterminated groups, overruns and illegal wire types" {
    var open_group = Reader{ .buf = &.{ 0x4b, 0x08, 0x05 } };
    try testing.expectError(error.Malformed, open_group.skip(try open_group.key()));

    var fixed64 = Reader{ .buf = &.{ 0x49, 1, 2, 3 } };
    try testing.expectError(error.Malformed, fixed64.skip(try fixed64.key()));

    var fixed32 = Reader{ .buf = &.{ 0x4d, 1, 2, 3 } };
    try testing.expectError(error.Malformed, fixed32.skip(try fixed32.key()));

    var illegal = Reader{ .buf = &.{ 0x4e, 0x00 } };
    try testing.expectError(error.Malformed, illegal.skip(try illegal.key()));

    var stray_end = Reader{ .buf = &.{ 0x4b, 0x4c, 0x4c } };
    const k = try stray_end.key();
    try stray_end.skip(k);
    try testing.expectError(error.Malformed, stray_end.key());
}
