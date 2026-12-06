const std = @import("std");
const crypto = @import("crypto");
const Ripemd160 = crypto.Ripemd160;
const PrecompileError = @import("common.zig").PrecompileError;
const PrecompileResult = @import("common.zig").PrecompileResult;

/// Gas costs for RIPEMD160 precompile
pub const BASE_GAS: u64 = 600;
pub const PER_WORD_GAS: u64 = 120;

/// 0x03: RIPEMD160 - RIPEMD-160 hash function
pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    const num_words: u64 = (@as(u64, input.len) +| 31) / 32;
    const word_gas = std.math.mul(u64, PER_WORD_GAS, num_words) catch return error.OutOfGas;
    const gas_cost = std.math.add(u64, BASE_GAS, word_gas) catch return error.OutOfGas;

    if (gas_limit < gas_cost) {
        return error.OutOfGas;
    }

    const output = try allocator.alloc(u8, 32);
    @memset(output[0..12], 0); // Left-pad with zeros

    var hash_output: [20]u8 = undefined;
    Ripemd160.hash(input, &hash_output);
    @memcpy(output[12..32], &hash_output);

    return PrecompileResult{
        .output = output,
        .gas_used = gas_cost,
    };
}

test "ripemd160 - empty input" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const result = try execute(allocator, &[_]u8{}, 1000000);
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 32), result.output.len);

    // First 12 bytes should be zero padding
    for (result.output[0..12]) |byte| {
        try testing.expectEqual(@as(u8, 0), byte);
    }
}

test "ripemd160 - gas calculation one word" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([32]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_gas = BASE_GAS + PER_WORD_GAS * 1;
    try testing.expectEqual(expected_gas, result.gas_used);
}

test "ripemd160 - gas calculation two words" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([64]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_gas = BASE_GAS + PER_WORD_GAS * 2;
    try testing.expectEqual(expected_gas, result.gas_used);
}

test "ripemd160 - partial word rounds up" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([33]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_gas = BASE_GAS + PER_WORD_GAS * 2;
    try testing.expectEqual(expected_gas, result.gas_used);
}

test "ripemd160 - out of gas" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([32]u8, @splat(0));
    const required_gas = BASE_GAS + PER_WORD_GAS * 1;

    const result = execute(allocator, &input, required_gas - 1);
    try testing.expectError(error.OutOfGas, result);
}

test "ripemd160 - exact gas" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([32]u8, @splat(0));
    const required_gas = BASE_GAS + PER_WORD_GAS * 1;

    const result = try execute(allocator, &input, required_gas);
    defer result.deinit(allocator);

    try testing.expectEqual(required_gas, result.gas_used);
}

test "ripemd160 - gas constants" {
    const testing = std.testing;

    try testing.expectEqual(@as(u64, 600), BASE_GAS);
    try testing.expectEqual(@as(u64, 120), PER_WORD_GAS);
}

test "ripemd160 - output always 32 bytes" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([100]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 32), result.output.len);
}

test "ripemd160 - output left padded with zeros" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = [_]u8{ 1, 2, 3, 4, 5 };
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    // First 12 bytes should be zero
    for (result.output[0..12]) |byte| {
        try testing.expectEqual(@as(u8, 0), byte);
    }
}

test "ripemd160 - large input" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([1000]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_words = (1000 + 31) / 32;
    const expected_gas = BASE_GAS + PER_WORD_GAS * expected_words;
    try testing.expectEqual(expected_gas, result.gas_used);
}
