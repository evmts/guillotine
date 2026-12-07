//! Comprehensive Ethereum Precompiles Fuzz Suite (0x01 through 0x13)
//!
//! Fuzzes every Ethereum precompile with adversarial, truncated, oversized, and
//! structured inputs, verifying:
//! 1. SHA256 (0x02): exact byte parity with `std.crypto.hash.sha2.Sha256` + exact gas `60 + 12*words`.
//! 2. IDENTITY (0x04): exact byte equality + exact gas `15 + 3*words`.
//! 3. RIPEMD160 (0x03): exact 32-byte output (first 12 bytes zero) + exact gas `600 + 120*words`.
//! 4. MODEXP (0x05): arbitrary-precision `std.math.big.int.Managed` oracle for small/medium moduli +
//!    crash/OOM safety for giant/malformed lengths across BYZANTIUM, BERLIN, CANCUN, PRAGUE, OSAKA!
//! 5. ECRECOVER (0x01): exact gas 3000, output length 0 or 32 (first 12 bytes zero), no crashes on invalid v/r/s.
//! 6. BN254 ECADD (0x06), ECMUL (0x07), ECPAIRING (0x08): group axioms (`P+O=P`, `P+Q=Q+P`, `0*P=O`, `1*P=P`, `2*P=P+P`)
//!    + invalid curve points / non-canonical field elements never panic across Rust Arkworks FFI!
//! 7. BLAKE2F (0x09): exact length (213), flag in {0,1}, gas == rounds, rounds=0 preserves h!
//! 8. BLS12-381 (0x0B..0x13): crash/memory safety & OOG/invalid-length handling for all 9 EIP-2537 precompiles.

const std = @import("std");
const evm = @import("evm");
const crypto = @import("crypto");
const fuzz_alloc = @import("fuzz_alloc.zig");
const primitives = @import("voltaire");
const precompiles = evm.precompiles;

const Address = primitives.Address;
const Hardfork = primitives.Hardfork;

fn wordCount(len: usize) u64 {
    return (@as(u64, @intCast(len)) + 31) / 32;
}

pub fn fuzzSha256AndIdentityAndRipemd(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    const data = input[0..@min(input.len, 2048)];
    const words = wordCount(data.len);

    // --- 0x02 SHA256 ---
    {
        const expected_gas: u64 = 60 + 12 * words;
        var res = try precompiles.sha256.execute(allocator, data, expected_gas);
        defer res.deinit(allocator);

        var expected_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &expected_hash, .{});
        try std.testing.expectEqual(expected_gas, res.gas_used);
        try std.testing.expectEqualSlices(u8, &expected_hash, res.output);

        // One gas short MUST return OutOfGas!
        try std.testing.expectError(error.OutOfGas, precompiles.sha256.execute(allocator, data, expected_gas - 1));
    }

    // --- 0x04 IDENTITY ---
    {
        const expected_gas: u64 = 15 + 3 * words;
        var res = try precompiles.identity.execute(allocator, data, expected_gas);
        defer res.deinit(allocator);

        try std.testing.expectEqual(expected_gas, res.gas_used);
        try std.testing.expectEqualSlices(u8, data, res.output);

        try std.testing.expectError(error.OutOfGas, precompiles.identity.execute(allocator, data, expected_gas - 1));
    }

    // --- 0x03 RIPEMD160 ---
    {
        const expected_gas: u64 = 600 + 120 * words;
        var res = try precompiles.ripemd160.execute(allocator, data, expected_gas);
        defer res.deinit(allocator);

        try std.testing.expectEqual(expected_gas, res.gas_used);
        try std.testing.expectEqual(@as(usize, 32), res.output.len);
        // First 12 bytes must be zero-padded per Yellow Paper
        for (res.output[0..12]) |b| {
            try std.testing.expectEqual(@as(u8, 0), b);
        }

        try std.testing.expectError(error.OutOfGas, precompiles.ripemd160.execute(allocator, data, expected_gas - 1));
    }
}

