//! Opt-in FIPS-204 ML-DSA Signature Verification Precompile (EIP-8051 / EIP-8355).
//!
//! Input wire format:
//!   `public_key[pk_len] || signature[sig_len] || ctx_len[1] || context[ctx_len] || message[...]`
//!
//! Output:
//!   - 32-byte big-endian `1` when signature is valid
//!   - Empty slice when signature is invalid or input is malformed (matching EIP-7951 / ECRECOVER semantics)

const std = @import("std");
const crypto = @import("crypto");
const common = @import("common.zig");
const PrecompileResult = common.PrecompileResult;
const PrecompileError = common.PrecompileError;

pub const GAS_BASE_MLDSA44: u64 = 20_000;
pub const GAS_BASE_MLDSA65: u64 = 28_000;
pub const GAS_BASE_MLDSA87: u64 = 38_000;
pub const GAS_PER_WORD: u64 = 12;

pub const Level = crypto.ml_dsa.Level;

fn gasFor(level: Level, input_len: usize) u64 {
    const base: u64 = switch (level) {
        .mldsa44 => GAS_BASE_MLDSA44,
        .mldsa65 => GAS_BASE_MLDSA65,
        .mldsa87 => GAS_BASE_MLDSA87,
    };
    const words: u64 = (@as(u64, input_len) +| 31) / 32;
    return base +| (words *| GAS_PER_WORD);
}

fn verifyWithScheme(comptime Scheme: type, input: []const u8) bool {
    const header_len = Scheme.public_key_length + Scheme.signature_length + 1;
    if (input.len < header_len) return false;
    const pk = input[0..Scheme.public_key_length];
    const sig = input[Scheme.public_key_length..][0..Scheme.signature_length];
    const ctx_len: usize = input[Scheme.public_key_length + Scheme.signature_length];
    if (input.len < header_len + ctx_len) return false;
    const ctx = input[header_len .. header_len + ctx_len];
    const msg = input[header_len + ctx_len ..];
    return Scheme.verify(sig, msg, pk, ctx);
}

pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
    level: Level,
) PrecompileError!PrecompileResult {
    const gas_cost = gasFor(level, input.len);
    if (gas_limit < gas_cost) return error.OutOfGas;

    const valid = switch (level) {
        .mldsa44 => verifyWithScheme(crypto.ml_dsa.MLDSA44, input),
        .mldsa65 => verifyWithScheme(crypto.ml_dsa.MLDSA65, input),
        .mldsa87 => verifyWithScheme(crypto.ml_dsa.MLDSA87, input),
    };

    if (!valid) {
        return PrecompileResult{
            .output = try allocator.alloc(u8, 0),
            .gas_used = gas_cost,
        };
    }

    const out = try allocator.alloc(u8, 32);
    @memset(out, 0);
    out[31] = 1;
    return PrecompileResult{
        .output = out,
        .gas_used = gas_cost,
    };
}

pub fn execute44(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return execute(allocator, input, gas_limit, .mldsa44);
}

pub fn execute65(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return execute(allocator, input, gas_limit, .mldsa65);
}

pub fn execute87(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return execute(allocator, input, gas_limit, .mldsa87);
}

test "mldsa_verify precompile valid, tampered, and out-of-gas" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const kp = crypto.ml_dsa.MLDSA44.keyGenFromSeed(@splat(0x42));
    const msg = "EIP-8051 precompile verification";
    const ctx = "ctx";
    const sig = try crypto.ml_dsa.MLDSA44.sign(msg, &kp.secret_key, ctx, null);

    var input = std.ArrayList(u8).empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, &kp.public_key);
    try input.appendSlice(allocator, &sig);
    try input.append(allocator, @intCast(ctx.len));
    try input.appendSlice(allocator, ctx);
    try input.appendSlice(allocator, msg);

    const expected_gas = gasFor(.mldsa44, input.items.len);
    try testing.expectError(error.OutOfGas, execute44(allocator, input.items, expected_gas - 1));

    const ok = try execute44(allocator, input.items, expected_gas);
    defer ok.deinit(allocator);
    try testing.expectEqual(@as(usize, 32), ok.output.len);
    try testing.expectEqual(@as(u8, 1), ok.output[31]);

    input.items[input.items.len - 1] ^= 0xff;
    const bad = try execute44(allocator, input.items, expected_gas);
    defer bad.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), bad.output.len);
}
