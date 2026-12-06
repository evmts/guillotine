const std = @import("std");
const common = @import("common.zig");

test "ADDMOD: basic ((10 + 10) % 8 = 4)" {
    try run_addmod_test(std.testing.allocator, 10, 10, 8);
}

fn run_addmod_test(allocator: std.mem.Allocator, a: u256, b: u256, n: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, n);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    try buf.append(allocator, 0x08);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = if (n == 0) 0 else @intCast((@as(u257, a) + @as(u257, b)) % @as(u257, n));
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "ADDMOD: modulo zero ((42 + 58) % 0 = 0)" {
    try run_addmod_test(std.testing.allocator, 42, 58, 0);
}

test "ADDMOD: zero addition ((0 + 0) % 5 = 0)" {
    try run_addmod_test(std.testing.allocator, 0, 0, 5);
}

test "ADDMOD: zero plus value ((0 + 100) % 7 = 2)" {
    try run_addmod_test(std.testing.allocator, 0, 100, 7);
}

test "ADDMOD: value plus zero ((100 + 0) % 7 = 2)" {
    try run_addmod_test(std.testing.allocator, 100, 0, 7);
}

test "ADDMOD: exact division ((5 + 10) % 15 = 0)" {
    try run_addmod_test(std.testing.allocator, 5, 10, 15);
}

test "ADDMOD: modulo 1 ((123 + 456) % 1 = 0)" {
    try run_addmod_test(std.testing.allocator, 123, 456, 1);
}

test "ADDMOD: large numbers ((999999 + 999999) % 1000000 = 999998)" {
    try run_addmod_test(std.testing.allocator, 999999, 999999, 1000000);
}

test "ADDMOD: powers of 2 ((256 + 256) % 128 = 0)" {
    try run_addmod_test(std.testing.allocator, 256, 256, 128);
}

test "ADDMOD: near u64 boundary" {
    const near_u64 = @as(u256, std.math.maxInt(u64)) - 10;
    try run_addmod_test(std.testing.allocator, near_u64, 20, 100);
}

test "ADDMOD: exactly u64 max" {
    const u64_max = @as(u256, std.math.maxInt(u64));
    try run_addmod_test(std.testing.allocator, u64_max, u64_max, 1000);
}

test "ADDMOD: large 128-bit numbers" {
    const large_128 = @as(u256, 1) << 120;
    try run_addmod_test(std.testing.allocator, large_128, large_128, (@as(u256, 1) << 100));
}

test "ADDMOD: overflow prevention (MAX + MAX) % 100" {
    try run_addmod_test(std.testing.allocator, std.math.maxInt(u256), std.math.maxInt(u256), 100);
}

test "ADDMOD: overflow with large modulus" {
    const half_max = std.math.maxInt(u256) / 2;
    try run_addmod_test(std.testing.allocator, std.math.maxInt(u256), std.math.maxInt(u256), half_max);
}

test "ADDMOD: MAX + 1 mod MAX" {
    try run_addmod_test(std.testing.allocator, std.math.maxInt(u256), 1, std.math.maxInt(u256));
}

test "ADDMOD: prime modulus ((13 + 17) % 31 = 30)" {
    try run_addmod_test(std.testing.allocator, 13, 17, 31);
}

test "ADDMOD: fibonacci numbers ((13 + 21) % 34 = 0)" {
    try run_addmod_test(std.testing.allocator, 13, 21, 34);
}

test "ADDMOD: near 256-bit boundary" {
    const near_max = std.math.maxInt(u256) - 1000;
    try run_addmod_test(std.testing.allocator, near_max, 500, 200);
}

test "ADDMOD: alternating bit patterns" {
    const pattern1 = 0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA;
    const pattern2 = 0x5555555555555555555555555555555555555555555555555555555555555555;
    try run_addmod_test(std.testing.allocator, pattern1, pattern2, 0xFFFFFFFF);
}

test "ADDMOD: all 1s pattern modulo" {
    const all_ones_128 = (@as(u256, 1) << 128) - 1;
    try run_addmod_test(std.testing.allocator, all_ones_128, all_ones_128, all_ones_128);
}

test "ADDMOD: sequential values ((12345 + 12346) % 100 = 91)" {
    try run_addmod_test(std.testing.allocator, 12345, 12346, 100);
}

test "ADDMOD: large sequential" {
    const large = @as(u256, 1) << 200;
    try run_addmod_test(std.testing.allocator, large, large + 1, (@as(u256, 1) << 150));
}

