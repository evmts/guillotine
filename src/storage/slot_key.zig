//! Key of one storage slot, `(address, slot number)`, shared by every table that
//! is keyed by a slot: the database's slot stores, the access list's warm slots
//! and the journal's original-value index.
//!
//! The slot number is stored under-aligned, so the key has no padding: 52 bytes
//! for a 256-bit slot number instead of the 64 a naturally aligned `u256` forces.
//! With no padding, two keys are equal exactly when their bytes are equal, and
//! `eql` compares them as machine words without a branch per field.

const std = @import("std");
const slot_hash = @import("slot_hash.zig");

/// Most a slot key is aligned to: enough for word-sized loads, small enough
/// that a 20-byte address followed by an integer leaves no padding.
pub const key_alignment = 4;

/// Alignment of a slot number of type `Word` inside a padding-free key.
pub fn wordAlignment(comptime Word: type) comptime_int {
    if (@typeInfo(Word) != .int or @bitSizeOf(Word) != 8 * @sizeOf(Word)) {
        @compileError("slot numbers must be integers that fill their bytes");
    }
    return @min(key_alignment, @alignOf(Word));
}

/// True when the `size` bytes at `left` and `right` are the same. Compares
/// non-overlapping machine words and branches once; `size` must be at least eight.
/// Using non-overlapping trailing loads (`u64 + u64 + u32` for 20-byte addresses)
/// avoids store-to-load forwarding stalls when callers pass stack-assembled keys.
pub inline fn bytesEqual(comptime size: usize, left: *const [size]u8, right: *const [size]u8) bool {
    var difference: u64 = 0;
    comptime var offset = 0;
    inline while (offset + 8 <= size) : (offset += 8) {
        difference |= readWord(size, left, offset) ^ readWord(size, right, offset);
    }
    if (comptime offset + 4 <= size) {
        difference |= @as(u64, std.mem.readInt(u32, left[offset..][0..4], .little) ^ std.mem.readInt(u32, right[offset..][0..4], .little));
        offset += 4;
    }
    if (comptime offset + 2 <= size) {
        difference |= @as(u64, std.mem.readInt(u16, left[offset..][0..2], .little) ^ std.mem.readInt(u16, right[offset..][0..2], .little));
        offset += 2;
    }
    if (comptime offset < size) {
        difference |= @as(u64, left[offset] ^ right[offset]);
    }
    return difference == 0;
}

