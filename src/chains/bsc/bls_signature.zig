//! BSC precompile `0x66`: BLS12-381 signature verification (BEP-126 fast finality votes).
//!
//! Mirrors `bnb-chain/bsc` `core/vm/contracts.go` `blsSignatureVerify`:
//! input `msg hash (32) || signature (96) || public keys (48 each, at least one)`,
//! gas `1000 + 3500 * keys`. Malformed input, an undecodable signature, or an invalid
//! public key returns `ErrExecutionReverted` (only the required gas is charged). A
//! well-formed input returns `0x01` when the signature verifies and empty output otherwise.
//! One key uses `Verify`; several keys use `FastAggregateVerify` (keys may repeat).

const std = @import("std");
const crypto = @import("crypto");
const outcome_mod = @import("outcome.zig");

pub const Outcome = outcome_mod.Outcome;
/// BLS key, signature, and aggregation primitives backing this precompile.
pub const backend = crypto.bls_signature;
const bls = backend;

/// `params.BlsSignatureVerifyBaseGas`.
pub const BASE_GAS: u64 = 1_000;
/// `params.BlsSignatureVerifyPerKeyGas`.
pub const PER_KEY_GAS: u64 = 3_500;
pub const MSG_HASH_LENGTH: usize = 32;
pub const SIGNATURE_LENGTH: usize = 96;
pub const PUBLIC_KEY_LENGTH: usize = 48;
const PREFIX_LENGTH: usize = MSG_HASH_LENGTH + SIGNATURE_LENGTH;

/// Number of public keys in a well-formed input, or null when the framing is wrong.
pub fn publicKeyCount(input_len: usize) ?usize {
    if (input_len <= PREFIX_LENGTH) return null;
    const keys_len = input_len - PREFIX_LENGTH;
    if (keys_len % PUBLIC_KEY_LENGTH != 0) return null;
    return keys_len / PUBLIC_KEY_LENGTH;
}

/// `blsSignatureVerify.RequiredGas`.
pub fn requiredGas(input_len: usize) u64 {
    const count = publicKeyCount(input_len) orelse return BASE_GAS;
    return BASE_GAS +| (@as(u64, count) *| PER_KEY_GAS);
}

/// `blsSignatureVerify.Run` with geth exit classes.
pub fn run(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) std.mem.Allocator.Error!Outcome {
    const gas = requiredGas(input.len);
    if (gas_limit < gas) return Outcome.halted(gas_limit);
    const count = publicKeyCount(input.len) orelse return Outcome.reverted(gas);
    const msg = input[0..MSG_HASH_LENGTH];
    const signature = bls.Signature.fromBytes(input[MSG_HASH_LENGTH..PREFIX_LENGTH]) catch {
        return Outcome.reverted(gas);
    };
    const keys = try allocator.alloc(bls.PublicKey, count);
    defer allocator.free(keys);
    for (keys, 0..) |*key, index| {
        const start = PREFIX_LENGTH + index * PUBLIC_KEY_LENGTH;
        key.* = bls.PublicKey.fromBytes(input[start..][0..PUBLIC_KEY_LENGTH]) catch {
            return Outcome.reverted(gas);
        };
    }
    const valid = if (count > 1)
        signature.fastAggregateVerify(keys, msg)
    else
        signature.verify(&keys[0], msg);
    if (!valid) return Outcome.ok(gas, &.{});
    const output = try allocator.alloc(u8, 1);
    output[0] = 0x01;
    return Outcome.ok(gas, output);
}

/// Stateless precompile ABI adapter (every failure burns all gas; see `outcome.toRaw`).
pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) outcome_mod.PrecompileError!outcome_mod.PrecompileResult {
    return outcome_mod.toRaw(try run(allocator, input, gas_limit));
}

const testing = std.testing;

/// Build `msg || aggregate signature || keys` signed by seeds `1..=signers`.
fn buildInput(buf: []u8, msg: *const [32]u8, comptime signers: usize) usize {
    var signatures: [signers][SIGNATURE_LENGTH]u8 = undefined;
    @memcpy(buf[0..32], msg);
    for (0..signers) |i| {
        const seed: [32]u8 = @splat(@intCast(i + 1));
        const secret = bls.SecretKey.fromSeed(&seed);
        signatures[i] = secret.sign(msg);
        @memcpy(buf[PREFIX_LENGTH + i * PUBLIC_KEY_LENGTH ..][0..PUBLIC_KEY_LENGTH], &secret.publicKeyBytes());
    }
    const aggregate = bls.aggregateSignatures(&signatures) catch signatures[0];
    @memcpy(buf[32..PREFIX_LENGTH], &aggregate);
    return PREFIX_LENGTH + signers * PUBLIC_KEY_LENGTH;
}

