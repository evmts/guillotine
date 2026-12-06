//! Allocation-free RLP encoding straight into a Keccak-256 hasher.
//!
//! Tempo signing hashes are `keccak256(type_byte ++ rlp_list(fields))`. Lengths are
//! computed first, then every item streams into the hasher, so hashing a
//! transaction needs no buffer for its calldata.

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;
pub const Keccak256 = std.crypto.hash.sha3.Keccak256;

fn intByteLen(value: u256) usize {
    return (256 - @as(usize, @clz(value)) + 7) / 8;
}

fn headerLen(payload_len: usize) usize {
    return if (payload_len < 56) 1 else 1 + intByteLen(payload_len);
}

/// Encoded size of an unsigned integer (minimal big-endian, zero is the empty string).
pub fn uintLen(value: u256) usize {
    if (value < 0x80) return 1;
    return 1 + intByteLen(value);
}

/// Encoded size of a byte string.
pub fn bytesLen(data: []const u8) usize {
    if (data.len == 1 and data[0] < 0x80) return 1;
    return headerLen(data.len) + data.len;
}

/// Encoded size of a list whose items total `payload_len` bytes.
pub fn listLen(payload_len: usize) usize {
    return headerLen(payload_len) + payload_len;
}

pub const ADDRESS_LEN: usize = 21;
pub const EMPTY_LEN: usize = 1;

/// Streaming RLP writer over a Keccak-256 state.
pub const Writer = struct {
    hasher: Keccak256 = Keccak256.init(.{}),

    fn header(self: *Writer, short_base: u8, payload_len: usize) void {
        if (payload_len < 56) {
            self.hasher.update(&[_]u8{short_base + @as(u8, @intCast(payload_len))});
            return;
        }
        var buf: [32]u8 = undefined;
        std.mem.writeInt(u256, &buf, payload_len, .big);
        const len = intByteLen(payload_len);
        self.hasher.update(&[_]u8{short_base + 55 + @as(u8, @intCast(len))});
        self.hasher.update(buf[32 - len ..]);
    }

    pub fn raw(self: *Writer, data: []const u8) void {
        self.hasher.update(data);
    }

    pub fn uint(self: *Writer, value: u256) void {
        if (value == 0) return self.hasher.update(&[_]u8{0x80});
        var buf: [32]u8 = undefined;
        std.mem.writeInt(u256, &buf, value, .big);
        self.bytes(buf[32 - intByteLen(value) ..]);
    }

    pub fn bytes(self: *Writer, data: []const u8) void {
        if (data.len == 1 and data[0] < 0x80) return self.hasher.update(data);
        self.header(0x80, data.len);
        self.hasher.update(data);
    }

    pub fn address(self: *Writer, value: Address) void {
        self.bytes(&value.bytes);
    }

    /// The empty string: an absent optional or a CREATE target.
    pub fn empty(self: *Writer) void {
        self.hasher.update(&[_]u8{0x80});
    }

    pub fn listHeader(self: *Writer, payload_len: usize) void {
        self.header(0xc0, payload_len);
    }

    pub fn finish(self: *Writer) [32]u8 {
        var out: [32]u8 = undefined;
        self.hasher.final(&out);
        return out;
    }
};

const testing = std.testing;

fn hashOf(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Keccak256.hash(data, &out, .{});
    return out;
}

test "RLP writer matches the canonical encodings" {
    // The classic examples: "dog", ["cat", "dog"], 0, 15, 1024, the empty list.
    var w = Writer{};
    w.bytes("dog");
    try testing.expectEqual(hashOf(&.{ 0x83, 'd', 'o', 'g' }), w.finish());
    try testing.expectEqual(@as(usize, 4), bytesLen("dog"));

    w = Writer{};
    w.listHeader(bytesLen("cat") + bytesLen("dog"));
    w.bytes("cat");
    w.bytes("dog");
    try testing.expectEqual(hashOf(&.{ 0xc8, 0x83, 'c', 'a', 't', 0x83, 'd', 'o', 'g' }), w.finish());
    try testing.expectEqual(@as(usize, 9), listLen(8));

    w = Writer{};
    w.uint(0);
    w.uint(15);
    w.uint(1024);
    w.listHeader(0);
    w.empty();
    try testing.expectEqual(hashOf(&.{ 0x80, 0x0f, 0x82, 0x04, 0x00, 0xc0, 0x80 }), w.finish());
    try testing.expectEqual(@as(usize, 1), uintLen(0));
    try testing.expectEqual(@as(usize, 1), uintLen(0x7f));
    try testing.expectEqual(@as(usize, 2), uintLen(0x80));
    try testing.expectEqual(@as(usize, 3), uintLen(1024));
    try testing.expectEqual(@as(usize, 33), uintLen(std.math.maxInt(u256)));

    // A 56-byte string takes the long form: 0xb8, 56, payload.
    const long: [56]u8 = @splat(0xaa);
    w = Writer{};
    w.bytes(&long);
    try testing.expectEqual(hashOf(&([_]u8{ 0xb8, 56 } ++ long)), w.finish());
    try testing.expectEqual(@as(usize, 58), bytesLen(&long));
    try testing.expectEqual(@as(usize, 1), bytesLen(&.{0x7f}));
    try testing.expectEqual(@as(usize, 2), bytesLen(&.{0x80}));

    w = Writer{};
    w.address(Address.fromU256(1));
    w.raw(&.{0x76});
    var expected: [22]u8 = @splat(0);
    expected[0] = 0x94;
    expected[20] = 1;
    expected[21] = 0x76;
    try testing.expectEqual(hashOf(&expected), w.finish());
}
