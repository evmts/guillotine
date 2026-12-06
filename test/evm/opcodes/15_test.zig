const std = @import("std");
const common = @import("common.zig");

fn run_iszero_test(allocator: std.mem.Allocator, value: u256, expected: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, value);
    try buf.append(allocator, 0x15);
    try common.appendReturnTop32(allocator, &buf);
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

fn run_iszero_test_with_jump(allocator: std.mem.Allocator, value: u256, expected: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, value);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x15);
    try common.appendReturnTop32(allocator, &buf);
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "ISZERO: zero value" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 0, 1); // ISZERO(0) = 1
    try run_iszero_test_with_jump(allocator, 0, 1);
}

test "ISZERO: small non-zero values" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 1, 0); // ISZERO(1) = 0
    try run_iszero_test_with_jump(allocator, 10, 0); // ISZERO(10) = 0
}

test "ISZERO: large values" {
    const allocator = std.testing.allocator;
    const large = 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE;
    try run_iszero_test(allocator, large, 0); // ISZERO(large) = 0
    try run_iszero_test_with_jump(allocator, std.math.maxInt(u256), 0); // ISZERO(MAX) = 0
}

test "ISZERO: powers of two" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 1 << 100, 0); // ISZERO(2^100) = 0
    try run_iszero_test_with_jump(allocator, 1 << 255, 0); // ISZERO(2^255) = 0
}

test "ISZERO: one in different positions" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 0x0000000000000000000000000000000000000000000000000000000000000001, 0);
    try run_iszero_test_with_jump(allocator, 0x8000000000000000000000000000000000000000000000000000000000000000, 0);
}

test "ISZERO: alternating patterns" {
    const allocator = std.testing.allocator;
    const pattern1 = 0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA;
    const pattern2 = 0x5555555555555555555555555555555555555555555555555555555555555555;
    try run_iszero_test(allocator, pattern1, 0);
    try run_iszero_test_with_jump(allocator, pattern2, 0);
}

test "ISZERO: only low byte set" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 0xFF, 0); // ISZERO(0xFF) = 0
    try run_iszero_test_with_jump(allocator, 0x01, 0); // ISZERO(0x01) = 0
}

test "ISZERO: only high byte set" {
    const allocator = std.testing.allocator;
    const high = 0xFF00000000000000000000000000000000000000000000000000000000000000;
    try run_iszero_test(allocator, high, 0);
    try run_iszero_test_with_jump(allocator, 1 << 248, 0);
}

test "ISZERO: consecutive numbers" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 999, 0);
    try run_iszero_test_with_jump(allocator, 1000, 0);
}

test "ISZERO: all ones" {
    const allocator = std.testing.allocator;
    const all_ones = std.math.maxInt(u256);
    try run_iszero_test(allocator, all_ones, 0); // ISZERO(0xFFF...FFF) = 0
    try run_iszero_test_with_jump(allocator, all_ones - 1, 0);
}

test "ISZERO: middle bits only" {
    const allocator = std.testing.allocator;
    const middle: u256 = 0x00000000000000FFFFFFFFFFFFFFFF00000000000000000000000000000000;
    try run_iszero_test(allocator, middle, 0);
    try run_iszero_test_with_jump(allocator, ~middle, 0);
}

test "ISZERO: special hex patterns" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 0xDEADBEEF, 0);
    try run_iszero_test_with_jump(allocator, 0xCAFEBABE, 0);
}

test "ISZERO: near-zero values" {
    const allocator = std.testing.allocator;
    try run_iszero_test(allocator, 0, 1); // zero
    try run_iszero_test_with_jump(allocator, 1, 0); // smallest non-zero
}

test "ISZERO: half-filled patterns" {
    const allocator = std.testing.allocator;
    const half1 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF00000000000000000000000000000000;
    const half2 = 0x00000000000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF;
    try run_iszero_test(allocator, half1, 0);
    try run_iszero_test_with_jump(allocator, half2, 0);
}

test "opcode 0x15 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x15, .{
        .expected_success = true,
        .expected_word = 1,
    });
}
