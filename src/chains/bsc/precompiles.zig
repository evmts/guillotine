//! BSC precompile configuration by `BscSpecId`.
//!
//! Mirrors `bnb-chain/bsc` `core/vm/contracts.go` (`PrecompiledContractsPragueForBSC`,
//! `PrecompiledContractsOsakaForBSC`, `PrecompiledContractsPasteur`):
//!
//! | Address | Pascal..Fermi (Prague)        | Mendel (Osaka)       | Pasteur                      |
//! | ------- | ----------------------------- | -------------------- | ---------------------------- |
//! | `0x64`  | Tendermint header validate    | same                 | deprecated: always fails     |
//! | `0x65`  | IAVL Merkle proof (Plato)     | same                 | deprecated: always fails     |
//! | `0x66`  | BLS signature verify          | same                 | same                         |
//! | `0x67`  | CometBFT light block (Hertz)  | same                 | Pasteur: `3000 + 16/byte`    |
//! | `0x68`  | double-sign evidence          | same                 | same                         |
//! | `0x69`  | Tendermint secp256k1 verify   | same                 | same                         |
//! | `0x100` | P256VERIFY at `3450` gas      | `6900` (EIP-7951)    | `6900`                       |
//!
//! The standard `0x01..0x11` set (including KZG `0x0a`, BEP-336) is the Prague/Osaka set.

const std = @import("std");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const crypto = @import("crypto");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const outcome_mod = @import("outcome.zig");
const secp256k1 = @import("secp256k1.zig");
pub const bls_signature = @import("bls_signature.zig");
pub const double_sign = @import("double_sign.zig");
pub const tendermint = @import("tendermint/mod.zig");
pub const cometbft = @import("cometbft/mod.zig");

pub const Address = primitives.Address;
pub const BscSpecId = hardforks.BscSpecId;
pub const PrecompileEntry = chain_spec.PrecompileEntry;
pub const PrecompileError = precompiles.PrecompileError;
pub const PrecompileResult = precompiles.PrecompileResult;
pub const Outcome = outcome_mod.Outcome;
pub const p256verify = precompiles.p256verify;

pub const TM_HEADER_VALIDATE_ADDRESS: Address = Address.fromU256(0x64);
pub const IAVL_MERKLE_PROOF_ADDRESS: Address = Address.fromU256(0x65);
pub const BLS_SIGNATURE_VERIFY_ADDRESS: Address = Address.fromU256(0x66);
pub const COMETBFT_LIGHT_BLOCK_ADDRESS: Address = Address.fromU256(0x67);
pub const DOUBLE_SIGN_EVIDENCE_ADDRESS: Address = Address.fromU256(0x68);
pub const SECP256K1_RECOVER_ADDRESS: Address = Address.fromU256(0x69);
pub const P256_VERIFY_ADDRESS: Address = p256verify.P256VERIFY_ADDRESS;
pub const KZG_POINT_EVAL_ADDRESS: Address = precompiles.POINT_EVALUATION_ADDRESS;

/// `params.TendermintHeaderValidateGas`.
pub const TM_HEADER_VALIDATE_GAS: u64 = 3_000;
/// `params.IAVLMerkleProofValidateGas`.
pub const IAVL_MERKLE_PROOF_GAS: u64 = 3_000;
/// `params.EcrecoverGas`, charged by `secp256k1SignatureRecover`.
pub const SECP256K1_RECOVER_GAS: u64 = 3_000;
/// `P256VerifyGasBeforeOsaka`.
pub const P256_GAS_BEFORE_OSAKA: u64 = 3_450;
/// `params.P256VerifyGas` (EIP-7951).
pub const P256_GAS_OSAKA: u64 = 6_900;

const SECP256K1_INPUT_LENGTH: usize = 33 + 64 + 32;

/// `tmHeaderValidateDeprecated` (Pasteur): charges `3000` gas, then fails on every input.
pub fn tmHeaderValidateDeprecated(
    _: std.mem.Allocator,
    _: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    if (gas_limit < TM_HEADER_VALIDATE_GAS) return error.OutOfGas;
    return error.InvalidInput;
}

/// `iavlMerkleProofValidateDeprecated` (Pasteur): charges `3000` gas, then fails on every input.
pub fn iavlMerkleProofValidateDeprecated(
    _: std.mem.Allocator,
    _: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    if (gas_limit < IAVL_MERKLE_PROOF_GAS) return error.OutOfGas;
    return error.InvalidInput;
}

