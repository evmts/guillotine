const std = @import("std");
const common = @import("common.zig");

test "MUL: basic (5 * 2 = 10)" {
    try run_mul_test(std.testing.allocator, 5, 2);
}

fn run_mul_test(allocator: std.mem.Allocator, a: u256, b: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    try buf.append(allocator, 0x02);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = a *% b;
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "MUL: zero multiplication (0 * 0 = 0)" {
    try run_mul_test(std.testing.allocator, 0, 0);
}

test "MUL: multiply by zero (42 * 0 = 0)" {
    try run_mul_test(std.testing.allocator, 42, 0);
}

test "MUL: zero times number (0 * 100 = 0)" {
    try run_mul_test(std.testing.allocator, 0, 100);
}

test "MUL: multiply by one (123 * 1 = 123)" {
    try run_mul_test(std.testing.allocator, 123, 1);
}

test "MUL: one times number (1 * 456 = 456)" {
    try run_mul_test(std.testing.allocator, 1, 456);
}

test "MUL: small numbers (7 * 8 = 56)" {
    try run_mul_test(std.testing.allocator, 7, 8);
}

test "MUL: larger numbers (100 * 200 = 20000)" {
    try run_mul_test(std.testing.allocator, 100, 200);
}

test "MUL: powers of 2 (256 * 256 = 65536)" {
    try run_mul_test(std.testing.allocator, 256, 256);
}

test "MUL: near u64 boundary" {
    const near_u64 = @as(u256, std.math.maxInt(u32));
    try run_mul_test(std.testing.allocator, near_u64, 2);
}

test "MUL: exactly u64 max times 2" {
    const u64_max = @as(u256, std.math.maxInt(u64));
    try run_mul_test(std.testing.allocator, u64_max, 2);
}

test "MUL: large 128-bit multiplication" {
    const large_128 = @as(u256, 1) << 64;
    try run_mul_test(std.testing.allocator, large_128, large_128);
}

test "MUL: overflow wrapping (MAX * 2)" {
    try run_mul_test(std.testing.allocator, std.math.maxInt(u256), 2);
}

test "MUL: overflow with larger values (MAX * MAX)" {
    try run_mul_test(std.testing.allocator, std.math.maxInt(u256), std.math.maxInt(u256));
}

test "MUL: half MAX times 2" {
    const half_max = std.math.maxInt(u256) / 2;
    try run_mul_test(std.testing.allocator, half_max, 2);
}

test "MUL: square numbers (12 * 12 = 144)" {
    try run_mul_test(std.testing.allocator, 12, 12);
}

test "MUL: prime numbers (13 * 17 = 221)" {
    try run_mul_test(std.testing.allocator, 13, 17);
}

test "MUL: fibonacci numbers (13 * 21 = 273)" {
    try run_mul_test(std.testing.allocator, 13, 21);
}

test "MUL: power of 2 shifts" {
    const pow_16 = @as(u256, 1) << 16;
    const pow_32 = @as(u256, 1) << 32;
    try run_mul_test(std.testing.allocator, pow_16, pow_32);
}

test "MUL: near 256-bit boundary" {
    const near_max = std.math.maxInt(u256) / 3;
    try run_mul_test(std.testing.allocator, near_max, 3);
}

test "MUL: alternating bit patterns" {
    const pattern1 = 0xAAAAAAAAAAAAAAAA;
    const pattern2 = 0x5555555555555555;
    try run_mul_test(std.testing.allocator, pattern1, pattern2);
}

test "MUL: all 1s in lower 64 bits" {
    const all_ones_64 = (@as(u256, 1) << 64) - 1;
    try run_mul_test(std.testing.allocator, all_ones_64, 2);
}

test "MUL: sequential values (99 * 100 = 9900)" {
    try run_mul_test(std.testing.allocator, 99, 100);
}

test "MUL: large sequential" {
    const large = @as(u256, 1) << 100;
    try run_mul_test(std.testing.allocator, large, large + 1);
}

test "MUL: edge case with overflow" {
    const edge = (@as(u256, 1) << 128) - 1;
    try run_mul_test(std.testing.allocator, edge, edge);
}

fn run_mul_test_with_jump(allocator: std.mem.Allocator, a: u256, b: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x02);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = a *% b;
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "MUL with JUMP: basic (5 * 2 = 10)" {
    try run_mul_test_with_jump(std.testing.allocator, 5, 2);
}

test "MUL with JUMP: zero multiplication (0 * 0 = 0)" {
    try run_mul_test_with_jump(std.testing.allocator, 0, 0);
}

test "MUL with JUMP: large numbers" {
    try run_mul_test_with_jump(std.testing.allocator, 100000, 200000);
}

test "MUL with JUMP: overflow (MAX * 2)" {
    try run_mul_test_with_jump(std.testing.allocator, std.math.maxInt(u256), 2);
}

test "MUL with JUMP: near u64 boundary" {
    const near_u64 = @as(u256, std.math.maxInt(u32));
    try run_mul_test_with_jump(std.testing.allocator, near_u64, 3);
}
