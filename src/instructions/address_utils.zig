//! Fast conversions between 20-byte `Address` values and 256-bit EVM stack words.
const std = @import("std");
const Address = @import("voltaire").Address;

/// Convert Address to WordType (zero-extended to word size)
pub fn toWord(comptime WordType: type, addr: Address) WordType {
    // Three big-endian limb loads (4 + 8 + 8 bytes) instead of a 20-step shift chain:
    // LLVM lowers these to byte-swapped loads, where the u256 loop becomes byte shuffling.
    const bytes = &addr.bytes;
    const high: u256 = std.mem.readInt(u32, bytes[0..4], .big);
    const middle: u256 = std.mem.readInt(u64, bytes[4..12], .big);
    const low: u256 = std.mem.readInt(u64, bytes[12..20], .big);
    const value = (high << 128) | (middle << 64) | low;
    return @as(WordType, @truncate(value));
}

/// Convert WordType to Address (lower 160 bits)
pub inline fn fromWord(comptime WordType: type, value: WordType) Address {
    // Three big-endian limb writes matching the `[0..8], [8..16], [16..20]`
    // (`u64 + u64 + u32`) load layout of `slot_key.bytesEqual`, `Database.codeSetIndex`,
    // and `AccessList`/`Database` hashers: eliminates both LLVM's 16-lane NEON
    // `str q0` lowering and partial-width store-to-load forwarding stalls.
    const value_u256: u256 = if (@bitSizeOf(WordType) < 256) @as(u256, value) else value;
    var addr_bytes: [20]u8 = undefined;
    std.mem.writeInt(u64, addr_bytes[0..8], @truncate(value_u256 >> 96), .big);
    std.mem.writeInt(u64, addr_bytes[8..16], @truncate(value_u256 >> 32), .big);
    std.mem.writeInt(u32, addr_bytes[16..20], @truncate(value_u256), .big);
    return Address{ .bytes = addr_bytes };
}

test "address_utils round-trip and upper-bit truncation" {
    const addr = Address{ .bytes = .{
        0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x11, 0x22,
        0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc,
    } };
    const word = toWord(u256, addr);
    try std.testing.expectEqualSlices(u8, &addr.bytes, &fromWord(u256, word).bytes);

    // Upper 96 bits above 160 must be ignored by fromWord.
    const polluted = word | (@as(u256, 0xdeadbeef) << 160);
    try std.testing.expectEqualSlices(u8, &addr.bytes, &fromWord(u256, polluted).bytes);
}

test "address_utils Wave 8: seeded fuzz fromWord against writeInt(u160) and toWord round-trip" {
    var prng = std.Random.DefaultPrng.init(0x5761_7665_385F_4144);
    const rng = prng.random();
    for (0..2048) |_| {
        const w = rng.int(u256);
        const fast = fromWord(u256, w);
        var ref_bytes: [20]u8 = undefined;
        std.mem.writeInt(u160, &ref_bytes, @truncate(w), .big);
        try std.testing.expectEqualSlices(u8, &ref_bytes, &fast.bytes);
        try std.testing.expectEqual(@as(u256, @as(u160, @truncate(w))), toWord(u256, fast));
    }
}
