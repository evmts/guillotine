//! ABI decoding for Cronos's native bridges. Offsets are relative to the argument head.

const std = @import("std");
const Address = @import("voltaire").Address;

pub const Kind = enum { none, bytes, address, uint256, int32 };
pub const Argument = union(Kind) {
    none,
    bytes: []const u8,
    address: Address,
    uint256: u256,
    int32: i32,
};

pub const DecodeError = error{InvalidCalldata};

pub fn selector(comptime signature: []const u8) [4]u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(signature, &hash, .{});
        break :blk hash[0..4].*;
    };
}

fn readWord(data: []const u8, offset: usize) DecodeError!u256 {
    if (offset > data.len or data.len - offset < 32) return error.InvalidCalldata;
    return std.mem.readInt(u256, data[offset..][0..32], .big);
}

fn readDynamic(data: []const u8, word: u256) DecodeError![]const u8 {
    const offset = std.math.cast(usize, word) orelse return error.InvalidCalldata;
    const len = std.math.cast(usize, try readWord(data, offset)) orelse return error.InvalidCalldata;
    const bytes = data[offset + 32 ..];
    if (len > bytes.len) return error.InvalidCalldata;
    return bytes[0..len];
}

pub fn decode(data: []const u8, kinds: []const Kind) DecodeError![3]Argument {
    var args: [3]Argument = @splat(.none);
    if (kinds.len > args.len or data.len < kinds.len * 32) return error.InvalidCalldata;
    for (kinds, 0..) |kind, i| {
        const word = try readWord(data, i * 32);
        args[i] = switch (kind) {
            .none => .none,
            .bytes => .{ .bytes = try readDynamic(data, word) },
            .address => .{ .address = Address.fromU256(@as(u160, @truncate(word))) },
            .uint256 => .{ .uint256 = word },
            .int32 => blk: {
                const value: i32 = @bitCast(@as(u32, @truncate(word)));
                if (@as(u256, @bitCast(@as(i256, value))) != word) return error.InvalidCalldata;
                break :blk .{ .int32 = value };
            },
        };
    }
    return args;
}

test "Cronos ABI validates dynamic bounds and signed integer extension" {
    var data: [96]u8 = @splat(0);
    data[31] = 64;
    @memset(data[32..64], 0xff);
    data[95] = 1;
    try std.testing.expectError(error.InvalidCalldata, decode(&data, &.{ .bytes, .int32 }));
    data[95] = 0;
    const args = try decode(&data, &.{ .bytes, .int32 });
    try std.testing.expectEqual(@as(i32, -1), args[1].int32);
    try std.testing.expectEqual(@as(usize, 0), args[0].bytes.len);
    data[32] = 0;
    try std.testing.expectError(error.InvalidCalldata, decode(&data, &.{ .bytes, .int32 }));
    @memset(data[0..32], 0xff);
    try std.testing.expectError(error.InvalidCalldata, decode(&data, &.{.bytes}));
}
