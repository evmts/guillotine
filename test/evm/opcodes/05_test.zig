const std = @import("std");
const common = @import("common.zig");

// Helper function to convert signed integer to two's complement u256
fn toU256(value: i256) u256 {
    if (value >= 0) {
        return @as(u256, @intCast(value));
    } else {
        return @as(u256, @bitCast(value));
    }
}

// Constants for testing
const SIGN_BIT: u256 = @as(u256, 1) << 255;
const MIN_SIGNED_I256: i256 = -(@as(i256, 1) << 255);
const MAX_SIGNED_I256: i256 = (@as(i256, 1) << 255) - 1;
const NEG_ONE: u256 = std.math.maxInt(u256); // 0xFFFFFFFF...FFFF

test "SDIV: basic signed division (-10 / 2 = -5)" {
    try run_sdiv_test(std.testing.allocator, toU256(-10), toU256(2));
}

fn run_sdiv_test(allocator: std.mem.Allocator, a: u256, b: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    try buf.append(allocator, 0x05);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = blk: {
        if (b == 0) break :blk 0;
        const sa: i256 = @bitCast(a);
        const sb: i256 = @bitCast(b);
        if (sa == std.math.minInt(i256) and sb == -1) break :blk a;
        break :blk @bitCast(@divTrunc(sa, sb));
    };
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "SDIV: division by zero (-42 / 0 = 0)" {
    try run_sdiv_test(std.testing.allocator, toU256(-42), 0);
}

test "SDIV: zero divided by negative (0 / -5 = 0)" {
    try run_sdiv_test(std.testing.allocator, 0, toU256(-5));
}

test "SDIV: zero divided by zero (0 / 0 = 0)" {
    try run_sdiv_test(std.testing.allocator, 0, 0);
}

test "SDIV: positive divided by negative (10 / -2 = -5)" {
    try run_sdiv_test(std.testing.allocator, 10, toU256(-2));
}

test "SDIV: negative divided by positive (-20 / 4 = -5)" {
    try run_sdiv_test(std.testing.allocator, toU256(-20), 4);
}

test "SDIV: negative divided by negative (-15 / -3 = 5)" {
    try run_sdiv_test(std.testing.allocator, toU256(-15), toU256(-3));
}

test "SDIV: positive divided by positive (18 / 3 = 6)" {
    try run_sdiv_test(std.testing.allocator, 18, 3);
}

test "SDIV: division by one (123 / 1 = 123)" {
    try run_sdiv_test(std.testing.allocator, 123, 1);
}

test "SDIV: division by negative one (123 / -1 = -123)" {
    try run_sdiv_test(std.testing.allocator, 123, NEG_ONE);
}

test "SDIV: negative division by negative one (-123 / -1 = 123)" {
    try run_sdiv_test(std.testing.allocator, toU256(-123), NEG_ONE);
}

test "SDIV: MIN_INT divided by -1 (overflow case)" {
    // MIN_SIGNED / -1 should return MIN_SIGNED (overflow protection)
    try run_sdiv_test(std.testing.allocator, SIGN_BIT, NEG_ONE);
}

test "SDIV: MIN_INT divided by 1" {
    try run_sdiv_test(std.testing.allocator, SIGN_BIT, 1);
}

test "SDIV: MAX_INT divided by -1" {
    const max_positive = SIGN_BIT - 1; // 0x7FFF...FFFF
    try run_sdiv_test(std.testing.allocator, max_positive, NEG_ONE);
}

test "SDIV: sign bit edge case (-1 / 2 = 0)" {
    try run_sdiv_test(std.testing.allocator, NEG_ONE, 2);
}

test "SDIV: near zero negative (-1 / -2 = 0)" {
    try run_sdiv_test(std.testing.allocator, NEG_ONE, toU256(-2));
}

test "SDIV: large positive division (100000 / 1000 = 100)" {
    try run_sdiv_test(std.testing.allocator, 100000, 1000);
}

test "SDIV: large negative division (-100000 / 1000 = -100)" {
    try run_sdiv_test(std.testing.allocator, toU256(-100000), 1000);
}

test "SDIV: large mixed division (100000 / -1000 = -100)" {
    try run_sdiv_test(std.testing.allocator, 100000, toU256(-1000));
}

test "SDIV: large negative mixed (-100000 / -1000 = 100)" {
    try run_sdiv_test(std.testing.allocator, toU256(-100000), toU256(-1000));
}

test "SDIV: remainder truncation positive (17 / 5 = 3)" {
    try run_sdiv_test(std.testing.allocator, 17, 5);
}

test "SDIV: remainder truncation negative (-17 / 5 = -3)" {
    try run_sdiv_test(std.testing.allocator, toU256(-17), 5);
}

test "SDIV: remainder truncation mixed positive (17 / -5 = -3)" {
    try run_sdiv_test(std.testing.allocator, 17, toU256(-5));
}

test "SDIV: remainder truncation both negative (-17 / -5 = 3)" {
    try run_sdiv_test(std.testing.allocator, toU256(-17), toU256(-5));
}

test "SDIV: powers of 2 signed (256 / 16 = 16)" {
    try run_sdiv_test(std.testing.allocator, 256, 16);
}

test "SDIV: powers of 2 negative (-256 / 16 = -16)" {
    try run_sdiv_test(std.testing.allocator, toU256(-256), 16);
}

test "SDIV: near 64-bit boundary positive" {
    const near_u64 = @as(u256, std.math.maxInt(u64));
    try run_sdiv_test(std.testing.allocator, near_u64, 2);
}

test "SDIV: near 64-bit boundary negative" {
    const near_u64 = @as(u256, std.math.maxInt(u64));
    try run_sdiv_test(std.testing.allocator, toU256(-@as(i256, @intCast(near_u64))), 2);
}

test "SDIV: alternating bit pattern" {
    const pattern1 = 0xAAAAAAAAAAAAAAAA;
    const pattern2 = 0x5555555555555555;
    try run_sdiv_test(std.testing.allocator, pattern1, pattern2);
}

test "SDIV: large 256-bit positive beyond u64" {
    const large_pos = (@as(u256, 1) << 100) + (@as(u256, 0xDEADBEEF) << 50);
    const divisor = (@as(u256, 1) << 70) + 0xCAFEBABE;
    try run_sdiv_test(std.testing.allocator, large_pos, divisor);
}

test "SDIV: large 256-bit negative beyond u64" {
    // Create a negative number beyond i64 range
    const large_neg = toU256(-(@as(i256, 1) << 100));
    const divisor = (@as(u256, 1) << 70);
    try run_sdiv_test(std.testing.allocator, large_neg, divisor);
}

test "SDIV: very large 256-bit mixed signs" {
    const huge_pos = (@as(u256, 1) << 200) + (@as(u256, 1) << 150);
    const huge_neg_divisor = toU256(-(@as(i256, 1) << 180));
    try run_sdiv_test(std.testing.allocator, huge_pos, huge_neg_divisor);
}

test "SDIV: near max positive 256-bit" {
    const near_max = (SIGN_BIT - 1) / 3; // Max positive / 3
    try run_sdiv_test(std.testing.allocator, near_max, 3);
}

test "SDIV: exact division large numbers" {
    const dividend = (@as(u256, 1) << 128) + (@as(u256, 1) << 64);
    const divisor = (@as(u256, 1) << 64);
    try run_sdiv_test(std.testing.allocator, dividend, divisor);
}

test "SDIV: edge case with high bits set" {
    // Test with number that has sign bit set but should be treated as negative
    const high_bits = SIGN_BIT | 0x1234;
    try run_sdiv_test(std.testing.allocator, high_bits, 2);
}

test "SDIV: small dividend large divisor (-5 / 1000000 = 0)" {
    try run_sdiv_test(std.testing.allocator, toU256(-5), 1000000);
}

test "SDIV: very large numbers within signed range" {
    // Use largest positive signed value
    const large_pos = (SIGN_BIT - 1) / 2;  // Half of max positive
    try run_sdiv_test(std.testing.allocator, large_pos, 2);
}

fn run_sdiv_test_with_jump(allocator: std.mem.Allocator, a: u256, b: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    const jump_dest: u8 = @intCast(buf.items.len + 3);
    try buf.appendSlice(allocator, &[_]u8{ 0x60, jump_dest, 0x56, 0x5b });
    try buf.append(allocator, 0x05);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = blk: {
        if (b == 0) break :blk 0;
        const sa: i256 = @bitCast(a);
        const sb: i256 = @bitCast(b);
        if (sa == std.math.minInt(i256) and sb == -1) break :blk a;
        break :blk @bitCast(@divTrunc(sa, sb));
    };
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "SDIV with JUMP: basic signed division (-20 / 4 = -5)" {
    try run_sdiv_test_with_jump(std.testing.allocator, toU256(-20), 4);
}

test "SDIV with JUMP: division by zero (-100 / 0 = 0)" {
    try run_sdiv_test_with_jump(std.testing.allocator, toU256(-100), 0);
}

test "SDIV with JUMP: MIN_INT overflow case" {
    // MIN_SIGNED / -1 should return MIN_SIGNED (overflow protection)
    try run_sdiv_test_with_jump(std.testing.allocator, SIGN_BIT, NEG_ONE);
}

test "SDIV with JUMP: large negative numbers (-200000 / -1000 = 200)" {
    try run_sdiv_test_with_jump(std.testing.allocator, toU256(-200000), toU256(-1000));
}

test "SDIV with JUMP: sign alternation (12345 / -67 = -184)" {
    try run_sdiv_test_with_jump(std.testing.allocator, 12345, toU256(-67));
}

test "SDIV with JUMP: large positive beyond u64" {
    const huge = (@as(u256, 1) << 150) + (@as(u256, 1) << 100);
    const big_divisor = (@as(u256, 1) << 80);
    try run_sdiv_test_with_jump(std.testing.allocator, huge, big_divisor);
}

test "SDIV with JUMP: large negative beyond u64" {
    const huge_neg = toU256(-(@as(i256, 1) << 120));
    const divisor = (@as(u256, 1) << 65);
    try run_sdiv_test_with_jump(std.testing.allocator, huge_neg, divisor);
}

test "SDIV with JUMP: very large 256-bit operations" {
    const massive = (@as(u256, 1) << 240) + (@as(u256, 0xFEEDFACE) << 200);
    const big_div = (@as(u256, 1) << 190) + (@as(u256, 0xDEADBEEF) << 150);
    try run_sdiv_test_with_jump(std.testing.allocator, massive, big_div);
}

test "SDIV: long-division boundary operands in both orders" {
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
        try run_sdiv_test(std.testing.allocator, pair[0], pair[1]);
        try run_sdiv_test(std.testing.allocator, pair[1], pair[0]);
    }
}
