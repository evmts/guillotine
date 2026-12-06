//! BSC precompile `0x67`: CometBFT light block validation
//! (bnb-chain/bsc 26d60afe `core/vm/contracts_lightclient.go`, CometBFT fork
//! bnb-chain/greenfield-cometbft v1.3.2).
//! - `cometBFTLightBlockValidateHertz`: 3000 gas, `run(input, isHertz=true,
//!   requireUniqueValidators=false)`; active Pascal..Mendel.
//! - `cometBFTLightBlockValidatePasteur`: `3000 + 16 * len(input)` gas,
//!   `run(input, isHertz=true, requireUniqueValidators=true)`; active from Pasteur.
//! Every upstream error or recovered panic returns `error.InvalidInput`.

const std = @import("std");
const precompiles = @import("precompiles");
const apply = @import("apply.zig");

/// `params.CometBFTLightBlockValidateGas`.
pub const base_gas: u64 = 3000;
/// `params.CometBFTLightBlockValidatePerByteGas` (Pasteur).
pub const per_byte_gas: u64 = 16;

/// Pasteur gas: `3000 + 16 * len(input)`, saturating.
pub fn pasteurGas(input_len: usize) u64 {
    return base_gas +| (per_byte_gas *| @as(u64, @intCast(input_len)));
}

fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
    required: u64,
    require_unique: bool,
) precompiles.PrecompileError!precompiles.PrecompileResult {
    if (gas_limit < required) return error.OutOfGas;
    const output = apply.run(allocator, input, require_unique) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return error.InvalidInput,
    };
    return .{ .output = output, .gas_used = required };
}

/// `cometBFTLightBlockValidateHertz` (flat 3000 gas, duplicates allowed).
pub fn lightBlockValidateHertz(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) precompiles.PrecompileError!precompiles.PrecompileResult {
    return execute(allocator, input, gas_limit, base_gas, false);
}

/// `cometBFTLightBlockValidatePasteur` (per-byte gas, unique validators required).
pub fn lightBlockValidatePasteur(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) precompiles.PrecompileError!precompiles.PrecompileResult {
    return execute(allocator, input, gas_limit, pasteurGas(input.len), true);
}

/// Upstream `bnb-chain/bsc` reference vectors as hex strings (used by tests, fuzz seeds, and benchmarks).
pub const reference_vectors = @import("test_vectors.zig");

/// Frame `| 32-byte consensus state length | consensus state | light block |` from hex strings.
pub fn frameReferenceInput(allocator: std.mem.Allocator, cs_hex: []const u8, block_hex: []const u8) ![]u8 {
    const cs_len = cs_hex.len / 2;
    const out = try allocator.alloc(u8, 32 + cs_len + block_hex.len / 2);
    errdefer allocator.free(out);
    @memset(out[0..32], 0);
    std.mem.writeInt(u64, out[24..32], cs_len, .big);
    _ = try std.fmt.hexToBytes(out[32..][0..cs_len], cs_hex);
    _ = try std.fmt.hexToBytes(out[32 + cs_len ..], block_hex);
    return out;
}

const testing = std.testing;
const vectors = reference_vectors;
const consensus_state = @import("consensus_state.zig");

const framed = frameReferenceInput;

test "TestCometBFTLightBlockValidateHertz upstream vector, also valid under Pasteur" {
    const input = try framed(testing.allocator, vectors.apply_adjacent_cs, vectors.apply_adjacent_block);
    defer testing.allocator.free(input);
    try testing.expectEqual(@as(usize, 1981), input.len);
    var expected: [vectors.hertz_output.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, vectors.hertz_output);

    const hertz = try lightBlockValidateHertz(testing.allocator, input, 3000);
    defer hertz.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &expected, hertz.output);
    try testing.expectEqual(@as(u64, 3000), hertz.gas_used);

    const pasteur = try lightBlockValidatePasteur(testing.allocator, input, std.math.maxInt(u64));
    defer pasteur.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &expected, pasteur.output);
    try testing.expectEqual(@as(u64, 3000 + 16 * 1981), pasteur.gas_used);
}

test "gas: Hertz flat 3000, Pasteur 3000 + 16 * len, OutOfGas below, saturating" {
    try testing.expectError(error.OutOfGas, lightBlockValidateHertz(testing.allocator, &.{}, 2999));
    try testing.expectError(error.InvalidInput, lightBlockValidateHertz(testing.allocator, &.{}, 3000));
    const input: [100]u8 = @splat(0);
    try testing.expectEqual(@as(u64, 4600), pasteurGas(input.len));
    try testing.expectError(error.OutOfGas, lightBlockValidatePasteur(testing.allocator, &input, 4599));
    try testing.expectError(error.InvalidInput, lightBlockValidatePasteur(testing.allocator, &input, 4600));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), pasteurGas(std.math.maxInt(usize)));
}

