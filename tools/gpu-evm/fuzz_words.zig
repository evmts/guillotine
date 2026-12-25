//! Random words, sizes and addresses, biased to the values where EVM semantics change.
const std = @import("std");
const types = @import("types.zig");

const Random = std.Random;
const top: u256 = 1 << 255;

/// True with a probability of `n` in 256.
pub fn chance(r: Random, n: u16) bool {
    return r.int(u8) < n;
}

/// One element of a list that is not empty.
pub fn pick(r: Random, comptime T: type, items: []const T) T {
    return items[r.uintLessThan(usize, items.len)];
}

/// A 256-bit operand.
pub fn word(r: Random) u256 {
    return switch (r.uintLessThan(u8, 16)) {
        0 => 0,
        1 => 1,
        2 => @as(u256, std.math.maxInt(u256)) - r.uintLessThan(u8, 3),
        3 => top -% 2 +% r.uintLessThan(u8, 5),
        4 => @as(u256, 1) << r.int(u8),
        5 => (@as(u256, 1) << r.int(u8)) - 1,
        6 => 0 -% (@as(u256, 1) << r.int(u8)),
        7, 8 => limbs(r),
        9, 10 => r.uintLessThan(u16, 300),
        11 => r.uintLessThan(u8, 34),
        12 => r.int(u64),
        13 => r.int(u128),
        else => r.int(u256) >> r.int(u8),
    };
}

/// Every 32-bit limb is zero, all ones or random, to exercise carries.
fn limbs(r: Random) u256 {
    var l: [8]u32 = undefined;
    for (&l) |*limb| limb.* = switch (r.uintLessThan(u8, 4)) {
        0 => 0,
        1 => 0xffff_ffff,
        2 => r.uintLessThan(u32, 3),
        else => r.int(u32),
    };
    return @bitCast(l);
}

/// A byte length for memory, calldata, logs and return data.
pub fn length(r: Random) u32 {
    return switch (r.uintLessThan(u8, 12)) {
        0 => 0,
        1 => 1,
        2 => 31,
        3, 4, 5 => 32,
        6 => 33,
        7, 8 => 64,
        9 => 4 * r.uintLessThan(u32, 40),
        10 => r.uintLessThan(u32, 200),
        else => r.uintLessThan(u32, 700),
    };
}

/// A memory offset: mostly small and aligned.
pub fn offset(r: Random) u32 {
    return switch (r.uintLessThan(u8, 16)) {
        0...8 => 32 * r.uintLessThan(u32, 12),
        9...13 => r.uintLessThan(u32, 200),
        14 => r.uintLessThan(u32, 1500),
        else => r.uintLessThan(u32, 6000),
    };
}

/// An address with random bytes; some have the leading zeros of vanity addresses.
pub fn address(r: Random) types.Address {
    var out: types.Address = undefined;
    r.bytes(&out);
    if (chance(r, 20)) @memset(out[0..8], 0);
    if (chance(r, 10)) @memset(out[12..], 0);
    out[1] |= 1;
    return out;
}

/// An address whose value is `n`, for example a precompile.
pub fn numbered(n: u16) types.Address {
    var out: types.Address = @splat(0);
    std.mem.writeInt(u16, out[18..20], n, .big);
    return out;
}

/// The address as a stack word.
pub fn addressWord(value: types.Address) u256 {
    return std.mem.readInt(u160, &value, .big);
}

/// Random bytes, half of them zero, with ABI-like words in between.
pub fn bytes(r: Random, arena: std.mem.Allocator, len: usize) ![]u8 {
    const out = try arena.alloc(u8, len);
    var at: usize = 0;
    while (at < len) {
        var chunk: [32]u8 = undefined;
        std.mem.writeInt(u256, &chunk, word(r), .big);
        const n = @min(chunk.len, len - at);
        @memcpy(out[at..][0..n], chunk[0..n]);
        at += n;
    }
    return out;
}

test "words cover the edges and are reproducible" {
    var one: std.Random.DefaultPrng = .init(7);
    var two: std.Random.DefaultPrng = .init(7);
    var zero = false;
    var max = false;
    var sign = false;
    for (0..2000) |_| {
        const value = word(one.random());
        try std.testing.expectEqual(value, word(two.random()));
        zero = zero or value == 0;
        max = max or value == std.math.maxInt(u256);
        sign = sign or value == top;
    }
    try std.testing.expect(zero and max and sign);
}
