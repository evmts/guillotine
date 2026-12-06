const std = @import("std");
const crypto = @import("crypto");
const PrecompileError = @import("common.zig").PrecompileError;
const backend_error = @import("bls12_backend_error.zig");
const PrecompileResult = @import("common.zig").PrecompileResult;

/// Gas costs for BLS12-381 pairing
pub const BASE_GAS: u64 = 37700;
pub const PER_PAIR_GAS: u64 = 32600;

/// 0x0F: BLS12_PAIRING_CHECK - BLS12-381 pairing check
pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    // EIP-2537: empty input is an error.
    if (input.len % 384 != 0 or input.len == 0) {
        return error.InvalidInput;
    }

    const k: u64 = input.len / 384;
    const pair_gas = std.math.mul(u64, PER_PAIR_GAS, k) catch return error.OutOfGas;
    const gas_cost = std.math.add(u64, BASE_GAS, pair_gas) catch return error.OutOfGas;

    if (gas_limit < gas_cost) {
        return error.OutOfGas;
    }

    const output = try allocator.alloc(u8, 32);
    errdefer allocator.free(output);
    @memset(output, 0);

    const success = crypto.Crypto.bls12_381.pairingCheck(input) catch |err| {
        return backend_error.precompileError(err, error.InvalidPairing);
    };

    if (success) {
        output[31] = 1;
    }

    return PrecompileResult{
        .output = output,
        .gas_used = gas_cost,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "bls12_pairing - empty input is an error" {
    // EIP-2537: "must return an error if the input is empty", whatever gas is supplied.
    const input = [_]u8{};
    try std.testing.expectError(error.InvalidInput, execute(std.testing.allocator, &input, 1_000_000));
    try std.testing.expectError(error.InvalidInput, execute(std.testing.allocator, &input, 0));
}

test "bls12_pairing - single pair exact gas" {
    // Single pair of points at infinity: e(O, O) = 1 -> returns 32-byte 1.
    const input = @as([384]u8, @splat(0));
    const expected_gas = BASE_GAS + PER_PAIR_GAS;
    const res = try execute(std.testing.allocator, &input, expected_gas);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqual(expected_gas, res.gas_used);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqual(@as(u8, 1), res.output[31]);
}

test "bls12_pairing - single pair insufficient gas" {
    const input = @as([384]u8, @splat(0));
    const expected_gas = BASE_GAS + PER_PAIR_GAS;
    const result = execute(std.testing.allocator, &input, expected_gas - 1);
    try std.testing.expectError(error.OutOfGas, result);
}

test "bls12_pairing - two pairs exact gas" {
    const input = @as([768]u8, @splat(0));
    const expected_gas = BASE_GAS + 2 * PER_PAIR_GAS;
    const res = try execute(std.testing.allocator, &input, expected_gas);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqual(expected_gas, res.gas_used);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqual(@as(u8, 1), res.output[31]);
}

test "bls12_pairing - three pairs" {
    const input = @as([1152]u8, @splat(0));
    const expected_gas = BASE_GAS + 3 * PER_PAIR_GAS;
    const res = try execute(std.testing.allocator, &input, expected_gas);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqual(expected_gas, res.gas_used);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqual(@as(u8, 1), res.output[31]);
}

test "bls12_pairing - invalid input length not multiple of 384" {
    // 383 bytes - not a multiple of 384
    const input = @as([383]u8, @splat(0));
    const result = execute(std.testing.allocator, &input, 1000000);
    try std.testing.expectError(error.InvalidInput, result);
}

test "bls12_pairing - invalid input length 1" {
    const input = [_]u8{0};
    const result = execute(std.testing.allocator, &input, 1000000);
    try std.testing.expectError(error.InvalidInput, result);
}

test "bls12_pairing - invalid input length 385" {
    const input = @as([385]u8, @splat(0));
    const result = execute(std.testing.allocator, &input, 1000000);
    try std.testing.expectError(error.InvalidInput, result);
}

test "bls12_pairing - gas cost constants validation" {
    // Verify gas cost constants match EIP-2537 specification
    try std.testing.expectEqual(@as(u64, 37700), BASE_GAS);
    try std.testing.expectEqual(@as(u64, 32600), PER_PAIR_GAS);
}

test "bls12_pairing - gas cost calculation" {
    // EIP-2537: 32600 * k + 37700
    try std.testing.expectEqual(@as(u64, 70300), BASE_GAS + 1 * PER_PAIR_GAS);
    try std.testing.expectEqual(@as(u64, 102900), BASE_GAS + 2 * PER_PAIR_GAS);
    try std.testing.expectEqual(@as(u64, 200700), BASE_GAS + 5 * PER_PAIR_GAS);
}

test "bls12_pairing - output format" {
    // One pair of points at infinity: e(O, O) = 1, so the check succeeds.
    const input = @as([384]u8, @splat(0));
    const res = try execute(std.testing.allocator, &input, BASE_GAS + PER_PAIR_GAS);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqual(BASE_GAS + PER_PAIR_GAS, res.gas_used);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    for (res.output[0..31]) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(u8, 1), res.output[31]);
}

test "bls12_pairing - large number of pairs gas calculation" {
    const k: u64 = 10;
    const input = @as([(384 * k)]u8, @splat(0));
    const expected_gas = BASE_GAS + k * PER_PAIR_GAS;

    const res = try execute(std.testing.allocator, &input, expected_gas);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqual(expected_gas, res.gas_used);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqual(@as(u8, 1), res.output[31]);
}

