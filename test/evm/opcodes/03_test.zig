const std = @import("std");
const common = @import("common.zig");

test "SUB: basic (10 - 3 = 7)" {
    try run_sub_test(std.testing.allocator, 10, 3);
}

fn run_sub_test(allocator: std.mem.Allocator, a: u256, b: u256) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try common.appendPushU256(allocator, &buf, b);
    try common.appendPushU256(allocator, &buf, a);
    try buf.append(allocator, 0x03);
    try common.appendReturnTop32(allocator, &buf);
    const expected: u256 = a -% b;
    _ = try common.expectDifferential(allocator, buf.items, .{
        .expected_success = true,
        .expected_word = expected,
    });
}

test "SUB: zero result (5 - 5 = 0)" {
    try run_sub_test(std.testing.allocator, 5, 5);
}

test "SUB: subtract zero (8 - 0 = 8)" {
    try run_sub_test(std.testing.allocator, 8, 0);
}

test "SUB: subtract from zero (0 - 1 wraps to MAX)" {
    try run_sub_test(std.testing.allocator, 0, 1);
}

test "SUB: large numbers (1000000 - 999999 = 1)" {
    try run_sub_test(std.testing.allocator, 1000000, 999999);
}

test "SUB: underflow wrapping (3 - 10)" {
    try run_sub_test(std.testing.allocator, 3, 10);
}

test "SUB: MAX_U256 - 1" {
    try run_sub_test(std.testing.allocator, std.math.maxInt(u256), 1);
}

test "SUB: half of MAX_U256" {
    const max = std.math.maxInt(u256);
    const half = max / 2;
    try run_sub_test(std.testing.allocator, max, half);
}

test "SUB: wrapping with large values" {
    const large = std.math.maxInt(u256) - 100;
    try run_sub_test(std.testing.allocator, 50, large);
}

test "SUB: edge case near boundary" {
    try run_sub_test(std.testing.allocator, 1, 2);
}