test "blsSignatureVerify gas is 1000 + 3500 per key and 1000 for malformed framing" {
    try testing.expectEqual(@as(u64, 1_000), requiredGas(0));
    try testing.expectEqual(@as(u64, 1_000), requiredGas(128));
    try testing.expectEqual(@as(u64, 1_000), requiredGas(129));
    try testing.expectEqual(@as(u64, 4_500), requiredGas(176));
    try testing.expectEqual(@as(u64, 8_000), requiredGas(224));
    try testing.expectEqual(@as(?usize, null), publicKeyCount(128));
    try testing.expectEqual(@as(?usize, 3), publicKeyCount(128 + 144));
}

test "blsSignatureVerify accepts single and aggregate signatures and returns 0x01" {
    const msg: [32]u8 = @splat(0x42);
    var buf: [PREFIX_LENGTH + 4 * PUBLIC_KEY_LENGTH]u8 = undefined;
    inline for ([_]usize{ 1, 2, 4 }) |signers| {
        const len = buildInput(&buf, &msg, signers);
        const result = try run(testing.allocator, buf[0..len], 100_000);
        defer testing.allocator.free(result.output);
        try testing.expectEqual(outcome_mod.Status.success, result.status);
        try testing.expectEqual(BASE_GAS + signers * PER_KEY_GAS, result.gas_used);
        try testing.expectEqualSlices(u8, &.{0x01}, result.output);
    }
}

test "blsSignatureVerify returns empty output for a wrong message and reverts on bad encodings" {
    const msg: [32]u8 = @splat(0x42);
    var buf: [PREFIX_LENGTH + 2 * PUBLIC_KEY_LENGTH]u8 = undefined;
    const len = buildInput(&buf, &msg, 2);

    var wrong = buf;
    wrong[0] ^= 0xff;
    const mismatch = try run(testing.allocator, wrong[0..len], 100_000);
    try testing.expectEqual(outcome_mod.Status.success, mismatch.status);
    try testing.expectEqual(@as(usize, 0), mismatch.output.len);
    try testing.expectEqual(@as(u64, 8_000), mismatch.gas_used);

    // One of two keys dropped: still well-formed, signature no longer verifies.
    const partial = try run(testing.allocator, buf[0 .. len - PUBLIC_KEY_LENGTH], 100_000);
    try testing.expectEqual(outcome_mod.Status.success, partial.status);
    try testing.expectEqual(@as(usize, 0), partial.output.len);

    // Framing errors revert and charge the base gas only.
    for ([_]usize{ 0, PREFIX_LENGTH, len - 1 }) |bad_len| {
        const r = try run(testing.allocator, buf[0..bad_len], 100_000);
        try testing.expectEqual(outcome_mod.Status.revert, r.status);
        try testing.expectEqual(BASE_GAS, r.gas_used);
    }

    // Undecodable signature and infinity public key revert at the per-key price.
    var bad_sig = buf;
    @memset(bad_sig[32..PREFIX_LENGTH], 0);
    const sig_result = try run(testing.allocator, bad_sig[0..len], 100_000);
    try testing.expectEqual(outcome_mod.Status.revert, sig_result.status);
    try testing.expectEqual(@as(u64, 8_000), sig_result.gas_used);
    var inf_key = buf;
    @memset(inf_key[PREFIX_LENGTH..][0..PUBLIC_KEY_LENGTH], 0);
    inf_key[PREFIX_LENGTH] = 0xc0;
    const key_result = try run(testing.allocator, inf_key[0..len], 100_000);
    try testing.expectEqual(outcome_mod.Status.revert, key_result.status);
    try testing.expectError(error.InvalidInput, execute(testing.allocator, inf_key[0..len], 100_000));

    // Too little gas burns everything.
    const oog = try run(testing.allocator, buf[0..len], 7_999);
    try testing.expectEqual(outcome_mod.Status.halt, oog.status);
    try testing.expectEqual(@as(u64, 7_999), oog.gas_used);
}

test "blsSignatureVerify accepts the Ethereum consensus-spec bls/verify vector" {
    // Ethereum consensus-spec-tests `bls/verify` valid vector for message `0xab..ab`.
    var input: [176]u8 = undefined;
    _ = try std.fmt.hexToBytes(input[0..32], "abababababababababababababababababababababababababababababababab");
    _ = try std.fmt.hexToBytes(input[32..128], "91347bccf740d859038fcdcaf233eeceb2a436bcaaee9b2aa3bfb70efe29dfb2" ++
        "677562ccbea1c8e061fb9971b0753c240622fab78489ce96768259fc01360346" ++
        "da5b9f579e5da0d941e4c6ba18a0e64906082375394f337fa1af2b7127b0d121");
    _ = try std.fmt.hexToBytes(input[128..176], "a491d1b0ecd9bb917989f0e74f0dea0422eac4a873e5e2644f368dffb9a6e20f" ++
        "d6e10c1b77654d067c0618f6e5a7f79a");
    const result = try run(testing.allocator, &input, 4_500);
    defer testing.allocator.free(result.output);
    try testing.expectEqual(outcome_mod.Status.success, result.status);
    try testing.expectEqualSlices(u8, &.{0x01}, result.output);
}
