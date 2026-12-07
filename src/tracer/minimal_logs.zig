//! Independent log transcript for the sequential oracle, journaled by MinimalEvm checkpoints.
const std = @import("std");

pub fn fold(hash: *[32]u8, address: [20]u8, topics: []const u256, data: []const u8) void {
    var payload: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &payload, .{});
    foldDigest(hash, address, topics, &payload);
}

fn foldDigest(hash: *[32]u8, address: [20]u8, topics: []const u256, payload: *const [32]u8) void {
    var transcript = std.crypto.hash.sha3.Keccak256.init(.{});
    transcript.update(hash);
    transcript.update(&address);
    transcript.update(&.{@intCast(topics.len)});
    for (topics) |value| {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        transcript.update(&bytes);
    }
    transcript.update(payload);
    transcript.final(hash);
}

test "oracle log commitment is restored by checkpoints and reset between transactions" {
    const minimal = @import("minimal_evm.zig");
    const vm = try minimal.MinimalEvm.initPtr(std.testing.allocator);
    defer vm.deinitPtr(std.testing.allocator);
    const before = vm.checkpoint();
    fold(&vm.logs_hash, @splat(0), &.{1}, "log");
    vm.log_count += 1;
    try std.testing.expect(!std.mem.eql(u8, &vm.logs_hash, &before.logs_hash));
    vm.revertTo(before);
    try std.testing.expectEqual(@as(u64, 0), vm.log_count);
    try std.testing.expectEqualSlices(u8, &before.logs_hash, &vm.logs_hash);
    const address = @import("voltaire").Address{ .bytes = @splat(0x11) };
    const logged = try vm.execute(&.{ 0x5f, 0x5f, 0xa0, 0x00 }, 121_000, address, address, 0, &.{});
    try std.testing.expectEqual(@as(u64, 1), logged.log_count);
    try std.testing.expectEqual(@as(u64, 0), vm.log_count);
    const clean = try vm.execute(&.{0x00}, 121_000, address, address, 0, &.{});
    try std.testing.expectEqual(@as(u64, 0), clean.log_count);
    try std.testing.expectEqualSlices(u8, &before.logs_hash, &clean.logs_hash);
}

/// Hash zero-filled sparse oracle memory without allocating a contiguous copy.
pub fn foldMemory(
    hash: *[32]u8,
    address: [20]u8,
    topics: []const u256,
    memory: anytype,
    offset: u256,
    length: u32,
) void {
    var digest = std.crypto.hash.sha3.Keccak256.init(.{});
    var at: u32 = 0;
    while (at < length) {
        var bytes: [128]u8 = undefined;
        const count = @min(length - at, bytes.len);
        for (bytes[0..count], 0..) |*byte, i| {
            byte.* = memory.get(@as(u32, @intCast(offset)) + at + @as(u32, @intCast(i))) orelse 0;
        }
        digest.update(bytes[0..count]);
        at += count;
    }
    var payload: [32]u8 = undefined;
    digest.final(&payload);
    foldDigest(hash, address, topics, &payload);
}