test "TestConsensusStateApplyLightBlock: adjacent (height 2, unchanged) and skipping (273513, changed)" {
    const cases = .{
        .{ vectors.apply_adjacent_cs, vectors.apply_adjacent_block, 2, false },
        .{ vectors.apply_skipping_cs, vectors.apply_skipping_block, 273513, true },
    };
    inline for (cases) |c| {
        const input = try framed(testing.allocator, c[0], c[1]);
        defer testing.allocator.free(input);
        const res = try lightBlockValidateHertz(testing.allocator, input, 3000);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, @intFromBool(c[3])), res.output[0]);
        try testing.expectEqual(@as(u64, c[2]), std.mem.readInt(u64, res.output[64..72], .big));
        const state_len = std.mem.readInt(u64, res.output[24..32], .big);
        try testing.expectEqual(res.output.len - 32, state_len);
        try testing.expectEqualSlices(u8, input[32..64], res.output[32..64]);
    }
}

test "TestEncodeConsensusState / TestDecodeConsensusState round trip" {
    const Validator = @import("messages.zig").Validator;
    inline for (.{ vectors.encode_cs_one_validator, vectors.encode_cs_three_validators }) |hex| {
        var bytes: [hex.len / 2]u8 = undefined;
        _ = try std.fmt.hexToBytes(&bytes, hex);
        const cs = try consensus_state.decode(&bytes, true);
        try testing.expectEqualStrings("chain_9000-121", cs.chain_id);
        try testing.expectEqual(@as(u64, 1), cs.height);
        var vals: [3]Validator = undefined;
        for (0..cs.count()) |i| {
            vals[i] = .{
                .pub_key = .{ .kind = .ed25519, .bytes = cs.pubKey(i) },
                .voting_power = cs.votingPower(i),
                .relayer_address = cs.relayer(i),
                .bls_key = cs.blsKey(i),
            };
        }
        const next = cs.next_validator_set_hash;
        const n = cs.count();
        const gpa = testing.allocator;
        const out = try consensus_state.encodeResult(gpa, false, cs.chain_id, cs.height, next, vals[0..n]);
        defer testing.allocator.free(out);
        try testing.expectEqualSlices(u8, &bytes, out[32..]);
    }
}

test "TestDecodeConsensusStateWithValidationRejectsDuplicateValidators" {
    const hex = vectors.encode_cs_one_validator;
    var bytes: [hex.len / 2 + consensus_state.validator_len]u8 = undefined;
    _ = try std.fmt.hexToBytes(bytes[0 .. hex.len / 2], hex);
    @memcpy(bytes[hex.len / 2 ..], bytes[consensus_state.header_len .. hex.len / 2]);
    try testing.expectError(error.Invalid, consensus_state.decode(&bytes, true));
    _ = try consensus_state.decode(&bytes, false);
}

test "TestDecodeConsensusStateWithValidationAllowsUnsetBridgeKeys" {
    var bytes: [consensus_state.header_len + 2 * consensus_state.validator_len]u8 = @splat(0);
    @memcpy(bytes[0..14], "chain_9000-121");
    for (0..2) |v| {
        const rec = bytes[consensus_state.header_len + v * consensus_state.validator_len ..];
        for (0..32) |i| rec[i] = @intCast(v + 1 + i + 1);
        std.mem.writeInt(u64, rec[32..40], 100, .big);
    }
    _ = try consensus_state.decode(&bytes, true);
}

test "TestCometBFTLightBlockValidateRejectsDuplicateTrustedValidatorsAtPasteur" {
    const original = try framed(testing.allocator, vectors.apply_adjacent_cs, vectors.apply_adjacent_block);
    defer testing.allocator.free(original);
    const hdr = consensus_state.header_len;
    const vlen = consensus_state.validator_len;
    const block = original[32 + hdr + 3 * vlen ..];
    const cs_len = hdr + 3 * vlen;
    const input = try testing.allocator.alloc(u8, 32 + cs_len + block.len);
    defer testing.allocator.free(input);
    @memcpy(input[0 .. 32 + hdr], original[0 .. 32 + hdr]);
    for (0..3) |i| @memcpy(input[32 + hdr + i * vlen ..][0..vlen], original[32 + hdr ..][0..vlen]);
    @memcpy(input[32 + cs_len ..], block);
    try testing.expectError(error.InvalidInput, lightBlockValidatePasteur(testing.allocator, input, 1 << 40));
    const legacy = try lightBlockValidateHertz(testing.allocator, input, 3000);
    defer legacy.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), legacy.output[0]);
}

test "TestDecodeLightBlockValidationInputAllowsUnsetBlockBridgeKeys" {
    const input = try framed(testing.allocator, vectors.apply_adjacent_cs, vectors.adjacent_block_unset_bridge_keys);
    defer testing.allocator.free(input);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var lb: @import("messages.zig").LightBlock = .{};
    const decoded = try apply.decodeInput(arena_state.allocator(), input, true, &lb);
    try testing.expectEqual(@as(usize, 3), decoded.block.validators.len);
    try testing.expectEqual(@as(usize, 0), decoded.block.validators[0].bls_key.len);
    // The stripped keys change the validator set hash, so full application fails.
    try testing.expectError(error.InvalidInput, lightBlockValidatePasteur(testing.allocator, input, 1 << 40));
}
