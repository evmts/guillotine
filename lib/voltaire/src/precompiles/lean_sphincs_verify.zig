//! Keccak-256 LeanSphincs Precompile (0x0204) — Opt-In Stateless Hash-Based Signature Verification
//!
//! Verifies 128-bit FIPS-205-class Keccak-256 LeanSphincs V2 signatures (`fast_128` = 17,088B,
//! `small_128` = 13,168B).
//!
//! Input ABI: `preset_id (1B: 0=128f, 1=128s) || public_key (32B) || signature (sig_bytes) || message (...)`
//! Output: 32-byte ABI bool (`0x...01` valid, `0x...00` invalid).
//!
//! Gas: `LEAN_SPHINCS_BASE_GAS` (150,000) + `6 * ceil(msg.len / 32)` (Keccak256 per-word metering).

const std = @import("std");
const crypto = @import("crypto");
const lean_sphincs = crypto.lean_sphincs;
const PrecompileResult = @import("common.zig").PrecompileResult;
const PrecompileError = @import("common.zig").PrecompileError;

pub const LEAN_SPHINCS_BASE_GAS: u64 = 150_000;
pub const LEAN_SPHINCS_PER_WORD_GAS: u64 = 6;

pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    const words: u64 = (@as(u64, input.len) +| 31) / 32;
    const gas_cost = LEAN_SPHINCS_BASE_GAS +| (words *| LEAN_SPHINCS_PER_WORD_GAS);
    if (gas_limit < gas_cost) return PrecompileError.OutOfGas;

    var ok = false;
    if (input.len >= 1 + lean_sphincs.PUBLIC_KEY_LENGTH) {
        const preset: ?lean_sphincs.Preset = switch (input[0]) {
            0 => .fast_128,
            1 => .small_128,
            else => null,
        };
        if (preset) |p| {
            const sig_len = p.params().sig_bytes;
            const header_len = 1 + lean_sphincs.PUBLIC_KEY_LENGTH + sig_len;
            if (input.len >= header_len) {
                const pk: *const [lean_sphincs.PUBLIC_KEY_LENGTH]u8 = input[1 .. 1 + lean_sphincs.PUBLIC_KEY_LENGTH];
                const sig = input[1 + lean_sphincs.PUBLIC_KEY_LENGTH .. header_len];
                const msg = input[header_len..];
                ok = lean_sphincs.verify(sig, msg, pk, p);
            }
        }
    }

    const out = try allocator.alloc(u8, 32);
    @memset(out, 0);
    out[31] = if (ok) 1 else 0;
    return PrecompileResult{ .output = out, .gas_used = gas_cost };
}

test "lean_sphincs_verify precompile verifies 128-bit V2 signature and meters per-word gas" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var seed: [lean_sphincs.SEED_LENGTH]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i + 1);
    const kp = lean_sphincs.keyGenFromSeed(seed, .fast_128);
    const msg = "EIP-8141 LeanSphincs V2 precompile test";
    const sig = try lean_sphincs.sign(allocator, msg, &kp.secret_key, .fast_128, null);
    defer allocator.free(sig);

    const input = try allocator.alloc(u8, 1 + lean_sphincs.PUBLIC_KEY_LENGTH + sig.len + msg.len);
    defer allocator.free(input);
    input[0] = 0;
    @memcpy(input[1..33], &kp.public_key);
    @memcpy(input[33 .. 33 + sig.len], sig);
    @memcpy(input[33 + sig.len ..], msg);

    try testing.expectError(PrecompileError.OutOfGas, execute(allocator, input, LEAN_SPHINCS_BASE_GAS));

    const res = try execute(allocator, input, 500_000);
    defer allocator.free(res.output);
    try testing.expectEqual(@as(usize, 32), res.output.len);
    try testing.expectEqual(@as(u8, 1), res.output[31]);
    try testing.expect(res.gas_used > LEAN_SPHINCS_BASE_GAS);
}