/// `secp256k1SignatureRecover` (`0x69`): input `pubkey (33) || signature (64) || msg hash (32)`.
/// Verifies the low-s signature and returns the 20-byte Tendermint address
/// `RIPEMD160(SHA256(pubkey))`. Any failure burns all gas.
pub fn secp256k1SignatureRecover(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    if (gas_limit < SECP256K1_RECOVER_GAS) return error.OutOfGas;
    if (input.len != SECP256K1_INPUT_LENGTH) return error.InvalidInput;
    const key_bytes = input[0..33];
    const public_key = secp256k1.parseCompressed(key_bytes) orelse return error.InvalidInput;
    const r = std.mem.readInt(u256, input[33..65], .big);
    const s = std.mem.readInt(u256, input[65..97], .big);
    if (s > secp256k1.HALF_N) return error.InvalidSignature;
    if (!secp256k1.verify(public_key, input[97..129], r, s)) return error.InvalidSignature;

    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key_bytes, &sha, .{});
    const output = try allocator.alloc(u8, 20);
    crypto.Ripemd160.hash(&sha, output[0..20]);
    return .{ .output = output, .gas_used = SECP256K1_RECOVER_GAS };
}

/// `p256Verify{}` before Osaka: RIP-7212 semantics at `3450` gas.
pub fn p256VerifyBeforeOsaka(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    return p256verify.execute(allocator, input, gas_limit, P256_GAS_BEFORE_OSAKA);
}

const COMMON_ENTRIES = [_]PrecompileEntry{
    .{ .address = BLS_SIGNATURE_VERIFY_ADDRESS, .execute = &bls_signature.execute },
    .{ .address = DOUBLE_SIGN_EVIDENCE_ADDRESS, .execute = &double_sign.execute },
    .{ .address = SECP256K1_RECOVER_ADDRESS, .execute = &secp256k1SignatureRecover },
};

const BEACON_LIGHT_CLIENT_ENTRIES = [_]PrecompileEntry{
    .{ .address = TM_HEADER_VALIDATE_ADDRESS, .execute = &tendermint.tmHeaderValidate },
    .{ .address = IAVL_MERKLE_PROOF_ADDRESS, .execute = &tendermint.iavlMerkleProofValidatePlato },
    .{ .address = COMETBFT_LIGHT_BLOCK_ADDRESS, .execute = &cometbft.lightBlockValidateHertz },
};

const PASTEUR_LIGHT_CLIENT_ENTRIES = [_]PrecompileEntry{
    .{ .address = TM_HEADER_VALIDATE_ADDRESS, .execute = &tmHeaderValidateDeprecated },
    .{ .address = IAVL_MERKLE_PROOF_ADDRESS, .execute = &iavlMerkleProofValidateDeprecated },
    .{ .address = COMETBFT_LIGHT_BLOCK_ADDRESS, .execute = &cometbft.lightBlockValidatePasteur },
};

const P256_BEFORE_OSAKA_ENTRY = [_]PrecompileEntry{
    .{ .address = P256_VERIFY_ADDRESS, .execute = &p256VerifyBeforeOsaka },
};

/// Chain-specific precompile entries for `spec`. From Mendel, Osaka's native
/// `P256VERIFY` (`6900` gas) already matches BSC, so `0x100` needs no entry.
pub fn entries(comptime spec: BscSpecId) []const PrecompileEntry {
    const light = if (spec.deprecatesBeaconLightClient()) PASTEUR_LIGHT_CLIENT_ENTRIES else BEACON_LIGHT_CLIENT_ENTRIES;
    if (spec.isAtLeast(.MENDEL)) return &(light ++ COMMON_ENTRIES);
    return &(light ++ COMMON_ENTRIES ++ P256_BEFORE_OSAKA_ENTRY);
}

/// Built-in Ethereum precompiles suppressed under `spec` (none: BSC keeps KZG `0x0a`).
pub fn disabledPrecompiles(comptime _: BscSpecId) []const Address {
    return &.{};
}

/// Exact-exit-class runner for the precompiles that can return `ErrExecutionReverted`.
/// Returns null when `address` is not one of them (`0x66`, `0x68`).
pub fn runRevertible(
    allocator: std.mem.Allocator,
    address: Address,
    input: []const u8,
    gas_limit: u64,
) std.mem.Allocator.Error!?Outcome {
    if (address.equals(BLS_SIGNATURE_VERIFY_ADDRESS)) return try bls_signature.run(allocator, input, gas_limit);
    if (address.equals(DOUBLE_SIGN_EVIDENCE_ADDRESS)) return try double_sign.run(allocator, input, gas_limit);
    return null;
}

const testing = std.testing;

fn hasEntry(list: []const PrecompileEntry, address: Address) bool {
    for (list) |entry| {
        if (entry.address.equals(address)) return true;
    }
    return false;
}

