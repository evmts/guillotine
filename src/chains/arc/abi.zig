//! Solidity ABI helpers for the Arc precompiles: comptime selectors, strict static
//! argument decoding, and comptime `Error(string)` revert payloads.
//!
//! Decoding follows arc-node's `abi_decode_raw_borrowed` (alloy `decode_sequence` +
//! `type_check`): every argument is one 32-byte word, a short input fails, `address`
//! and `uint64` words must have zero padding, and trailing bytes are ignored.

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

pub const DecodeError = error{AbiDecodeFailed};

/// `Error(string)` selector prefixed to every precompile revert message.
pub const REVERT_SELECTOR = [4]u8{ 0x08, 0xc3, 0x79, 0xa0 };

/// First four bytes of `keccak256(signature)`.
fn signatureHash(comptime signature: []const u8) [32]u8 {
    return comptime blk: {
        @setEvalBranchQuota(20_000);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(signature, &digest, .{});
        break :blk digest;
    };
}

pub fn selector(comptime signature: []const u8) [4]u8 {
    return comptime signatureHash(signature)[0..4].*;
}

/// `keccak256(signature)` as an event topic.
pub fn eventTopic(comptime signature: []const u8) u256 {
    return comptime std.mem.readInt(u256, &signatureHash(signature), .big);
}

fn revertLen(comptime message: []const u8) usize {
    return 4 + 64 + std.mem.alignForward(usize, message.len, 32);
}

/// `revert_message_to_bytes`: `0x08c379a0 ++ abi.encode(string)`, built at comptime.
pub fn revertData(comptime message: []const u8) *const [revertLen(message)]u8 {
    const encoded = comptime blk: {
        var out: [revertLen(message)]u8 = @splat(0);
        out[0..4].* = REVERT_SELECTOR;
        std.mem.writeInt(u256, out[4..36], 32, .big);
        std.mem.writeInt(u256, out[36..68], message.len, .big);
        @memcpy(out[68 .. 68 + message.len], message);
        break :blk out;
    };
    return &encoded;
}

/// The 32-byte argument word at `index`, or `AbiDecodeFailed` when `args` is too short.
pub fn word(args: []const u8, index: usize) DecodeError!u256 {
    const start = std.math.mul(usize, index, 32) catch return error.AbiDecodeFailed;
    if (args.len < start +| 32) return error.AbiDecodeFailed;
    return std.mem.readInt(u256, args[start..][0..32], .big);
}

/// `address` argument: the upper 12 bytes must be zero.
pub fn addressArg(args: []const u8, index: usize) DecodeError!Address {
    const value = try word(args, index);
    if (value >> 160 != 0) return error.AbiDecodeFailed;
    return Address.fromU256(value);
}

/// `uint64` argument: the upper 24 bytes must be zero.
pub fn u64Arg(args: []const u8, index: usize) DecodeError!u64 {
    return std.math.cast(u64, try word(args, index)) orelse error.AbiDecodeFailed;
}

/// `abi.encode(uint256)`.
pub fn encodeWord(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

/// `abi.encode(true)`, the return value of every state-changing Arc precompile method.
pub const TRUE_WORD: [32]u8 = blk: {
    var out: [32]u8 = @splat(0);
    out[31] = 1;
    break :blk out;
};

const testing = std.testing;

test "Arc ABI selectors match arc-node sol! interfaces" {
    try testing.expectEqualSlices(u8, &.{ 0x40, 0xc1, 0x0f, 0x19 }, &selector("mint(address,uint256)"));
    try testing.expectEqualSlices(u8, &.{ 0x9d, 0xc2, 0x9f, 0xac }, &selector("burn(address,uint256)"));
    try testing.expectEqualSlices(u8, &.{ 0xbe, 0xab, 0xac, 0xc8 }, &selector("transfer(address,address,uint256)"));
    try testing.expectEqualSlices(u8, &.{ 0x18, 0x16, 0x0d, 0xdd }, &selector("totalSupply()"));
    try testing.expectEqualSlices(u8, &.{ 0xe5, 0xc7, 0x16, 0x0b }, &selector("blocklist(address)"));
    try testing.expectEqualSlices(u8, &.{ 0x8e, 0x20, 0x4c, 0x43 }, &selector("isBlocklisted(address)"));
    try testing.expectEqualSlices(u8, &.{ 0x31, 0xb2, 0x30, 0x20 }, &selector("unBlocklist(address)"));
    try testing.expectEqualSlices(
        u8,
        &.{ 0x93, 0x50, 0xff, 0x5c },
        &selector("storeGasValues(uint64,(uint64,uint64,uint64))"),
    );
    try testing.expectEqualSlices(u8, &.{ 0x80, 0x51, 0x08, 0x15 }, &selector("getGasValues(uint64)"));
    try testing.expectEqualSlices(u8, &.{ 0x92, 0x42, 0x16, 0x4f }, &selector("feeParams()"));
    try testing.expectEqual(
        @as(u256, 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef),
        eventTopic("Transfer(address,address,uint256)"),
    );
}

test "Arc ABI revert payload is Error(string)" {
    const data = revertData("Blocked address");
    try testing.expectEqual(@as(usize, 100), data.len);
    try testing.expectEqualSlices(u8, &REVERT_SELECTOR, data[0..4]);
    try testing.expectEqual(@as(u256, 32), std.mem.readInt(u256, data[4..36], .big));
    try testing.expectEqual(@as(u256, 15), std.mem.readInt(u256, data[36..68], .big));
    try testing.expectEqualStrings("Blocked address", data[68..83]);
    try testing.expect(std.mem.allEqual(u8, data[83..], 0));
    // A message longer than one word pads to the next 32-byte boundary.
    try testing.expectEqual(@as(usize, 4 + 64 + 64), revertData("Cannot clear balance of empty account").len);
}

test "Arc ABI argument decoding is strict about length and padding" {
    var args: [64]u8 = @splat(0);
    args[31] = 0x42;
    args[63] = 0x07;
    try testing.expectEqual(@as(u256, 0x42), try word(&args, 0));
    try testing.expectEqual(@as(u256, 0x07), try word(&args, 1));
    try testing.expectError(error.AbiDecodeFailed, word(&args, 2));
    try testing.expectError(error.AbiDecodeFailed, word(args[0..63], 1));
    try testing.expect((try addressArg(&args, 0)).equals(Address.fromU256(0x42)));
    try testing.expectEqual(@as(u64, 7), try u64Arg(&args, 1));

    args[11] = 1; // dirty address padding
    try testing.expectError(error.AbiDecodeFailed, addressArg(&args, 0));
    args[32 + 23] = 1; // dirty uint64 padding
    try testing.expectError(error.AbiDecodeFailed, u64Arg(&args, 1));
    try testing.expectError(error.AbiDecodeFailed, word(&args, std.math.maxInt(usize)));
    try testing.expectEqual(@as(u8, 1), TRUE_WORD[31]);
    try testing.expectEqual(@as(u8, 9), encodeWord(9)[31]);
}
