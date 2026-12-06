const std = @import("std");
const common = @import("common.zig");

test "ADD: basic (2 + 3 = 5)" {
    try run_add_test(std.testing.allocator, 2, 3);
}

fn run_add_test(allocator: std.mem.Allocator, a: u256, b: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    try buf.append(allocator, 0x01);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = a +% b;
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "ADD: zero addition (0 + 0 = 0)" {
    try run_add_test(std.testing.allocator, 0, 0);
}

test "ADD: add zero to number (42 + 0 = 42)" {
    try run_add_test(std.testing.allocator, 42, 0);
}

test "ADD: add number to zero (0 + 100 = 100)" {
    try run_add_test(std.testing.allocator, 0, 100);
}

test "ADD: small numbers (10 + 20 = 30)" {
    try run_add_test(std.testing.allocator, 10, 20);
}

test "ADD: larger numbers (1000 + 2000 = 3000)" {
    try run_add_test(std.testing.allocator, 1000, 2000);
}

test "ADD: power of 2 (256 + 256 = 512)" {
    try run_add_test(std.testing.allocator, 256, 256);
}

test "ADD: near u64 boundary" {
    const near_u64 = @as(u256, std.math.maxInt(u64)) - 10;
    try run_add_test(std.testing.allocator, near_u64, 20);
}

test "ADD: exactly u64 max" {
    const u64_max = @as(u256, std.math.maxInt(u64));
    try run_add_test(std.testing.allocator, u64_max, 1);
}

test "ADD: large 128-bit numbers" {
    const large_128 = @as(u256, 1) << 120;
    try run_add_test(std.testing.allocator, large_128, large_128);
}

test "ADD: overflow to exactly zero (MAX + 1 = 0)" {
    try run_add_test(std.testing.allocator, std.math.maxInt(u256), 1);
}

test "ADD: overflow with wrap (MAX + 2 = 1)" {
    try run_add_test(std.testing.allocator, std.math.maxInt(u256), 2);
}

test "ADD: overflow with larger values (MAX + 100 = 99)" {
    try run_add_test(std.testing.allocator, std.math.maxInt(u256), 100);
}

test "ADD: half MAX + half MAX = MAX - 1" {
    const half_max = std.math.maxInt(u256) / 2;
    try run_add_test(std.testing.allocator, half_max, half_max);
}

test "ADD: MAX - 1 + 1 = MAX" {
    try run_add_test(std.testing.allocator, std.math.maxInt(u256) - 1, 1);
}

test "ADD: MAX - 1 + 2 = 0 (overflow)" {
    try run_add_test(std.testing.allocator, std.math.maxInt(u256) - 1, 2);
}

test "ADD: large overflow (MAX/2 + MAX = MAX/2 - 1)" {
    const half_max = std.math.maxInt(u256) / 2;
    try run_add_test(std.testing.allocator, half_max, std.math.maxInt(u256));
}

test "ADD: prime numbers" {
    try run_add_test(std.testing.allocator, 997, 1009);
}

test "ADD: fibonacci numbers" {
    try run_add_test(std.testing.allocator, 13, 21);
}

test "ADD: powers of 2" {
    const pow_128 = @as(u256, 1) << 128;
    const pow_129 = @as(u256, 1) << 129;
    try run_add_test(std.testing.allocator, pow_128, pow_129);
}

test "ADD: near 256-bit boundary" {
    const near_max = std.math.maxInt(u256) - 1000;
    try run_add_test(std.testing.allocator, near_max, 500);
}

test "ADD: alternating bit patterns" {
    const pattern1 = 0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA;
    const pattern2 = 0x5555555555555555555555555555555555555555555555555555555555555555;
    try run_add_test(std.testing.allocator, pattern1, pattern2);
}

test "ADD: all 1s pattern" {
    const all_ones_128 = (@as(u256, 1) << 128) - 1;
    try run_add_test(std.testing.allocator, all_ones_128, all_ones_128);
}

test "ADD: sequential values" {
    try run_add_test(std.testing.allocator, 12345, 12346);
}

test "ADD: large sequential" {
    const large = @as(u256, 1) << 200;
    try run_add_test(std.testing.allocator, large, large + 1);
}

fn run_add_test_with_jump(allocator: std.mem.Allocator, a: u256, b: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x01);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = a +% b;
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "ADD with JUMP: basic (2 + 3 = 5)" {
    try run_add_test_with_jump(std.testing.allocator, 2, 3);
}

test "ADD with JUMP: zero addition (0 + 0 = 0)" {
    try run_add_test_with_jump(std.testing.allocator, 0, 0);
}

test "ADD with JUMP: large numbers" {
    try run_add_test_with_jump(std.testing.allocator, 1000000, 2000000);
}

test "ADD with JUMP: overflow (MAX + 1 = 0)" {
    try run_add_test_with_jump(std.testing.allocator, std.math.maxInt(u256), 1);
}

test "ADD with JUMP: near u64 boundary" {
    const near_u64 = @as(u256, std.math.maxInt(u64)) - 10;
    try run_add_test_with_jump(std.testing.allocator, near_u64, 20);
}
