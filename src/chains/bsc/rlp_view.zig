//! Zero-copy strict RLP reader with go-ethereum `rlp` canonical-encoding rules.
//!
//! Every accepted item re-encodes to exactly its input bytes: sizes use the shortest
//! form, single bytes below `0x80` encode as themselves, and integers carry no
//! leading zero byte. `Item.raw` can therefore be spliced into a new list unchanged.

const std = @import("std");

pub const Error = error{InvalidRlp};

/// One decoded RLP item viewing the input buffer.
pub const Item = struct {
    is_list: bool,
    /// String content or concatenated list items.
    payload: []const u8,
    /// Complete encoding of the item (header and payload).
    raw: []const u8,

    /// Byte-string content (`[]byte`).
    pub fn bytes(self: Item) Error![]const u8 {
        if (self.is_list) return error.InvalidRlp;
        return self.payload;
    }

    /// Fixed-size byte array (`common.Hash`, `common.Address`, `Bloom`, `BlockNonce`).
    pub fn fixed(self: Item, comptime n: usize) Error!*const [n]u8 {
        if (self.is_list or self.payload.len != n) return error.InvalidRlp;
        return self.payload[0..n];
    }

    /// Canonical big-endian integer of any length (`*big.Int`).
    pub fn bigInt(self: Item) Error![]const u8 {
        if (self.is_list) return error.InvalidRlp;
        if (self.payload.len > 0 and self.payload[0] == 0) return error.InvalidRlp;
        return self.payload;
    }

    /// Canonical integer that fits `uint64`.
    pub fn uint64(self: Item) Error!u64 {
        const digits = try self.bigInt();
        if (digits.len > 8) return error.InvalidRlp;
        var value: u64 = 0;
        for (digits) |digit| value = (value << 8) | digit;
        return value;
    }
};

/// Result of reading one item from the front of a buffer.
pub const Read = struct {
    item: Item,
    rest: []const u8,
};

fn readLongSize(buf: []const u8, size_len: usize) Error!usize {
    if (buf.len < 1 + size_len) return error.InvalidRlp;
    const digits = buf[1 .. 1 + size_len];
    if (digits[0] == 0) return error.InvalidRlp;
    var size: u64 = 0;
    for (digits) |digit| size = (size << 8) | digit;
    if (size < 56) return error.InvalidRlp;
    return std.math.cast(usize, size) orelse error.InvalidRlp;
}

fn slice(buf: []const u8, header: usize, size: usize, is_list: bool) Error!Read {
    const end = std.math.add(usize, header, size) catch return error.InvalidRlp;
    if (end > buf.len) return error.InvalidRlp;
    return .{
        .item = .{ .is_list = is_list, .payload = buf[header..end], .raw = buf[0..end] },
        .rest = buf[end..],
    };
}

/// Read one canonical item from the front of `buf`.
pub fn readItem(buf: []const u8) Error!Read {
    if (buf.len == 0) return error.InvalidRlp;
    const tag = buf[0];
    if (tag < 0x80) return slice(buf, 0, 1, false);
    if (tag < 0xb8) {
        const size: usize = tag - 0x80;
        const read = try slice(buf, 1, size, false);
        if (size == 1 and read.item.payload[0] < 0x80) return error.InvalidRlp;
        return read;
    }
    if (tag < 0xc0) {
        const size_len: usize = tag - 0xb7;
        return slice(buf, 1 + size_len, try readLongSize(buf, size_len), false);
    }
    if (tag < 0xf8) return slice(buf, 1, tag - 0xc0, true);
    const size_len: usize = tag - 0xf7;
    return slice(buf, 1 + size_len, try readLongSize(buf, size_len), true);
}

/// Decode `buf` as exactly one item with no trailing bytes (`rlp.DecodeBytes`).
pub fn decodeExact(buf: []const u8) Error!Item {
    const read = try readItem(buf);
    if (read.rest.len != 0) return error.InvalidRlp;
    return read.item;
}

/// Split a list into at most `out.len` items; returns the item count.
/// Fails with `error.InvalidRlp` when `list` is a string or holds more items than `out`.
pub fn listItems(list: Item, out: []Item) Error!usize {
    if (!list.is_list) return error.InvalidRlp;
    var rest = list.payload;
    var count: usize = 0;
    while (rest.len > 0) : (count += 1) {
        if (count == out.len) return error.InvalidRlp;
        const read = try readItem(rest);
        out[count] = read.item;
        rest = read.rest;
    }
    return count;
}