test "bls12_pairing - non-trivial bilinearity e(G1, G2) != 1 and e(a*G1, G2) * e(-G1, a*G2) == 1" {
    const g1_msm = @import("bls12_g1_msm.zig");
    const g2_msm = @import("bls12_g2_msm.zig");
    const allocator = std.testing.allocator;

    const p_mod: u512 = 0x1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab;
    const g1_x: u512 = 0x17f1d3a73197d7942695638c4fa9ac0fc3688c4f9774b905a14e3a3f171bac586c55e83ff97a1aeffb3af00adb22c6bb;
    const g1_y: u512 = 0x08b3f481e3aaa0f1a09e30ed741d8ae4fcf5e095d5d00af600db18cb2c04b3edd03cc744a2888ae40caa232946c5e7e1;
    const neg_g1_y: u512 = p_mod - g1_y;

    const g2_x0: u512 = 0x024aa2b2f08f0a91260805272dc51051c6e47ad4fa403b02b4510b647ae3d1770bac0326a805bbefd48056c8c121bdb8;
    const g2_x1: u512 = 0x13e02b6052719f607dacd3a088274f65596bd0d09920b61ab5da61bbdc7f5049334cf11213945d57e5ac7d055d042b7e;
    const g2_y0: u512 = 0x0ce5d527727d6e118cc9cdc6da2e351aadfd9baa8cbdd3a76d429a695160d12c923ac9cc3baca289e193548608b82801;
    const g2_y1: u512 = 0x0606c4a02ea734cc32acd2b02bc28b99cb3e287e85a763af267492ab572e99ab3f370d275cec1da1aaa9075ff05f79be;

    var g1: [128]u8 = @splat(0);
    std.mem.writeInt(u512, g1[0..64], g1_x, .big);
    std.mem.writeInt(u512, g1[64..128], g1_y, .big);

    var neg_g1: [128]u8 = @splat(0);
    std.mem.writeInt(u512, neg_g1[0..64], g1_x, .big);
    std.mem.writeInt(u512, neg_g1[64..128], neg_g1_y, .big);

    var g2: [256]u8 = @splat(0);
    std.mem.writeInt(u512, g2[0..64], g2_x0, .big);
    std.mem.writeInt(u512, g2[64..128], g2_x1, .big);
    std.mem.writeInt(u512, g2[128..192], g2_y0, .big);
    std.mem.writeInt(u512, g2[192..256], g2_y1, .big);

    // 1. Non-degeneracy: e(G1, G2) != 1 -> returns 0x00..00.
    var single_pair: [384]u8 = undefined;
    @memcpy(single_pair[0..128], &g1);
    @memcpy(single_pair[128..384], &g2);
    const single_res = try execute(allocator, &single_pair, BASE_GAS + PER_PAIR_GAS);
    defer allocator.free(single_res.output);
    try std.testing.expectEqual(@as(usize, 32), single_res.output.len);
    for (single_res.output) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    // 2. Compute a*G1 and a*G2 for scalar a = 7 using EIP-2537 MSM precompiles.
    var scalar: [32]u8 = @splat(0);
    scalar[31] = 7;

    var g1_mul_in: [160]u8 = undefined;
    @memcpy(g1_mul_in[0..128], &g1);
    @memcpy(g1_mul_in[128..160], &scalar);
    const a_g1 = try g1_msm.execute(allocator, &g1_mul_in, 100_000);
    defer allocator.free(a_g1.output);

    var g2_mul_in: [288]u8 = undefined;
    @memcpy(g2_mul_in[0..256], &g2);
    @memcpy(g2_mul_in[256..288], &scalar);
    const a_g2 = try g2_msm.execute(allocator, &g2_mul_in, 100_000);
    defer allocator.free(a_g2.output);

    // 3. Bilinearity: e(7*G1, G2) * e(-G1, 7*G2) == 1 -> returns 0x00..01.
    var bilinear_in: [768]u8 = undefined;
    @memcpy(bilinear_in[0..128], a_g1.output[0..128]);
    @memcpy(bilinear_in[128..384], &g2);
    @memcpy(bilinear_in[384..512], &neg_g1);
    @memcpy(bilinear_in[512..768], a_g2.output[0..256]);
    const bi_res = try execute(allocator, &bilinear_in, BASE_GAS + 2 * PER_PAIR_GAS);
    defer allocator.free(bi_res.output);
    try std.testing.expectEqual(@as(usize, 32), bi_res.output.len);
    for (bi_res.output[0..31]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    try std.testing.expectEqual(@as(u8, 1), bi_res.output[31]);
}

test "bls12_pairing - output size consistency" {
    const test_sizes = [_]usize{ 384, 768, 1152 };

    for (test_sizes) |size| {
        const input = try std.testing.allocator.alloc(u8, size);
        defer std.testing.allocator.free(input);
        @memset(input, 0);

        const k = size / 384;
        const gas = BASE_GAS + k * PER_PAIR_GAS;

        const res = try execute(std.testing.allocator, input, gas);
        defer std.testing.allocator.free(res.output);
        try std.testing.expectEqual(gas, res.gas_used);
        try std.testing.expectEqual(@as(usize, 32), res.output.len);
        try std.testing.expectEqual(@as(u8, 1), res.output[31]);
    }
}

test "EIP-2537 pairing rejects padding and noncanonical field elements without leaking" {
    var input = @as([384]u8, @splat(0));
    const modulus: u512 = 0x1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab;
    for (0..6) |slot| {
        const offset = slot * 64;
        for (0..16) |padding| {
            input[offset + padding] = 1;
            try std.testing.expectError(error.InvalidPairing, execute(std.testing.allocator, &input, 1_000_000));
            input[offset + padding] = 0;
        }
        std.mem.writeInt(u512, input[offset..][0..64], modulus, .big);
        try std.testing.expectError(error.InvalidPairing, execute(std.testing.allocator, &input, 1_000_000));
        @memset(input[offset..][0..64], 0);
    }
}
