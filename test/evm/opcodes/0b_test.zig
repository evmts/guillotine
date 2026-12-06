const std = @import("std");
const common = @import("common.zig");

test "SIGNEXTEND: extend byte 0 of 0xFF" {
    try run_signextend_test(std.testing.allocator, 0, 0xFF);
}

fn run_signextend_test(allocator: std.mem.Allocator, byte_num: u256, value: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, value);
    try common.appendPushU256(allocator, &buf, byte_num);
    try buf.append(allocator, 0x0b);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = blk: {
        if (byte_num >= 31) break :blk value;
        const bit_index: u8 = @intCast(byte_num * 8 + 7);
        const sign_bit = (value >> bit_index) & 1;
        const mask = (@as(u256, 1) << (bit_index + 1)) - 1;
        break :blk if (sign_bit == 1) (value | ~mask) else (value & mask);
    };
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "SIGNEXTEND: extend byte 0 of 0x7F (positive)" {
    try run_signextend_test(std.testing.allocator, 0, 0x7F);
}

test "SIGNEXTEND: extend byte 0 of 0x80 (negative)" {
    try run_signextend_test(std.testing.allocator, 0, 0x80);
}

test "SIGNEXTEND: extend byte 1 of 0xFFFF" {
    try run_signextend_test(std.testing.allocator, 1, 0xFFFF);
}

test "SIGNEXTEND: extend byte 1 of 0x7FFF (positive)" {
    try run_signextend_test(std.testing.allocator, 1, 0x7FFF);
}

test "SIGNEXTEND: extend byte 1 of 0x8000 (negative)" {
    try run_signextend_test(std.testing.allocator, 1, 0x8000);
}

test "SIGNEXTEND: extend byte 2 of 0xFFFFFF" {
    try run_signextend_test(std.testing.allocator, 2, 0xFFFFFF);
}

test "SIGNEXTEND: extend byte 3 of 0xFFFFFFFF" {
    try run_signextend_test(std.testing.allocator, 3, 0xFFFFFFFF);
}

test "SIGNEXTEND: extend byte 7 of 0xFFFFFFFFFFFFFFFF" {
    try run_signextend_test(std.testing.allocator, 7, 0xFFFFFFFFFFFFFFFF);
}

test "SIGNEXTEND: extend byte 0 of zero" {
    try run_signextend_test(std.testing.allocator, 0, 0);
}

test "SIGNEXTEND: extend byte 31 (no change)" {
    try run_signextend_test(std.testing.allocator, 31, 0x123456789ABCDEF0);
}

test "SIGNEXTEND: extend byte > 31 (no change)" {
    try run_signextend_test(std.testing.allocator, 32, 0x123456789ABCDEF0);
}

test "SIGNEXTEND: extend byte 255 (no change)" {
    try run_signextend_test(std.testing.allocator, 255, 0x123456789ABCDEF0);
}

test "SIGNEXTEND: extend byte 0 of 0x01" {
    try run_signextend_test(std.testing.allocator, 0, 0x01);
}

test "SIGNEXTEND: extend byte 0 of 0xFE" {
    try run_signextend_test(std.testing.allocator, 0, 0xFE);
}

test "SIGNEXTEND: extend byte 1 of 0x0100" {
    try run_signextend_test(std.testing.allocator, 1, 0x0100);
}

test "SIGNEXTEND: extend byte 1 of 0xFF00" {
    try run_signextend_test(std.testing.allocator, 1, 0xFF00);
}

test "SIGNEXTEND: extend byte 15 of large number" {
    const large = (@as(u256, 0x8000) << 120) | 0x123456789ABCDEF;
    try run_signextend_test(std.testing.allocator, 15, large);
}

test "SIGNEXTEND: extend byte 15 positive large number" {
    const large = (@as(u256, 0x7FFF) << 120) | 0x123456789ABCDEF;
    try run_signextend_test(std.testing.allocator, 15, large);
}

test "SIGNEXTEND: extend with MAX byte number" {
    try run_signextend_test(std.testing.allocator, std.math.maxInt(u256), 0xFF);
}

test "SIGNEXTEND: extend byte 30 of near-max value" {
    const near_max = std.math.maxInt(u256) - 0xFF;
    try run_signextend_test(std.testing.allocator, 30, near_max);
}

test "SIGNEXTEND: alternating bit pattern byte 0" {
    try run_signextend_test(std.testing.allocator, 0, 0xAA);
}

test "SIGNEXTEND: alternating bit pattern byte 1" {
    try run_signextend_test(std.testing.allocator, 1, 0xAAAA);
}

test "SIGNEXTEND: all ones pattern byte 3" {
    try run_signextend_test(std.testing.allocator, 3, 0xFFFFFFFF);
}

test "SIGNEXTEND: mixed pattern byte 7" {
    try run_signextend_test(std.testing.allocator, 7, 0xDEADBEEFCAFEBABE);
}

test "SIGNEXTEND: power of 2 minus 1 byte 3" {
    try run_signextend_test(std.testing.allocator, 3, ((@as(u256, 1) << 32) - 1));
}

test "SIGNEXTEND: near u64 boundary" {
    const near_u64 = @as(u256, std.math.maxInt(u64));
    try run_signextend_test(std.testing.allocator, 7, near_u64);
}

test "SIGNEXTEND: exactly u64 max byte 8" {
    const u64_max = @as(u256, std.math.maxInt(u64));
    try run_signextend_test(std.testing.allocator, 8, u64_max);
}

test "SIGNEXTEND: 256-bit value byte 31" {
    const max_256 = std.math.maxInt(u256);
    try run_signextend_test(std.testing.allocator, 31, max_256);
}

fn run_signextend_test_with_jump(allocator: std.mem.Allocator, byte_num: u256, value: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, value);
    try common.appendPushU256(allocator, &buf, byte_num);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x0b);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = blk: {
        if (byte_num >= 31) break :blk value;
        const bit_index: u8 = @intCast(byte_num * 8 + 7);
        const sign_bit = (value >> bit_index) & 1;
        const mask = (@as(u256, 1) << (bit_index + 1)) - 1;
        break :blk if (sign_bit == 1) (value | ~mask) else (value & mask);
    };
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "SIGNEXTEND with JUMP: basic byte 0 of 0xFF" {
    try run_signextend_test_with_jump(std.testing.allocator, 0, 0xFF);
}

test "SIGNEXTEND with JUMP: byte 1 of 0x8000" {
    try run_signextend_test_with_jump(std.testing.allocator, 1, 0x8000);
}

test "SIGNEXTEND with JUMP: byte 7 of large value" {
    try run_signextend_test_with_jump(std.testing.allocator, 7, 0xDEADBEEFCAFEBABE);
}

test "SIGNEXTEND with JUMP: byte 31 of MAX" {
    try run_signextend_test_with_jump(std.testing.allocator, 31, std.math.maxInt(u256));
}

test "SIGNEXTEND with JUMP: edge case byte > 31" {
    try run_signextend_test_with_jump(std.testing.allocator, 100, 0x123456789ABCDEF0);
}