/// Bytes of the RLP header for a payload of `size` bytes (string or list long/short form).
pub fn headerLen(size: usize) usize {
    if (size < 56) return 1;
    var n: usize = 0;
    var rem = size;
    while (rem > 0) : (rem >>= 8) n += 1;
    return 1 + n;
}

/// Write the RLP header of a list (`is_list`) or string whose payload is `size` bytes.
/// Callers encoding a 1-byte string below `0x80` must emit the byte itself instead.
pub fn writeHeader(out: *[9]u8, size: usize, is_list: bool) []const u8 {
    const short: u8 = if (is_list) 0xc0 else 0x80;
    if (size < 56) {
        out[0] = short + @as(u8, @intCast(size));
        return out[0..1];
    }
    const n = headerLen(size) - 1;
    out[0] = short + 55 + @as(u8, @intCast(n));
    var i: usize = 0;
    while (i < n) : (i += 1) out[1 + i] = @truncate(size >> @intCast(8 * (n - 1 - i)));
    return out[0 .. 1 + n];
}

const testing = std.testing;

test "readItem decodes canonical strings and lists and rejects non-canonical forms" {
    const single = try decodeExact(&.{0x7f});
    try testing.expectEqualSlices(u8, &.{0x7f}, try single.bytes());
    const empty = try decodeExact(&.{0x80});
    try testing.expectEqual(@as(usize, 0), (try empty.bytes()).len);
    try testing.expectEqual(@as(u64, 0), try empty.uint64());
    try testing.expectEqual(@as(u64, 0x0400), try (try decodeExact(&.{ 0x82, 0x04, 0x00 })).uint64());

    try testing.expectError(error.InvalidRlp, decodeExact(&.{}));
    try testing.expectError(error.InvalidRlp, decodeExact(&.{ 0x81, 0x05 }));
    try testing.expectError(error.InvalidRlp, decodeExact(&.{ 0x82, 0x01 }));
    try testing.expectError(error.InvalidRlp, decodeExact(&.{ 0x80, 0x00 }));
    try testing.expectError(error.InvalidRlp, decodeExact(&.{ 0xb8, 0x01, 0xff }));
    try testing.expectError(error.InvalidRlp, decodeExact(&.{ 0xb9, 0x00, 0x38 }));
    try testing.expectError(error.InvalidRlp, decodeExact(&.{ 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }));
    try testing.expectError(error.InvalidRlp, (try decodeExact(&.{0x00})).uint64());
    try testing.expectError(error.InvalidRlp, (try decodeExact(&.{ 0x82, 0x00, 0x01 })).bigInt());
    try testing.expectError(error.InvalidRlp, (try decodeExact(&.{ 0x89, 1, 2, 3, 4, 5, 6, 7, 8, 9 })).uint64());
    try testing.expectError(error.InvalidRlp, (try decodeExact(&.{0xc0})).bytes());
    try testing.expectError(error.InvalidRlp, (try decodeExact(&.{ 0x82, 1, 2 })).fixed(3));
}

test "listItems splits lists and enforces the item bound" {
    const list = try decodeExact(&.{ 0xc4, 0x01, 0x80, 0xc1, 0x02 });
    var items: [3]Item = undefined;
    try testing.expectEqual(@as(usize, 3), try listItems(list, &items));
    try testing.expectEqualSlices(u8, &.{0x01}, items[0].raw);
    try testing.expect(items[2].is_list);
    var small: [2]Item = undefined;
    try testing.expectError(error.InvalidRlp, listItems(list, &small));
    try testing.expectError(error.InvalidRlp, listItems(items[0], &items));
    // An inner item running past the list end is rejected.
    try testing.expectError(error.InvalidRlp, listItems(try decodeExact(&.{ 0xc2, 0x82, 0x01 }), &items));
}

test "writeHeader emits shortest-form headers" {
    var buf: [9]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{0xc0}, writeHeader(&buf, 0, true));
    try testing.expectEqualSlices(u8, &.{0xb7}, writeHeader(&buf, 55, false));
    try testing.expectEqualSlices(u8, &.{ 0xb8, 0x38 }, writeHeader(&buf, 56, false));
    try testing.expectEqualSlices(u8, &.{ 0xf9, 0x02, 0x00 }, writeHeader(&buf, 512, true));
    try testing.expectEqual(@as(usize, 3), headerLen(512));
}