inline fn readWord(comptime size: usize, bytes: *const [size]u8, comptime offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

/// Slot key for slot numbers of type `Word`.
/// Placing `key` at offset 0 (`align(wordAlignment(Word))`) before the 20-byte
/// `address` keeps the 52-byte padding-free layout while avoiding overlapping
/// stack-spill store-forwarding stalls during equality checks.
pub fn SlotKeyOf(comptime Word: type) type {
    return struct {
        key: Word align(wordAlignment(Word)),
        address: [20]u8,

        const Self = @This();

        /// Bytes of a key. Every one of them is part of `key` or `address`.
        pub const size = 20 + @sizeOf(Word);

        comptime {
            if (@sizeOf(Self) != size) @compileError("slot key has padding");
        }

        pub fn init(address: [20]u8, key: Word) Self {
            return .{ .key = key, .address = address };
        }

        /// True when both keys name the same slot of the same address.
        pub inline fn eql(a: Self, b: Self) bool {
            if (a.key != b.key) return false;
            const a0 = std.mem.readInt(u64, a.address[0..8], .little);
            const b0 = std.mem.readInt(u64, b.address[0..8], .little);
            const a1 = std.mem.readInt(u64, a.address[8..16], .little);
            const b1 = std.mem.readInt(u64, b.address[8..16], .little);
            const a2 = std.mem.readInt(u32, a.address[16..20], .little);
            const b2 = std.mem.readInt(u32, b.address[16..20], .little);
            return ((a0 ^ b0) | (a1 ^ b1) | (a2 ^ b2)) == 0;
        }

        /// The shared `slot_hash` of the slot.
        pub fn hash(self: Self) u64 {
            return slot_hash.hash(self.address, self.key);
        }
    };
}

/// Key of a slot with a 256-bit slot number: 52 bytes.
pub const SlotKey = SlotKeyOf(u256);

comptime {
    if (@sizeOf(SlotKey) != 52) @compileError("SlotKey must be 52 bytes");
    if (@alignOf(SlotKey) != 4) @compileError("SlotKey must be 4-byte aligned");
    if (@sizeOf(SlotKeyOf(u128)) != 36) @compileError("128-bit slot key must be 36 bytes");
    if (@sizeOf(SlotKeyOf(u64)) != 28) @compileError("64-bit slot key must be 28 bytes");
}

const testing = std.testing;

test "SlotKey distinguishes every address byte" {
    const base = SlotKey.init(@splat(0), 0);
    try testing.expect(base.eql(base));
    for (0..20) |index| {
        for ([_]u8{ 0x01, 0x80, 0xff }) |byte| {
            var address: [20]u8 = @splat(0);
            address[index] = byte;
            const other = SlotKey.init(address, 0);
            try testing.expect(!base.eql(other));
            try testing.expect(!other.eql(base));
            try testing.expect(other.eql(SlotKey.init(address, 0)));
            try testing.expect(base.hash() != other.hash());
        }
    }
}

test "SlotKey distinguishes every slot bit" {
    const address: [20]u8 = @splat(0xA1);
    const base = SlotKey.init(address, 0);
    for (0..256) |bit| {
        const other = SlotKey.init(address, @as(u256, 1) << @intCast(bit));
        try testing.expect(!base.eql(other));
        try testing.expect(!other.eql(base));
        try testing.expect(other.eql(SlotKey.init(address, @as(u256, 1) << @intCast(bit))));
        try testing.expect(base.hash() != other.hash());
    }
}

test "SlotKey distinguishes each 64-bit limb and the address tail" {
    const address: [20]u8 = @splat(0x33);
    const full = std.math.maxInt(u64);
    const base = SlotKey.init(address, 0);
    for (0..4) |limb| {
        const other = SlotKey.init(address, @as(u256, full) << @intCast(limb * 64));
        try testing.expect(!base.eql(other));
        try testing.expect(base.hash() != other.hash());
    }
    // The last four address bytes are compared by the overlapping final word.
    for (16..20) |index| {
        var changed = address;
        changed[index] ^= 0x10;
        try testing.expect(!base.eql(SlotKey.init(changed, 0)));
    }
}

test "SlotKey equality agrees with field-wise comparison on random keys" {
    var prng = std.Random.DefaultPrng.init(0x51074b65);
    const random = prng.random();
    for (0..4096) |round| {
        var address: [20]u8 = undefined;
        random.bytes(&address);
        const key = random.int(u256);
        const a = SlotKey.init(address, key);
        var other_address = address;
        var other_key = key;
        // Half the rounds compare a key with a one-bit neighbour.
        if (round % 2 == 0) {
            const bit = random.uintLessThan(usize, 160 + 256);
            if (bit < 160) {
                other_address[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            } else {
                other_key ^= @as(u256, 1) << @intCast(bit - 160);
            }
        }
        const b = SlotKey.init(other_address, other_key);
        const expected = key == other_key and std.mem.eql(u8, &address, &other_address);
        try testing.expectEqual(expected, a.eql(b));
        try testing.expectEqual(expected, b.eql(a));
        if (expected) try testing.expectEqual(a.hash(), b.hash());
    }
}

test "bytesEqual finds a difference in every byte of every tested size" {
    inline for (.{ 8, 9, 15, 16, 21, 28, 36, 52 }) |size| {
        const left: [size]u8 = @splat(0x5c);
        try testing.expect(bytesEqual(size, &left, &left));
        for (0..size) |index| {
            var right = left;
            right[index] ^= 0x01;
            try testing.expect(!bytesEqual(size, &left, &right));
            try testing.expect(!bytesEqual(size, &right, &left));
        }
    }
}

test "SlotKey fields round-trip through the packed layout" {
    var address: [20]u8 = undefined;
    for (&address, 0..) |*byte, index| byte.* = @intCast(index + 1);
    const key = SlotKey.init(address, std.math.maxInt(u256) - 5);
    try testing.expectEqualSlices(u8, &address, &key.address);
    try testing.expectEqual(std.math.maxInt(u256) - 5, key.key);
    try testing.expectEqual(slot_hash.hash(address, std.math.maxInt(u256) - 5), key.hash());

    // Keys in an array sit 52 bytes apart and keep their values.
    var keys: [5]SlotKey = undefined;
    for (&keys, 0..) |*slot, index| slot.* = SlotKey.init(address, @as(u256, index) << 200);
    for (keys, 0..) |slot, index| try testing.expectEqual(@as(u256, index) << 200, slot.key);
    try testing.expectEqual(@as(usize, 52), @intFromPtr(&keys[1]) - @intFromPtr(&keys[0]));
}

test "SlotKeyOf narrower slot numbers compare and hash like the wide key" {
    inline for (.{ u64, u128 }) |Word| {
        const Key = SlotKeyOf(Word);
        const address: [20]u8 = @splat(0x07);
        const base = Key.init(address, 0);
        for (0..@typeInfo(Word).int.bits) |bit| {
            const other = Key.init(address, @as(Word, 1) << @intCast(bit));
            try testing.expect(!base.eql(other));
            try testing.expect(other.eql(other));
        }
        for (0..20) |index| {
            var changed = address;
            changed[index] ^= 0x40;
            try testing.expect(!base.eql(Key.init(changed, 0)));
        }
        try testing.expectEqual(slot_hash.hash(address, 9), Key.init(address, 9).hash());
    }
}
