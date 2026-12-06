//! BNB Smart Chain light-client precompiles, as active from Pascal through Mendel
//! (bnb-chain/bsc `core/vm/contracts_lightclient.go` at 26d60afe):
//! - `0x64` `tmHeaderValidate`: Tendermint v0.31 header validation, 3000 gas.
//! - `0x65` `iavlMerkleProofValidatePlato`: ICS23 key/value proof validation, 3000 gas.
//!
//! Every Go error or recovered panic maps to `error.InvalidInput`.

const std = @import("std");
const precompiles = @import("precompiles");
const amino = @import("amino.zig");
const iavl = @import("iavl.zig");
const lightclient = @import("lightclient.zig");
const types = @import("types.zig");

/// `params.TendermintHeaderValidateGas`.
pub const TENDERMINT_HEADER_VALIDATE_GAS: u64 = 3000;
/// `params.IAVLMerkleProofValidateGas`.
pub const IAVL_MERKLE_PROOF_VALIDATE_GAS: u64 = 3000;

const meta_length = 32;

/// `| 24 ignored bytes | u64 BE payload length | payload |`; the length must be exact.
fn payloadOf(input: []const u8) amino.Error![]const u8 {
    if (input.len <= meta_length) return error.Invalid;
    const declared = std.mem.readInt(u64, input[24..32], .big);
    if (@as(u64, input.len) != declared +% meta_length) return error.Invalid;
    return input[meta_length..];
}

fn mapError(err: amino.Error) precompiles.PrecompileError {
    return switch (err) {
        error.Invalid => error.InvalidInput,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `tmHeaderValidate.Run`: returns the new consensus state with its 32-byte header.
fn runHeaderValidate(gpa: std.mem.Allocator, out_gpa: std.mem.Allocator, input: []const u8) amino.Error![]u8 {
    const payload = try payloadOf(input);
    if (payload.len < 32) return error.Invalid;
    const cs_length = std.mem.readInt(u64, payload[24..32], .big);
    const cs_end = std.math.add(u64, 32, cs_length) catch return error.Invalid;
    if (@as(u64, payload.len) <= cs_end) return error.Invalid;
    const end: usize = @intCast(cs_end);
    var cs = try lightclient.decodeConsensusState(gpa, payload[32..end]);
    const header = try types.decodeLightHeader(gpa, payload[end..]);
    const changed = try lightclient.applyHeader(gpa, &cs, header);
    return lightclient.encodeResult(out_gpa, cs, changed);
}

/// BSC `tmHeaderValidate` (`0x64`).
pub fn tmHeaderValidate(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) precompiles.PrecompileError!precompiles.PrecompileResult {
    if (gas_limit < TENDERMINT_HEADER_VALIDATE_GAS) return error.OutOfGas;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const output = runHeaderValidate(arena.allocator(), allocator, input) catch |err| return mapError(err);
    return .{ .output = output, .gas_used = TENDERMINT_HEADER_VALIDATE_GAS };
}

/// BSC `iavlMerkleProofValidatePlato` (`0x65`): 32 bytes ending in `0x01` on success.
pub fn iavlMerkleProofValidatePlato(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) precompiles.PrecompileError!precompiles.PrecompileResult {
    if (gas_limit < IAVL_MERKLE_PROOF_VALIDATE_GAS) return error.OutOfGas;
    const payload = payloadOf(input) catch |err| return mapError(err);
    const kvmp = iavl.decode(payload) catch |err| return mapError(err);
    iavl.validate(kvmp) catch |err| return mapError(err);
    const output = try allocator.alloc(u8, 32);
    @memset(output, 0);
    output[31] = 0x01;
    return .{ .output = output, .gas_used = IAVL_MERKLE_PROOF_VALIDATE_GAS };
}

test "both precompiles charge 3000 gas and reject short or mis-sized input" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.OutOfGas, tmHeaderValidate(gpa, &.{}, 2999));
    try std.testing.expectError(error.OutOfGas, iavlMerkleProofValidatePlato(gpa, &.{}, 2999));
    var input = @as([40]u8, @splat(0));
    try std.testing.expectError(error.InvalidInput, tmHeaderValidate(gpa, input[0..32], 3000));
    try std.testing.expectError(error.InvalidInput, iavlMerkleProofValidatePlato(gpa, input[0..32], 3000));
    input[31] = 7;
    try std.testing.expectError(error.InvalidInput, tmHeaderValidate(gpa, &input, 3000));
    input[31] = 8;
    try std.testing.expectError(error.InvalidInput, tmHeaderValidate(gpa, &input, 3000));
    try std.testing.expectError(error.InvalidInput, iavlMerkleProofValidatePlato(gpa, &input, 3000));
    input[31] = 9;
    try std.testing.expectError(error.InvalidInput, iavlMerkleProofValidatePlato(gpa, &input, 3000));
}