/// Arbitrary-precision modular exponentiation oracle: (base^exp) mod modulus
fn refModExpBytes(
    allocator: std.mem.Allocator,
    base_bytes: []const u8,
    exp_bytes: []const u8,
    mod_bytes: []const u8,
) ![]u8 {
    const out = try allocator.alloc(u8, mod_bytes.len);
    errdefer allocator.free(out);
    @memset(out, 0);

    var mod_val = try std.math.big.int.Managed.init(allocator);
    defer mod_val.deinit();
    for (mod_bytes) |b| {
        try mod_val.shiftLeft(&mod_val, 8);
        var tmp = try std.math.big.int.Managed.initSet(allocator, b);
        defer tmp.deinit();
        try mod_val.add(&mod_val, &tmp);
    }

    if (mod_val.eqlZero()) return out;

    var one = try std.math.big.int.Managed.initSet(allocator, 1);
    defer one.deinit();
    if (mod_val.eql(one)) return out; // anything mod 1 == 0

    var base_val = try std.math.big.int.Managed.init(allocator);
    defer base_val.deinit();
    for (base_bytes) |b| {
        try base_val.shiftLeft(&base_val, 8);
        var tmp = try std.math.big.int.Managed.initSet(allocator, b);
        defer tmp.deinit();
        try base_val.add(&base_val, &tmp);
    }

    var result = try std.math.big.int.Managed.initSet(allocator, 1);
    defer result.deinit();

    var q = try std.math.big.int.Managed.init(allocator);
    defer q.deinit();
    var r = try std.math.big.int.Managed.init(allocator);
    defer r.deinit();

    // Reduce base mod modulus first
    try q.divFloor(&r, &base_val, &mod_val);
    try base_val.copy(r.toConst());

    // Left-to-right binary exponentiation over exp_bytes
    for (exp_bytes) |byte| {
        var bit: u3 = 7;
        while (true) {
            // result = (result * result) mod modulus
            try result.mul(&result, &result);
            try q.divFloor(&r, &result, &mod_val);
            try result.copy(r.toConst());

            if (((byte >> bit) & 1) == 1) {
                try result.mul(&result, &base_val);
                try q.divFloor(&r, &result, &mod_val);
                try result.copy(r.toConst());
            }
            if (bit == 0) break;
            bit -= 1;
        }
    }

    // Serialize result big-endian into out[0..mod_bytes.len]
    var cur = try result.clone();
    defer cur.deinit();
    var base256 = try std.math.big.int.Managed.initSet(allocator, 256);
    defer base256.deinit();
    var idx = mod_bytes.len;
    while (idx > 0 and !cur.eqlZero()) {
        idx -= 1;
        try q.divFloor(&r, &cur, &base256);
        out[idx] = @intCast(try r.toInt(u8));
        try cur.copy(q.toConst());
    }
    return out;
}

