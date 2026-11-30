//! Solidity ABI encoding, decoding, and comptime selector helpers for Arbitrum precompiles.
//!
//! Every decoding helper checks slice bounds and integer overflow before slicing so malformed
//! calldata returns a clean error / null rather than crashing.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;

/// Compute a 4-byte Solidity function selector from its canonical signature at comptime.
pub fn selector(comptime signature: []const u8) [4]u8 {
    const hash = comptime comptimeKeccak256(signature);
    return hash[0..4].*;
}

/// Keccak256 of a comptime-known string. One Keccak-f permutation exceeds the default
/// 1000 backward branches, so the quota is raised for this evaluation.
fn comptimeKeccak256(comptime bytes: []const u8) [32]u8 {
    @setEvalBranchQuota(1_000_000);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &hash, .{});
    return hash;
}

/// Compute a 32-byte event topic0 hash (big-endian u256) from its canonical signature at comptime.
pub fn eventTopic(comptime signature: []const u8) u256 {
    const hash = comptime comptimeKeccak256(signature);
    return comptime std.mem.readInt(u256, &hash, .big);
}

/// Compute a 32-byte Keccak256 hash of `bytes` at runtime.
pub fn keccak256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
    return out;
}

/// Convert a 32-byte big-endian hash to a u256 topic value.
pub fn bytes32ToU256(value: [32]u8) u256 {
    return std.mem.readInt(u256, &value, .big);
}

/// Extract the leading 4-byte selector if calldata has at least 4 bytes.
pub fn readSelector(input: []const u8) ?[4]u8 {
    if (input.len < 4) return null;
    return input[0..4].*;
}

/// Read the 32-byte big-endian word at `word_index` from ABI arguments (after the 4-byte selector).
pub fn readWord(args: []const u8, word_index: usize) ?u256 {
    const start = std.math.mul(usize, word_index, 32) catch return null;
    const end = std.math.add(usize, start, 32) catch return null;
    if (end > args.len) return null;
    return std.mem.readInt(u256, args[start..end][0..32], .big);
}

/// Read a 32-byte fixed value (`bytes32`) at `word_index` from ABI arguments.
pub fn readBytes32(args: []const u8, word_index: usize) ?[32]u8 {
    const start = std.math.mul(usize, word_index, 32) catch return null;
    const end = std.math.add(usize, start, 32) catch return null;
    if (end > args.len) return null;
    return args[start..end][0..32].*;
}

/// Read an ABI-encoded `address` (low 20 bytes of the 32-byte word) at `word_index`.
pub fn readAddress(args: []const u8, word_index: usize) ?Address {
    const raw = readBytes32(args, word_index) orelse return null;
    return Address{ .bytes = raw[12..32].* };
}

/// Read an ABI-encoded `u64` at `word_index`, rejecting values above `maxInt(u64)`.
pub fn readU64(args: []const u8, word_index: usize) ?u64 {
    const word = readWord(args, word_index) orelse return null;
    return std.math.cast(u64, word);
}

/// Read an ABI-encoded dynamic `bytes` parameter whose offset sits at `head_word_index`.
pub fn readDynamicBytes(args: []const u8, head_word_index: usize) ?[]const u8 {
    const offset_u256 = readWord(args, head_word_index) orelse return null;
    const offset = std.math.cast(usize, offset_u256) orelse return null;
    const len_end = std.math.add(usize, offset, 32) catch return null;
    if (len_end > args.len) return null;
    const len_u256 = std.mem.readInt(u256, args[offset..len_end][0..32], .big);
    const len = std.math.cast(usize, len_u256) orelse return null;
    const data_end = std.math.add(usize, len_end, len) catch return null;
    if (data_end > args.len) return null;
    return args[len_end..data_end];
}

/// Round `len` up to the next 32-byte ABI word boundary.
pub fn pad32(len: usize) error{Overflow}!usize {
    const rem = len % 32;
    if (rem == 0) return len;
    return std.math.add(usize, len, 32 - rem);
}

/// Write a single big-endian u256 word into `dest[0..32]`.
pub fn writeWord(dest: *[32]u8, value: u256) void {
    std.mem.writeInt(u256, dest, value, .big);
}

/// Encode a slice of u256 words into an allocated ABI buffer.
pub fn encodeWords(allocator: std.mem.Allocator, words: []const u256) error{OutOfMemory}![]u8 {
    const total = words.len * 32;
    const out = try allocator.alloc(u8, total);
    for (words, 0..) |word, i| {
        writeWord(out[i * 32 ..][0..32], word);
    }
    return out;
}

/// Encode a single `u256` word.
pub fn encodeU256(allocator: std.mem.Allocator, value: u256) error{OutOfMemory}![]u8 {
    return encodeWords(allocator, &.{value});
}

/// Encode a single `bool` word (0 or 1).
pub fn encodeBool(allocator: std.mem.Allocator, value: bool) error{OutOfMemory}![]u8 {
    return encodeU256(allocator, if (value) 1 else 0);
}

/// Encode a single `address` word.
pub fn encodeAddress(allocator: std.mem.Allocator, addr: Address) error{OutOfMemory}![]u8 {
    return encodeU256(allocator, addr.toU256());
}

