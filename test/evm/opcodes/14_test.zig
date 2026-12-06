const std = @import("std");

test {
    std.testing.log_level = .err;
}
const common = @import("common.zig");

fn run_eq_test(allocator: std.mem.Allocator, a: u256, b: u256, expected: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    try buf.append(allocator, 0x14);
    try common.appendReturnTop32(allocator, &buf);
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

fn run_eq_test_with_jump(allocator: std.mem.Allocator, a: u256, b: u256, expected: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x14);
    try common.appendReturnTop32(allocator, &buf);
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

// test "EQ: equal small values" {
//     const allocator = std.testing.allocator;
//     try run_eq_test(allocator, 5, 5, 1); // 5 == 5
//     try run_eq_test_with_jump(allocator, 100, 100, 1); // 100 == 100
// }

// test "EQ: unequal small values" {
//     const allocator = std.testing.allocator;
//     try run_eq_test(allocator, 5, 10, 0); // 5 == 10
//     try run_eq_test_with_jump(allocator, 100, 99, 0); // 100 == 99
// }

test "EQ: zero comparisons" {
    const allocator = std.testing.allocator;
    try run_eq_test(allocator, 0, 0, 1); // 0 == 0
    try run_eq_test_with_jump(allocator, 0, 1, 0); // 0 == 1
}

test "EQ: MAX value comparisons" {
    const allocator = std.testing.allocator;
    const max = std.math.maxInt(u256);
    try run_eq_test(allocator, max, max, 1); // MAX == MAX
    try run_eq_test_with_jump(allocator, max, max - 1, 0); // MAX == MAX-1
}

test "EQ: powers of two" {
    const allocator = std.testing.allocator;
    const p1 = 1 << 100;
    const p2 = 1 << 200;
    try run_eq_test(allocator, p1, p1, 1); // 2^100 == 2^100
    try run_eq_test_with_jump(allocator, p1, p2, 0); // 2^100 == 2^200
}

test "EQ: large equal values" {
    const allocator = std.testing.allocator;
    const large = 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE;
    try run_eq_test(allocator, large, large, 1);
    try run_eq_test_with_jump(allocator, large, large + 1, 0);
}

test "EQ: alternating bit patterns" {
    const allocator = std.testing.allocator;
    const pattern1 = 0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA;
    const pattern2 = 0x5555555555555555555555555555555555555555555555555555555555555555;
    try run_eq_test(allocator, pattern1, pattern1, 1);
    try run_eq_test_with_jump(allocator, pattern1, pattern2, 0);
}

test "EQ: one-bit difference" {
    const allocator = std.testing.allocator;
    const value = 0x1000000000000000000000000000000000000000000000000000000000000000;
    try run_eq_test(allocator, value, value, 1);
    try run_eq_test_with_jump(allocator, value, value + 1, 0);
}

test "EQ: high byte differences" {
    const allocator = std.testing.allocator;
    const base = 0xFF00000000000000000000000000000000000000000000000000000000000000;
    const diff = 0xFE00000000000000000000000000000000000000000000000000000000000000;
    try run_eq_test(allocator, base, base, 1);
    try run_eq_test_with_jump(allocator, base, diff, 0);
}

test "EQ: low byte differences" {
    const allocator = std.testing.allocator;
    const base = 0x00000000000000000000000000000000000000000000000000000000000000FF;
    const diff = 0x00000000000000000000000000000000000000000000000000000000000000FE;
    try run_eq_test(allocator, base, base, 1);
    try run_eq_test_with_jump(allocator, base, diff, 0);
}

test "EQ: consecutive values" {
    const allocator = std.testing.allocator;
    try run_eq_test(allocator, 1000, 1000, 1);
    try run_eq_test_with_jump(allocator, 1000, 1001, 0);
}

test "EQ: sign bit edge cases" {
    const allocator = std.testing.allocator;
    const sign_bit = 1 << 255;
    try run_eq_test(allocator, sign_bit, sign_bit, 1);
    try run_eq_test_with_jump(allocator, sign_bit, sign_bit - 1, 0);
}

test "EQ: all ones and zeros" {
    const allocator = std.testing.allocator;
    const all_ones = std.math.maxInt(u256);
    try run_eq_test(allocator, all_ones, all_ones, 1);
    try run_eq_test_with_jump(allocator, all_ones, 0, 0);
}

test "EQ: half-filled patterns" {
    const allocator = std.testing.allocator;
    const half: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF00000000000000000000000000000000;
    try run_eq_test(allocator, half, half, 1);
    try run_eq_test_with_jump(allocator, half, ~half, 0);
}

test "opcode 0x14 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x14, .{
        .expected_success = true,
        .expected_word = 1,
    });
}