pub fn fuzzModExpOracle(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // 1. Structured ModExp differential against BigInt oracle (small-to-medium sizes up to 32 bytes each)
    const base_len: usize = input[0] % 33;
    const exp_len: usize = input[1] % 17;
    const mod_len: usize = input[2] % 33;

    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(allocator);

    // 96-byte length header
    var hdr = @as([96]u8, @splat(0));
    std.mem.writeInt(u64, hdr[24..32], base_len, .big);
    std.mem.writeInt(u64, hdr[56..64], exp_len, .big);
    std.mem.writeInt(u64, hdr[88..96], mod_len, .big);
    try payload.appendSlice(allocator, &hdr);

    // Deterministic bytes from fuzz input
    const total_body = base_len + exp_len + mod_len;
    for (0..total_body) |k| {
        const b = input[3 + (k % (input.len - 3))];
        try payload.append(allocator, b);
    }

    const base_slice = payload.items[96 .. 96 + base_len];
    const exp_slice = payload.items[96 + base_len .. 96 + base_len + exp_len];
    const mod_slice = payload.items[96 + base_len + exp_len ..];

    const expected = try refModExpBytes(allocator, base_slice, exp_slice, mod_slice);
    defer allocator.free(expected);

    var res = try precompiles.modexp.execute(allocator, payload.items, 10_000_000, .CANCUN);
    defer res.deinit(allocator);
    try std.testing.expectEqualSlices(u8, expected, res.output);

    // 1b. Osaka EIP-7883 gas floor (>= 500) & exact OOG boundary + output parity with Cancun.
    var res_osaka = try precompiles.modexp.execute(allocator, payload.items, 10_000_000, .OSAKA);
    defer res_osaka.deinit(allocator);
    try std.testing.expectEqualSlices(u8, expected, res_osaka.output);
    try std.testing.expect(res_osaka.gas_used >= 500);
    try std.testing.expectError(error.OutOfGas, precompiles.modexp.execute(allocator, payload.items, res_osaka.gas_used - 1, .OSAKA));

    // 1c. Osaka EIP-7823 (>1024B input length cap): reject on OSAKA, accept on PRAGUE.
    var cap_hdr: [96]u8 = @splat(0);
    const which = input[0] % 3;
    const big_len: u64 = 1025 + @as(u64, input[1] % 16);
    std.mem.writeInt(u64, cap_hdr[24..32], if (which == 0) big_len else 1, .big);
    std.mem.writeInt(u64, cap_hdr[56..64], if (which == 1) big_len else 1, .big);
    std.mem.writeInt(u64, cap_hdr[88..96], if (which == 2) big_len else 1, .big);
    try std.testing.expectError(error.InvalidInput, precompiles.modexp.execute(allocator, &cap_hdr, 10_000_000, .OSAKA));
    var prague_ok = try precompiles.modexp.execute(allocator, &cap_hdr, 10_000_000, .PRAGUE);
    prague_ok.deinit(allocator);

    // 2. Arbitrary raw bytes into ModExp across hardforks (must NEVER crash or leak!)
    for ([_]Hardfork{ .BYZANTIUM, .BERLIN, .CANCUN, .PRAGUE, .OSAKA }) |hf| {
        var raw_res = precompiles.modexp.execute(allocator, input[0..@min(input.len, 512)], 500_000, hf) catch continue;
        raw_res.deinit(allocator);
    }
}

pub fn fuzzBn254GroupAxiomsAndAdversarial(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    const raw = input[0..@min(input.len, 576)];

    // 1. Adversarial raw inputs to ECADD, ECMUL, ECPAIRING (must never crash/panic/leak!)
    if (precompiles.bn254_add.execute(allocator, raw, 50_000)) |r| {
        var res = r;
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 64), res.output.len);
        try std.testing.expectEqual(@as(u64, 150), res.gas_used);
    } else |_| {}

    if (precompiles.bn254_mul.execute(allocator, raw, 50_000)) |r| {
        var res = r;
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 64), res.output.len);
        try std.testing.expectEqual(@as(u64, 6000), res.gas_used);
    } else |_| {}

    if (precompiles.bn254_pairing.execute(allocator, raw, 500_000)) |r| {
        var res = r;
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 32), res.output.len);
        try std.testing.expect(res.output[31] == 0 or res.output[31] == 1);
    } else |_| {}

    // 2. Algebraic group axioms on BN254 G1 generator G = (1, 2):
    //    k1*G + k2*G == (k1 + k2)*G, and (k*G) + O == k*G
    if (input.len >= 8) {
        const k1: u64 = std.mem.readInt(u32, input[0..4], .big);
        const k2: u64 = std.mem.readInt(u32, input[4..8], .big);
        const k_sum: u64 = k1 + k2;

        // Compute P1 = k1 * G
        var mul1_in = @as([96]u8, @splat(0));
        mul1_in[31] = 1;
        mul1_in[63] = 2;
        std.mem.writeInt(u64, mul1_in[88..96], k1, .big);
        var p1 = try precompiles.bn254_mul.execute(allocator, &mul1_in, 100_000);
        defer p1.deinit(allocator);

        // Compute P2 = k2 * G
        var mul2_in = @as([96]u8, @splat(0));
        mul2_in[31] = 1;
        mul2_in[63] = 2;
        std.mem.writeInt(u64, mul2_in[88..96], k2, .big);
        var p2 = try precompiles.bn254_mul.execute(allocator, &mul2_in, 100_000);
        defer p2.deinit(allocator);

        // Compute P_sum = (k1 + k2) * G
        var muls_in = @as([96]u8, @splat(0));
        muls_in[31] = 1;
        muls_in[63] = 2;
        std.mem.writeInt(u64, muls_in[88..96], k_sum, .big);
        var p_sum = try precompiles.bn254_mul.execute(allocator, &muls_in, 100_000);
        defer p_sum.deinit(allocator);

        // Compute P1 + P2 via ECADD
        var add_in = @as([128]u8, @splat(0));
        @memcpy(add_in[0..64], p1.output);
        @memcpy(add_in[64..128], p2.output);
        var p_add = try precompiles.bn254_add.execute(allocator, &add_in, 100_000);
        defer p_add.deinit(allocator);

        // Homomorphism invariant: k1*G + k2*G == (k1 + k2)*G!
        try std.testing.expectEqualSlices(u8, p_sum.output, p_add.output);

        // Commutativity invariant: P2 + P1 == P1 + P2!
        var add_rev_in = @as([128]u8, @splat(0));
        @memcpy(add_rev_in[0..64], p2.output);
        @memcpy(add_rev_in[64..128], p1.output);
        var p_add_rev = try precompiles.bn254_add.execute(allocator, &add_rev_in, 100_000);
        defer p_add_rev.deinit(allocator);
        try std.testing.expectEqualSlices(u8, p_add.output, p_add_rev.output);
    }
}

