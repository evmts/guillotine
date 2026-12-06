const std = @import("std");
const common = @import("common.zig");

fn run_and_test(allocator: std.mem.Allocator, a: u256, b: u256, expected: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    try buf.append(allocator, 0x16);
    try common.appendReturnTop32(allocator, &buf);
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

fn run_and_test_with_jump(allocator: std.mem.Allocator, a: u256, b: u256, expected: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x16);
    try common.appendReturnTop32(allocator, &buf);
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "AND: zero with anything" {
    const allocator = std.testing.allocator;
    try run_and_test(allocator, 0, 0, 0); // 0 & 0 = 0
    try run_and_test_with_jump(allocator, 0, 0xFF, 0); // 0 & 0xFF = 0
}

test "AND: all ones" {
    const allocator = std.testing.allocator;
    const all_ones = std.math.maxInt(u256);
    try run_and_test(allocator, all_ones, all_ones, all_ones); // 0xFFF...FFF & 0xFFF...FFF = 0xFFF...FFF
    try run_and_test_with_jump(allocator, all_ones, 0xFF, 0xFF); // 0xFFF...FFF & 0xFF = 0xFF
}

test "AND: single bit masks" {
    const allocator = std.testing.allocator;
    try run_and_test(allocator, 0x01, 0x01, 0x01); // Same bit = 1
    try run_and_test_with_jump(allocator, 0x01, 0x02, 0x00); // Different bits = 0
}

test "AND: byte masks" {
    const allocator = std.testing.allocator;
    try run_and_test(allocator, 0xFF00, 0x00FF, 0x0000); // Non-overlapping = 0
    try run_and_test_with_jump(allocator, 0xFFFF, 0x00FF, 0x00FF); // Partial overlap
}

test "AND: alternating patterns" {
    const allocator = std.testing.allocator;
    const pattern1 = 0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA;
    const pattern2 = 0x5555555555555555555555555555555555555555555555555555555555555555;
    try run_and_test(allocator, pattern1, pattern2, 0); // Complementary patterns = 0
    try run_and_test_with_jump(allocator, pattern1, pattern1, pattern1); // Same pattern
}

test "AND: powers of two" {
    const allocator = std.testing.allocator;
    const p1 = 1 << 100;
    const p2 = 1 << 200;
    try run_and_test(allocator, p1, p1, p1); // Same power = itself
    try run_and_test_with_jump(allocator, p1, p2, 0); // Different powers = 0
}

test "AND: masking operations" {
    const allocator = std.testing.allocator;
    const value: u256 = 0xDEADBEEF_CAFEBABE_DEADBEEF_CAFEBABE;
    const mask: u256 = 0xFFFFFFFF_00000000_FFFFFFFF_00000000;
    const expected = 0xDEADBEEF_00000000_DEADBEEF_00000000;
    try run_and_test(allocator, value, mask, expected);
    try run_and_test_with_jump(allocator, value, ~mask, value & ~mask);
}

test "AND: high byte masking" {
    const allocator = std.testing.allocator;
    const value = std.math.maxInt(u256);
    const mask = 0xFF00000000000000000000000000000000000000000000000000000000000000;
    try run_and_test(allocator, value, mask, mask);
    try run_and_test_with_jump(allocator, mask, mask, mask);
}

test "AND: low byte masking" {
    const allocator = std.testing.allocator;
    const value = std.math.maxInt(u256);
    const mask = 0xFF;
    try run_and_test(allocator, value, mask, mask);
    try run_and_test_with_jump(allocator, 0xABCDEF, mask, 0xEF);
}

test "AND: clearing specific bits" {
    const allocator = std.testing.allocator;
    const value = 0xFFFF;
    const clear_mask = ~@as(u256, 0x00F0); // Clear bits 4-7
    const expected = 0xFF0F;
    try run_and_test(allocator, value, clear_mask, expected);
    try run_and_test_with_jump(allocator, 0x1234, clear_mask, 0x1204);
}

test "AND: extracting nibbles" {
    const allocator = std.testing.allocator;
    const value = 0xABCD;
    try run_and_test(allocator, value, 0x000F, 0x000D); // Low nibble
    try run_and_test_with_jump(allocator, value, 0xF000, 0xA000); // High nibble
}

test "AND: word alignment masks" {
    const allocator = std.testing.allocator;
    const word_mask = 0xFFFFFFFF; // 32-bit mask
    const value = 0x123456789ABCDEF0;
    try run_and_test(allocator, value, word_mask, 0x9ABCDEF0);
    try run_and_test_with_jump(allocator, value, word_mask << 32, 0x1234567800000000);
}

test "AND: sign bit operations" {
    const allocator = std.testing.allocator;
    const sign_bit = 1 << 255;
    const value = std.math.maxInt(u256);
    try run_and_test(allocator, value, sign_bit, sign_bit);
    try run_and_test_with_jump(allocator, sign_bit - 1, sign_bit, 0);
}

test "AND: middle bits extraction" {
    const allocator = std.testing.allocator;
    const middle_mask = 0x00000000FFFFFFFF0000000000000000FFFFFFFF00000000;
    const value = std.math.maxInt(u256);
    try run_and_test(allocator, value, middle_mask, middle_mask);
    try run_and_test_with_jump(allocator, 0, middle_mask, 0);
}

test "AND: cascading masks" {
    const allocator = std.testing.allocator;
    const value = 0xFFFFFFFFFFFFFFFF;
    const mask1 = 0x00FF00FF00FF00FF;
    const expected = 0x00FF00FF00FF00FF;
    try run_and_test(allocator, value, mask1, expected);
    try run_and_test_with_jump(allocator, mask1, mask1, mask1);
}

test "opcode 0x16 differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x16, .{
        .expected_success = true,
        .expected_word = 0x24,
    });
}