test "BSC precompile entries per spec match the upstream tables" {
    inline for (BscSpecId.ALL) |spec| {
        const list = comptime entries(spec);
        var addr: u16 = 0x64;
        while (addr <= 0x69) : (addr += 1) try testing.expect(hasEntry(list, Address.fromU256(addr)));
        try testing.expectEqual(!spec.isAtLeast(.MENDEL), hasEntry(list, P256_VERIFY_ADDRESS));
        try testing.expectEqual(@as(usize, if (spec.isAtLeast(.MENDEL)) 6 else 7), list.len);
        try testing.expectEqual(@as(usize, 0), disabledPrecompiles(spec).len);
    }
}

test "Pasteur deprecates 0x64 and 0x65: 3000 gas floor, then failure on every input" {
    try testing.expectError(error.OutOfGas, tmHeaderValidateDeprecated(testing.allocator, &.{}, 2_999));
    try testing.expectError(error.InvalidInput, tmHeaderValidateDeprecated(testing.allocator, &.{}, 3_000));
    try testing.expectError(error.OutOfGas, iavlMerkleProofValidateDeprecated(testing.allocator, &.{1}, 2_999));
    try testing.expectError(error.InvalidInput, iavlMerkleProofValidateDeprecated(testing.allocator, &.{1}, 9_000));
}

test "secp256k1SignatureRecover verifies a low-s signature and returns the Tendermint address" {
    const curve = crypto.secp256k1;
    const n = curve.SECP256K1_N;
    const hash: [32]u8 = @splat(0x33);
    // Sign with private key 1 and nonce 0x1337: r = (kG).x, s = k^-1 (e + r), normalized to low s.
    const k: u256 = 0x1337;
    const r = curve.AffinePoint.generator().scalarMul(k).x % n;
    const e = std.mem.readInt(u256, &hash, .big) % n;
    var s = curve.unauditedMulmod(curve.unauditedInvmod(k, n).?, curve.unauditedAddmod(e, r, n), n);
    if (s > secp256k1.HALF_N) s = n - s;

    var input: [SECP256K1_INPUT_LENGTH]u8 = undefined;
    input[0] = 0x02; // generator y is even
    std.mem.writeInt(u256, input[1..33], curve.SECP256K1_GX, .big);
    std.mem.writeInt(u256, input[33..65], r, .big);
    std.mem.writeInt(u256, input[65..97], s, .big);
    @memcpy(input[97..129], &hash);

    const result = try secp256k1SignatureRecover(testing.allocator, &input, 3_000);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 3_000), result.gas_used);
    // RIPEMD160(SHA256(compressed generator)) is the well-known hash160 of private key 1.
    var expected: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "751e76e8199196d454941c45d1b3a323f1433bd6");
    try testing.expectEqualSlices(u8, &expected, result.output);

    try testing.expectError(error.OutOfGas, secp256k1SignatureRecover(testing.allocator, &input, 2_999));
    try testing.expectError(error.InvalidInput, secp256k1SignatureRecover(testing.allocator, input[0..128], 3_000));
    // The high-s twin of a valid signature is rejected as malleable.
    var high = input;
    std.mem.writeInt(u256, high[65..97], n - s, .big);
    try testing.expectError(error.InvalidSignature, secp256k1SignatureRecover(testing.allocator, &high, 3_000));
    var tampered = input;
    tampered[128] ^= 1;
    try testing.expectError(error.InvalidSignature, secp256k1SignatureRecover(testing.allocator, &tampered, 3_000));
    var bad_key = input;
    bad_key[0] = 0x04;
    try testing.expectError(error.InvalidInput, secp256k1SignatureRecover(testing.allocator, &bad_key, 3_000));
}

test "BSC P256VERIFY costs 3450 gas before Osaka and runRevertible routes 0x66 and 0x68" {
    var vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    const result = try p256VerifyBeforeOsaka(testing.allocator, &vec, 3_450);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 3_450), result.gas_used);
    try testing.expectEqual(@as(u8, 1), result.output[31]);
    try testing.expectError(error.OutOfGas, p256VerifyBeforeOsaka(testing.allocator, &vec, 3_449));

    try testing.expect((try runRevertible(testing.allocator, P256_VERIFY_ADDRESS, &.{}, 1)) == null);
    const bls_out = (try runRevertible(testing.allocator, BLS_SIGNATURE_VERIFY_ADDRESS, &.{}, 5_000)).?;
    try testing.expectEqual(outcome_mod.Status.revert, bls_out.status);
    try testing.expectEqual(@as(u64, 1_000), bls_out.gas_used);
    const ds_out = (try runRevertible(testing.allocator, DOUBLE_SIGN_EVIDENCE_ADDRESS, &.{}, 50_000)).?;
    try testing.expectEqual(outcome_mod.Status.revert, ds_out.status);
    try testing.expectEqual(@as(u64, 10_000), ds_out.gas_used);
}