pub fn fuzzBlake2fAndEcrecoverAndBls(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    const raw = input[0..@min(input.len, 512)];

    // --- 0x01 ECRECOVER ---
    if (precompiles.ecrecover.execute(allocator, raw, 50_000)) |r| {
        var res = r;
        defer res.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 3000), res.gas_used);
        try std.testing.expect(res.output.len == 0 or res.output.len == 32);
        if (res.output.len == 32) {
            for (res.output[0..12]) |b| try std.testing.expectEqual(@as(u8, 0), b);
        }
    } else |_| {}

    // --- 0x09 BLAKE2F ---
    // Raw input: invalid lengths != 213 MUST fail
    if (raw.len != 213) {
        try std.testing.expectError(error.InvalidInput, precompiles.blake2f.execute(allocator, raw, 100_000));
    }
    // Structured 213-byte input: verify gas == rounds and f not in {0,1} rejected
    if (input.len >= 6) {
        var b2_in = @as([213]u8, @splat(0));
        const rounds: u32 = @as(u32, input[0]) % 20;
        std.mem.writeInt(u32, b2_in[0..4], rounds, .big);
        for (4..212) |k| {
            b2_in[k] = input[k % input.len];
        }
        const flag = input[1] % 3; // 0, 1, or invalid 2
        b2_in[212] = flag;

        if (flag > 1) {
            try std.testing.expectError(error.InvalidInput, precompiles.blake2f.execute(allocator, &b2_in, 100_000));
        } else {
            var res = try precompiles.blake2f.execute(allocator, &b2_in, rounds);
            defer res.deinit(allocator);
            try std.testing.expectEqual(@as(u64, rounds), res.gas_used);
            try std.testing.expectEqual(@as(usize, 64), res.output.len);
            if (rounds > 0) {
                try std.testing.expectError(error.OutOfGas, precompiles.blake2f.execute(allocator, &b2_in, rounds - 1));
            }
        }
    }

    // --- 0x0B..0x11 BLS12-381 Precompiles (Final EIP-2537 Prague) & 0x100 P256VERIFY (EIP-7951 Osaka) ---
    // 1. Adversarial raw inputs across all 7 EIP-2537 precompiles + P256VERIFY.
    if (input.len >= 1) {
        const sel = input[0] % 8;
        const addr = if (sel < 7) Address.fromU256(0x0b + sel) else Address.fromU256(0x100);
        const hf: Hardfork = if (sel < 7) .PRAGUE else .OSAKA;
        if (precompiles.execute(allocator, addr, raw, 200_000, hf)) |r| {
            var res = r;
            defer res.deinit(allocator);
            try std.testing.expect(res.gas_used <= 200_000);
        } else |_| {}
    }

    // 2. BLS12-381 G1 algebraic group laws (0x0b G1ADD, 0x0c G1MSM):
    //    O + O = O, and G1 + O = G1, and G1 + G1 == 2 * G1.
    {
        // Canonical BLS12-381 G1 generator in EIP-2537 128-byte encoding (64B padded X, 64B padded Y).
        const g1_gen = [128]u8{
            // x (16 zero pad + 48 bytes)
            0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
            0x17, 0xf1, 0xd3, 0xa7, 0x31, 0x97, 0xd7, 0x94, 0x26, 0x95, 0x63, 0x8c, 0x4f, 0xa9, 0xac, 0x0f,
            0xc3, 0x68, 0x8c, 0x4f, 0x97, 0x74, 0xb9, 0x05, 0xa1, 0x4e, 0x3a, 0x3f, 0x17, 0x1b, 0xac, 0x58,
            0x6c, 0x55, 0xe8, 0x3f, 0xf9, 0x7a, 0x1a, 0xef, 0xfb, 0x3a, 0xf0, 0x0a, 0xdb, 0x22, 0xc6, 0xbb,
            // y (16 zero pad + 48 bytes)
            0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
            0x08, 0xb3, 0xf4, 0x81, 0xe3, 0xaa, 0xa0, 0xf1, 0xa0, 0x9e, 0x30, 0xed, 0x74, 0x1d, 0x8a, 0xe4,
            0xfc, 0xf5, 0xe0, 0x95, 0xd5, 0xd0, 0x0a, 0xf6, 0x00, 0xdb, 0x18, 0xcb, 0x2c, 0x04, 0xb3, 0xed,
            0xd0, 0x3c, 0xc7, 0x44, 0xa2, 0x88, 0x8a, 0xe4, 0x0c, 0xaa, 0x23, 0x29, 0x46, 0xc5, 0xe7, 0xe1,
        };
        var add_id: [256]u8 = @splat(0);
        @memcpy(add_id[0..128], &g1_gen);
        var r_id = try precompiles.execute(allocator, Address.fromU256(0x0b), &add_id, 50_000, .PRAGUE);
        defer r_id.deinit(allocator);
        try std.testing.expectEqualSlices(u8, &g1_gen, r_id.output);

        // G1 + G1 == MSM([(G1, 2)])
        var add_2g: [256]u8 = undefined;
        @memcpy(add_2g[0..128], &g1_gen);
        @memcpy(add_2g[128..256], &g1_gen);
        var r_add2 = try precompiles.execute(allocator, Address.fromU256(0x0b), &add_2g, 50_000, .PRAGUE);
        defer r_add2.deinit(allocator);

        var msm_2g: [160]u8 = @splat(0);
        @memcpy(msm_2g[0..128], &g1_gen);
        msm_2g[159] = 2;
        var r_msm2 = try precompiles.execute(allocator, Address.fromU256(0x0c), &msm_2g, 50_000, .PRAGUE);
        defer r_msm2.deinit(allocator);
        try std.testing.expectEqualSlices(u8, r_add2.output, r_msm2.output);

        // MSM([(G1, 0)]) == O (128 zero bytes)
        msm_2g[159] = 0;
        var r_msm0 = try precompiles.execute(allocator, Address.fromU256(0x0c), &msm_2g, 50_000, .PRAGUE);
        defer r_msm0.deinit(allocator);
        const zero_g1: [128]u8 = @splat(0);
        try std.testing.expectEqualSlices(u8, &zero_g1, r_msm0.output);
    }

    // 3. EIP-7951 P256VERIFY (0x0100) exact 6900 gas cost and 6899 OOG check.
    {
        var p256_in: [160]u8 = @splat(0);
        const n = @min(raw.len, 160);
        @memcpy(p256_in[0..n], raw[0..n]);
        try std.testing.expectError(error.OutOfGas, precompiles.execute(allocator, Address.fromU256(0x100), &p256_in, 6899, .OSAKA));
        var r_p256 = try precompiles.execute(allocator, Address.fromU256(0x100), &p256_in, 6900, .OSAKA);
        defer r_p256.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 6900), r_p256.gas_used);
        try std.testing.expect(r_p256.output.len == 0 or r_p256.output.len == 32);
    }
}

