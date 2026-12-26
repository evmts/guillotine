//! ABI encoding of calls. Every argument is a word; the caller lays out dynamic arguments itself.
const std = @import("std");

/// First four bytes of keccak256(signature).
pub fn selector(comptime signature: []const u8) [4]u8 {
    return comptime blk: {
        @setEvalBranchQuota(200_000);
        var out: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(signature, &out, .{});
        break :blk out[0..4].*;
    };
}

/// Selector followed by the words.
pub fn call(arena: std.mem.Allocator, comptime signature: []const u8, words: []const u256) ![]u8 {
    const out = try arena.alloc(u8, 4 + 32 * words.len);
    out[0..4].* = comptime selector(signature);
    write(out[4..], words);
    return out;
}

/// Code followed by the words: a creation transaction with constructor arguments.
pub fn create(arena: std.mem.Allocator, code: []const u8, words: []const u256) ![]u8 {
    const out = try arena.alloc(u8, code.len + 32 * words.len);
    @memcpy(out[0..code.len], code);
    write(out[code.len..], words);
    return out;
}

/// keccak256(abi.encode(words...)).
pub fn hash(comptime count: usize, words: [count]u256) u256 {
    var bytes: [32 * count]u8 = undefined;
    write(&bytes, &words);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&bytes, &out, .{});
    return std.mem.readInt(u256, &out, .big);
}

fn write(out: []u8, words: []const u256) void {
    for (words, 0..) |word, i| std.mem.writeInt(u256, out[32 * i ..][0..32], word, .big);
}

test "selectors and words follow the contract ABI" {
    try std.testing.expectEqual([4]u8{ 0xa9, 0x05, 0x9c, 0xbb }, selector("transfer(address,uint256)"));
    const data = try call(std.testing.allocator, "approve(address,uint256)", &.{ 1, 2 });
    defer std.testing.allocator.free(data);
    try std.testing.expectEqual(@as(usize, 68), data.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x09, 0x5e, 0xa7, 0xb3 }, data[0..4]);
    try std.testing.expectEqual(@as(u8, 1), data[35]);
    try std.testing.expectEqual(@as(u8, 2), data[67]);
}