test "ADDMOD: modulo larger than operands ((10 + 20) % 1000 = 30)" {
    try run_addmod_test(std.testing.allocator, 10, 20, 1000);
}

test "ADDMOD: overflow edge case" {
    const edge = std.math.maxInt(u256) / 3;
    try run_addmod_test(std.testing.allocator, edge * 2, edge * 2, edge);
}

test "ADDMOD: power of 10 modulus" {
    const pow10 = 10000000000; // 10^10
    try run_addmod_test(std.testing.allocator, pow10 - 1, pow10 - 1, pow10);
}

fn run_addmod_test_with_jump(allocator: std.mem.Allocator, a: u256, b: u256, n: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, n);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x08);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = if (n == 0) 0 else @intCast((@as(u257, a) + @as(u257, b)) % @as(u257, n));
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "ADDMOD with JUMP: basic ((10 + 10) % 8 = 4)" {
    try run_addmod_test_with_jump(std.testing.allocator, 10, 10, 8);
}

test "ADDMOD with JUMP: modulo zero ((100 + 200) % 0 = 0)" {
    try run_addmod_test_with_jump(std.testing.allocator, 100, 200, 0);
}

test "ADDMOD with JUMP: large numbers" {
    try run_addmod_test_with_jump(std.testing.allocator, 1000000, 2000000, 999999);
}

test "ADDMOD with JUMP: overflow prevention" {
    try run_addmod_test_with_jump(std.testing.allocator, std.math.maxInt(u256), std.math.maxInt(u256), 1000);
}

test "ADDMOD with JUMP: near u64 boundary" {
    const near_u64 = @as(u256, std.math.maxInt(u64)) - 10;
    try run_addmod_test_with_jump(std.testing.allocator, near_u64, 20, 100);
}

test "ADDMOD: long-division boundary operands in every position" {
    const max64: u256 = std.math.maxInt(u64);
    const top_bit: u256 = @as(u256, 1) << 63;
    // {low, limb1, limb2, limb3} operand pairs. The first four need the add-back step
    // of long division; the rest saturate the quotient estimate or sit on a limb boundary.
    const pairs = [_][2]u256{
        .{ 3 | (top_bit << 128), 1 | (top_bit >> 2 << 128) },
        .{ ((max64 - 1) << 64) | (top_bit << 128), max64 | (top_bit << 64) },
        .{ (top_bit << 128) | ((top_bit - 1) << 192), max64 | (top_bit << 128) },
        .{ top_bit << 192, 1 | (top_bit << 128) },
        .{ (max64 << 128) | (max64 << 192), max64 | (max64 << 64) },
        .{ std.math.maxInt(u256), std.math.maxInt(u256) >> 64 },
        .{ std.math.maxInt(u256), max64 },
        .{ std.math.maxInt(u256), max64 + 1 },
        .{ max64 + 1, max64 },
        .{ max64, max64 },
        .{ max64, 1 },
        .{ @as(u256, 1) << 255, std.math.maxInt(u256) },
        .{ @as(u256, 1) << 255, (@as(u256, 1) << 255) - 1 },
        .{ std.math.maxInt(u256) - 6, 3 },
        .{ std.math.maxInt(u256) - 6, std.math.maxInt(u256) - 2 },
    };
    for (pairs) |pair| {
        try run_addmod_test(std.testing.allocator, pair[0], pair[0], pair[1]);
        try run_addmod_test(std.testing.allocator, pair[0], pair[1], pair[0]);
        try run_addmod_test(std.testing.allocator, pair[1], pair[0], pair[0]);
        try run_addmod_test(std.testing.allocator, pair[1], pair[1], pair[0]);
        try run_addmod_test(std.testing.allocator, pair[0], pair[1], max64);
        try run_addmod_test(std.testing.allocator, max64, max64, pair[1]);
    }
    // One-limb operands whose sum or product needs a second limb.
    try run_addmod_test(std.testing.allocator, max64, max64, max64);
    try run_addmod_test(std.testing.allocator, max64, max64, max64 - 1);
    try run_addmod_test(std.testing.allocator, max64, 1, max64);
    try run_addmod_test(std.testing.allocator, max64, 2, 3);
    try run_addmod_test(std.testing.allocator, max64, max64, 0);
    try run_addmod_test(std.testing.allocator, max64, max64, 1);
}