/// Encode a single `bytes32` word.
pub fn encodeBytes32(allocator: std.mem.Allocator, value: [32]u8) error{OutOfMemory}![]u8 {
    const out = try allocator.alloc(u8, 32);
    @memcpy(out, &value);
    return out;
}

/// Encode a single dynamic `bytes` return value: `offset(32) || length || padded_data`.
pub fn encodeDynamicBytes(allocator: std.mem.Allocator, data: []const u8) error{ OutOfMemory, Overflow }![]u8 {
    const padded = try pad32(data.len);
    const total = try std.math.add(usize, 64, padded);
    const out = try allocator.alloc(u8, total);
    @memset(out, 0);
    writeWord(out[0..32], 32);
    writeWord(out[32..64], data.len);
    @memcpy(out[64 .. 64 + data.len], data);
    return out;
}

/// Encode static `head_words` followed by one trailing dynamic `bytes` payload.
/// Writes the dynamic offset word at the end of the static head automatically.
pub fn encodeHeadAndBytes(
    allocator: std.mem.Allocator,
    head_words: []const u256,
    data: []const u8,
) error{ OutOfMemory, Overflow }![]u8 {
    const head_bytes = try std.math.mul(usize, head_words.len + 1, 32);
    const padded = try pad32(data.len);
    const tail_bytes = try std.math.add(usize, 32, padded);
    const total = try std.math.add(usize, head_bytes, tail_bytes);
    const out = try allocator.alloc(u8, total);
    @memset(out, 0);
    for (head_words, 0..) |word, i| {
        writeWord(out[i * 32 ..][0..32], word);
    }
    writeWord(out[head_words.len * 32 ..][0..32], head_bytes);
    writeWord(out[head_bytes..][0..32], data.len);
    @memcpy(out[head_bytes + 32 .. head_bytes + 32 + data.len], data);
    return out;
}

/// Build calldata `selector || words` for tests and host calls.
pub fn encodeCall(
    allocator: std.mem.Allocator,
    sel: [4]u8,
    words: []const u256,
) error{OutOfMemory}![]u8 {
    const out = try allocator.alloc(u8, 4 + words.len * 32);
    @memcpy(out[0..4], &sel);
    for (words, 0..) |word, i| {
        writeWord(out[4 + i * 32 ..][0..32], word);
    }
    return out;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "canonical Arbitrum 4-byte selectors match Solidity ABI specification" {
    // Verified against Arbitrum Nitro precompile interfaces (ArbSys, ArbGasInfo, ArbRetryableTx).
    try testing.expectEqualSlices(u8, &.{ 0xa3, 0xb1, 0xb3, 0x1d }, &selector("arbBlockNumber()"));
    try testing.expectEqualSlices(u8, &.{ 0xd1, 0x27, 0xf5, 0x4a }, &selector("arbChainID()"));
    try testing.expectEqualSlices(u8, &.{ 0x05, 0x10, 0x38, 0xf2 }, &selector("arbOSVersion()"));
    try testing.expectEqualSlices(u8, &.{ 0x92, 0x8c, 0x16, 0x9a }, &selector("sendTxToL1(address,bytes)"));
    try testing.expectEqualSlices(u8, &.{ 0x25, 0xe1, 0x60, 0x63 }, &selector("withdrawEth(address)"));
    try testing.expectEqualSlices(u8, &.{ 0x41, 0xb2, 0x47, 0xa8 }, &selector("getPricesInWei()"));
    try testing.expectEqualSlices(u8, &.{ 0xf9, 0x18, 0x37, 0x9a }, &selector("getMinimumGasPrice()"));
    try testing.expectEqualSlices(u8, &.{ 0xed, 0xa1, 0x12, 0x2c }, &selector("redeem(bytes32)"));
    try testing.expectEqualSlices(u8, &.{ 0x81, 0xe6, 0xe0, 0x83 }, &selector("getLifetime()"));
}

test "ABI dynamic bytes roundtrip and malformed input rejection" {
    const payload = "arbitrum-nitro";
    const encoded = try encodeDynamicBytes(testing.allocator, payload);
    defer testing.allocator.free(encoded);
    try testing.expectEqual(@as(usize, 96), encoded.len);
    const decoded = readDynamicBytes(encoded, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(payload, decoded);

    // Truncated or out-of-bounds offset returns null cleanly.
    try testing.expect(readDynamicBytes(encoded[0..60], 0) == null);
    try testing.expect(readWord(&.{ 1, 2, 3 }, 0) == null);
    try testing.expect(readSelector(&.{ 1, 2, 3 }) == null);
}

test "encodeHeadAndBytes layout matches Solidity tuple encoding" {
    const head = [_]u256{ 0x1234, 0x5678 };
    const payload = [_]u8{ 0xaa, 0xbb, 0xcc };
    const encoded = try encodeHeadAndBytes(testing.allocator, &head, &payload);
    defer testing.allocator.free(encoded);

    // 3 head words (96 bytes) + 32-byte length + 32-byte padded payload = 160 bytes.
    try testing.expectEqual(@as(usize, 160), encoded.len);
    try testing.expectEqual(@as(u256, 0x1234), readWord(encoded, 0).?);
    try testing.expectEqual(@as(u256, 0x5678), readWord(encoded, 1).?);
    try testing.expectEqual(@as(u256, 96), readWord(encoded, 2).?);
    try testing.expectEqualSlices(u8, &payload, readDynamicBytes(encoded, 2).?);
}