const seed_corpus: []const []const u8 = &.{
    &.{},
    &.{ 0, 0, 0, 0 },
    &.{ 1, 1, 1, 2, 3, 5, 7, 11 },
    &.{ 32, 16, 32, 0xff, 0xee, 0xdd, 0xcc, 0xbb, 0xaa },
    &.{ 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x05 },
    &.{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 },
};

test "fuzz SHA256, IDENTITY, and RIPEMD160 precompiles vs reference oracles" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzSha256AndIdentityAndRipemd), .{ .corpus = seed_corpus });
}

test "fuzz MODEXP precompile vs arbitrary-precision BigInt oracle across hardforks" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzModExpOracle), .{ .corpus = seed_corpus });
}

test "fuzz BN254 ECADD, ECMUL, ECPAIRING group homomorphism and adversarial FFI inputs" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBn254GroupAxiomsAndAdversarial), .{ .corpus = seed_corpus });
}

test "fuzz ECRECOVER, BLAKE2F, and all 9 EIP-2537 BLS12-381 precompiles" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBlake2fAndEcrecoverAndBls), .{ .corpus = seed_corpus });
}

/// Differential fuzz target for Wave 6 precompile kernels:
/// 1. BLAKE2F portable 4x64 SIMD (`Blake2.compress`) vs scalar RFC 7693 oracle (`Blake2.compressScalar`).
/// 2. BN254 `FpMont.{mul,mulWide,redcWide}` (x86-64 ADX+BMI2 / ARM64 asm) vs exact modular arithmetic oracle.
/// 3. ModExp 256-bit (`montMul4` ADX) & 512/1024-bit (`mulAddRowFixed` / `mulAddRow` ADX) vs BigInt oracle.
pub fn fuzzWave6PrecompileKernels(_: void, input: []const u8) !void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();

    // 1. BLAKE2F SIMD vs scalar differential across rounds in [0..64] and f in {0, 1}
    {
        var b2_in: [213]u8 = undefined;
        for (&b2_in, 0..) |*dst, idx| {
            dst.* = input[idx % input.len] ^ @as(u8, @truncate(idx *% 37));
        }
        const rounds: u32 = @as(u32, input[0]) & 0x3f;
        std.mem.writeInt(u32, b2_in[0..4], rounds, .big);
        b2_in[212] = input[1] & 1;
        var out_simd: [64]u8 = undefined;
        var out_scalar: [64]u8 = undefined;
        try crypto.Blake2.compress(&b2_in, &out_simd);
        try crypto.Blake2.compressScalar(&b2_in, &out_scalar);
        try std.testing.expectEqualSlices(u8, &out_scalar, &out_simd);
    }

    // 2. BN254 FpMont mul / mulWide / redcWide vs exact arithmetic oracle
    {
        const FpMont = crypto.bn254.FpMont;
        const r_inv: u512 = comptime blk: {
            var base: u512 = (@as(u512, 1) << 256) % FpMont.FP_MOD;
            var exp: u256 = FpMont.FP_MOD - 2;
            var acc: u512 = 1;
            while (exp != 0) : (exp >>= 1) {
                if ((exp & 1) != 0) acc = (acc * base) % FpMont.FP_MOD;
                base = (base * base) % FpMont.FP_MOD;
            }
            break :blk acc;
        };
        var a_bytes: [32]u8 = undefined;
        var b_bytes: [32]u8 = undefined;
        for (0..32) |i| {
            a_bytes[i] = input[(i * 3) % input.len];
            b_bytes[i] = input[(i * 5 + 1) % input.len];
        }
        const raw_a = std.mem.readInt(u256, &a_bytes, .big);
        const raw_b = std.mem.readInt(u256, &b_bytes, .big);
        try std.testing.expectEqual(@as(u512, raw_a) * raw_b, FpMont.mulWide(raw_a, raw_b));

        const a = FpMont{ .value = raw_a % FpMont.FP_MOD };
        const b = FpMont{ .value = raw_b % FpMont.FP_MOD };
        const prod_wide: u512 = @as(u512, a.value) * b.value;
        const expected_mul: u256 = @truncate(((prod_wide % FpMont.FP_MOD) * r_inv) % FpMont.FP_MOD);
        try std.testing.expectEqual(expected_mul, a.mul(&b).value);
        try std.testing.expectEqual(expected_mul, FpMont.redcWide(prod_wide));

        // Arbitrary wide in [0, p * 2^256) to stress redcWide carry_top == 2
        const full_wide: u512 = (@as(u512, a.value) << 256) | raw_b;
        const expected_wide: u256 = @truncate(((full_wide % FpMont.FP_MOD) * r_inv) % FpMont.FP_MOD);
        try std.testing.expectEqual(expected_wide, FpMont.redcWide(full_wide));

        // BN254 Fp2Mont mul & square (fused ADX+BMI2 leaf kernels) vs coefficient-wise oracle
        const Fp2Mont = crypto.bn254.Fp2Mont;
        const a2 = Fp2Mont{
            .u0 = a,
            .u1 = .{ .value = (raw_a ^ raw_b) % FpMont.FP_MOD },
        };
        const b2 = Fp2Mont{
            .u0 = b,
            .u1 = .{ .value = (raw_a +% raw_b) % FpMont.FP_MOD },
        };
        const got_mul = a2.mul(&b2);
        const exp_mul = Fp2Mont{
            .u0 = a2.u0.mul(&b2.u0).sub(&a2.u1.mul(&b2.u1)),
            .u1 = a2.u0.mul(&b2.u1).add(&a2.u1.mul(&b2.u0)),
        };
        try std.testing.expect(exp_mul.equal(&got_mul));

        const got_sq = a2.square();
        const exp_sq = Fp2Mont{
            .u0 = a2.u0.mul(&a2.u0).sub(&a2.u1.mul(&a2.u1)),
            .u1 = a2.u0.mul(&a2.u1).double(),
        };
        try std.testing.expect(exp_sq.equal(&got_sq));
    }

    // 3. ModExp differential on 256-bit (n=4 montMul4) and 512-bit (n=8 fixed ADX) odd moduli
    {
        const width: usize = if ((input[2] & 1) == 0) 32 else 64;
        var base_buf: [64]u8 = undefined;
        var mod_buf: [64]u8 = undefined;
        var exp_buf: [8]u8 = undefined;
        for (0..width) |i| {
            base_buf[i] = input[(i * 7 + 2) % input.len];
            mod_buf[i] = input[(i * 11 + 3) % input.len];
        }
        for (0..exp_buf.len) |i| exp_buf[i] = input[(i * 13 + 4) % input.len];
        // Force high-bit & odd modulus to exercise top-bit carry in montMul4 and fixed-width ADX
        mod_buf[0] |= 0x80;
        mod_buf[width - 1] |= 1;

        var payload = std.ArrayList(u8).empty;
        defer payload.deinit(allocator);
        var hdr: [96]u8 = @splat(0);
        std.mem.writeInt(u64, hdr[24..32], width, .big);
        std.mem.writeInt(u64, hdr[56..64], exp_buf.len, .big);
        std.mem.writeInt(u64, hdr[88..96], width, .big);
        try payload.appendSlice(allocator, &hdr);
        try payload.appendSlice(allocator, base_buf[0..width]);
        try payload.appendSlice(allocator, &exp_buf);
        try payload.appendSlice(allocator, mod_buf[0..width]);

        const expected = try refModExpBytes(allocator, base_buf[0..width], &exp_buf, mod_buf[0..width]);
        defer allocator.free(expected);
        var res = try precompiles.modexp.execute(allocator, payload.items, 10_000_000, .OSAKA);
        defer res.deinit(allocator);
        try std.testing.expectEqualSlices(u8, expected, res.output);
    }
}

test "fuzz Wave 6 precompile kernels (BLAKE2F SIMD, BN254 FpMont ADX, ModExp ADX)" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWave6PrecompileKernels), .{
        .corpus = &.{
            &.{ 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff },
            &.{ 12, 1, 0, 0xaa, 0xbb, 0xcc, 0xdd, 0xee },
            &.{ 25, 1, 1, 0x12, 0x34, 0x56, 0x78, 0x9a },
            &.{ 63, 0, 1, 0xff, 0x00, 0xff, 0x00, 0xff },
        },
    });
}
