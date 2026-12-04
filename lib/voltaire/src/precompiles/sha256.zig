const std = @import("std");
const builtin = @import("builtin");
const Sha256 = std.crypto.hash.sha2.Sha256;
const PrecompileError = @import("common.zig").PrecompileError;
const PrecompileResult = @import("common.zig").PrecompileResult;

const has_comptime_hw_sha = switch (builtin.cpu.arch) {
    .aarch64 => builtin.zig_backend != .stage2_c and builtin.cpu.has(.aarch64, .sha2),
    .x86_64 => builtin.zig_backend != .stage2_c and builtin.cpu.hasAll(.x86, &.{ .sha, .avx2 }),
    else => false,
};

const use_blst_sha256 = !has_comptime_hw_sha and
    builtin.target.cpu.arch != .wasm32 and
    builtin.target.cpu.arch != .wasm64;

extern "c" fn blst_sha256(out: *[32]u8, msg: [*]const u8, msg_len: usize) void;

/// Hardware-accelerated SHA-256 hash into `out`.
///
/// Uses Zig's inlined ARMv8 SHA2 / x86 SHA-NI when enabled at compile time
/// (zero call overhead on tiny inputs), and falls back to `libblst`'s
/// runtime-dispatched CRYPTOGAMS SHA-NI / ARMv8 Crypto assembly on portable
/// native builds so shared/FFI libraries never drop to scalar SHA-256.
pub inline fn hash(input: []const u8, out: *[32]u8) void {
    if (comptime use_blst_sha256) {
        blst_sha256(out, input.ptr, input.len);
    } else {
        Sha256.hash(input, out, .{});
    }
}

/// Gas costs for SHA256 precompile
pub const BASE_GAS: u64 = 60;
pub const PER_WORD_GAS: u64 = 12;

/// 0x02: SHA256 - SHA-256 hash function
pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    // input.len / 32 cannot overflow, unlike (input.len + 31) / 32. The word
    // count is below 2^59, so the gas cost fits in u64 without saturation.
    const num_words: u64 = @as(u64, input.len / 32) + @intFromBool(input.len % 32 != 0);
    const gas_cost = BASE_GAS + PER_WORD_GAS * num_words;

    if (gas_limit < gas_cost) {
        return error.OutOfGas;
    }

    const output = try allocator.alloc(u8, 32);
    hash(input, output[0..32]);

    return PrecompileResult{
        .output = output,
        .gas_used = gas_cost,
    };
}

test "sha256 - empty input" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const result = try execute(allocator, &[_]u8{}, 1000000);
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 32), result.output.len);

    // SHA256 of empty string
    const expected = [_]u8{
        0xe3, 0xb0, 0xc4, 0x42, 0x98, 0xfc, 0x1c, 0x14,
        0x9a, 0xfb, 0xf4, 0xc8, 0x99, 0x6f, 0xb9, 0x24,
        0x27, 0xae, 0x41, 0xe4, 0x64, 0x9b, 0x93, 0x4c,
        0xa4, 0x95, 0x99, 0x1b, 0x78, 0x52, 0xb8, 0x55,
    };
    try testing.expectEqualSlices(u8, &expected, result.output);
}

test "sha256 - gas calculation one word" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([32]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_gas = BASE_GAS + PER_WORD_GAS * 1;
    try testing.expectEqual(expected_gas, result.gas_used);
}

test "sha256 - gas calculation two words" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([64]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_gas = BASE_GAS + PER_WORD_GAS * 2;
    try testing.expectEqual(expected_gas, result.gas_used);
}

test "sha256 - partial word rounds up" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([33]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_gas = BASE_GAS + PER_WORD_GAS * 2;
    try testing.expectEqual(expected_gas, result.gas_used);
}

test "sha256 - out of gas" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([32]u8, @splat(0));
    const required_gas = BASE_GAS + PER_WORD_GAS * 1;

    const result = execute(allocator, &input, required_gas - 1);
    try testing.expectError(error.OutOfGas, result);
}

test "sha256 - exact gas" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([32]u8, @splat(0));
    const required_gas = BASE_GAS + PER_WORD_GAS * 1;

    const result = try execute(allocator, &input, required_gas);
    defer result.deinit(allocator);

    try testing.expectEqual(required_gas, result.gas_used);
}

test "sha256 - gas constants" {
    const testing = std.testing;

    try testing.expectEqual(@as(u64, 60), BASE_GAS);
    try testing.expectEqual(@as(u64, 12), PER_WORD_GAS);
}

test "sha256 - output always 32 bytes" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([100]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    try testing.expectEqual(@as(usize, 32), result.output.len);
}

test "sha256 - large input" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = @as([1000]u8, @splat(0));
    const result = try execute(allocator, &input, 1000000);
    defer result.deinit(allocator);

    const expected_words = (1000 + 31) / 32;
    const expected_gas = BASE_GAS + PER_WORD_GAS * expected_words;
    try testing.expectEqual(expected_gas, result.gas_used);
}

test "sha256 - known test vector" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const input = "abc";
    const result = try execute(allocator, input, 1000000);
    defer result.deinit(allocator);

    // SHA256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
    const expected = [_]u8{
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea,
        0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
        0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c,
        0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
    };
    try testing.expectEqualSlices(u8, &expected, result.output);
}
