//! Monad precompile set and pricing version 1 (Monad specification section 4.3).
//!
//! Source: `category-labs/monad`
//! `category/execution/monad/monad_precompiles_gas_cost_impl.cpp`,
//! `category/execution/ethereum/precompiles.cpp` (`resolve_precompile`) and
//! `category/execution/monad/monad_precompiles.cpp` (`is_precompile`).
//!
//! From MONAD_SEVEN six Ethereum precompiles cost a multiple of their Ethereum price:
//!
//! | Address | Precompile       | Factor | Monad gas                 |
//! | ------- | ---------------- | -----: | ------------------------- |
//! | `0x01`  | ECRECOVER        |      2 | 6_000                     |
//! | `0x06`  | BN254 ADD        |      2 | 300                       |
//! | `0x07`  | BN254 MUL        |      5 | 30_000                    |
//! | `0x08`  | BN254 PAIRING    |      5 | 225_000 + 170_000 / pair  |
//! | `0x09`  | BLAKE2F          |      2 | 2 / round                 |
//! | `0x0A`  | POINT_EVALUATION |      4 | 200_000                   |
//!
//! `P256VERIFY` (`0x0100`, 6900 gas) is active from MONAD_FOUR, before the Osaka
//! base fork, and the staking contract is a stateful precompile at `0x1000`.

const std = @import("std");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const kzg_setup = @import("crypto").kzg_setup;
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const MonadRevision = hardforks.MonadRevision;
pub const PrecompileEntry = chain_spec.PrecompileEntry;
pub const PrecompileError = precompiles.PrecompileError;
pub const PrecompileResult = precompiles.PrecompileResult;

pub const ECRECOVER_ADDRESS: Address = Address.fromU256(0x01);
pub const BN254_ADD_ADDRESS: Address = Address.fromU256(0x06);
pub const BN254_MUL_ADDRESS: Address = Address.fromU256(0x07);
pub const BN254_PAIRING_ADDRESS: Address = Address.fromU256(0x08);
pub const BLAKE2F_ADDRESS: Address = Address.fromU256(0x09);
pub const POINT_EVALUATION_ADDRESS: Address = Address.fromU256(0x0A);
pub const P256_VERIFY_ADDRESS: Address = Address.fromU256(0x0100);
/// Staking contract (`staking::STAKING_CA`).
pub const STAKING_ADDRESS: Address = Address.fromU256(0x1000);
/// Reserve balance contract (`RESERVE_BALANCE_CA`, MIP-4).
pub const RESERVE_BALANCE_ADDRESS: Address = Address.fromU256(0x1001);

pub const ECRECOVER_FACTOR: u64 = 2;
pub const BN254_ADD_FACTOR: u64 = 2;
pub const BN254_MUL_FACTOR: u64 = 5;
pub const BN254_PAIRING_FACTOR: u64 = 5;
pub const BLAKE2F_FACTOR: u64 = 2;
pub const POINT_EVALUATION_FACTOR: u64 = 4;

pub const ECRECOVER_GAS: u64 = ECRECOVER_FACTOR * precompiles.ecrecover.GAS;
pub const BN254_ADD_GAS: u64 = BN254_ADD_FACTOR * precompiles.bn254_add.GAS;
pub const BN254_MUL_GAS: u64 = BN254_MUL_FACTOR * precompiles.bn254_mul.GAS;
pub const BN254_PAIRING_BASE_GAS: u64 = BN254_PAIRING_FACTOR * precompiles.bn254_pairing.BASE_GAS;
pub const BN254_PAIRING_PER_PAIR_GAS: u64 = BN254_PAIRING_FACTOR * precompiles.bn254_pairing.PER_POINT_GAS;
pub const POINT_EVALUATION_GAS: u64 = POINT_EVALUATION_FACTOR * precompiles.point_evaluation.GAS;
pub const P256_VERIFY_GAS: u64 = precompiles.p256verify.GAS_COST_EIP7951;

comptime {
    if (ECRECOVER_GAS != 6_000) @compileError("Monad ECRECOVER must cost 6000");
    if (BN254_ADD_GAS != 300) @compileError("Monad BN254 ADD must cost 300");
    if (BN254_MUL_GAS != 30_000) @compileError("Monad BN254 MUL must cost 30000");
    if (BN254_PAIRING_BASE_GAS != 225_000) @compileError("Monad BN254 PAIRING base must cost 225000");
    if (BN254_PAIRING_PER_PAIR_GAS != 170_000) @compileError("Monad BN254 PAIRING pair must cost 170000");
    if (POINT_EVALUATION_GAS != 200_000) @compileError("Monad POINT_EVALUATION must cost 200000");
    if (P256_VERIFY_GAS != 6_900) @compileError("Monad P256VERIFY must cost 6900");
}

/// Charge `factor` times what `result` used. `budget` is the gas the inner call was
/// given, `gas_limit / factor`, so the product never exceeds the caller's limit.
fn scaled(result: PrecompileResult, comptime factor: u64) PrecompileResult {
    return .{ .output = result.output, .gas_used = result.gas_used * factor };
}

/// ECRECOVER at twice the Ethereum price.
pub fn ecrecover(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    const budget = gas_limit / ECRECOVER_FACTOR;
    return scaled(try precompiles.ecrecover.execute(allocator, input, budget), ECRECOVER_FACTOR);
}

/// BN254 ADD at twice the Istanbul price.
pub fn bn254Add(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    const budget = gas_limit / BN254_ADD_FACTOR;
    return scaled(try precompiles.bn254_add.execute(allocator, input, budget), BN254_ADD_FACTOR);
}

/// BN254 MUL at five times the Istanbul price.
pub fn bn254Mul(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    const budget = gas_limit / BN254_MUL_FACTOR;
    return scaled(try precompiles.bn254_mul.execute(allocator, input, budget), BN254_MUL_FACTOR);
}

/// BN254 PAIRING at five times the Istanbul price.
pub fn bn254Pairing(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    const budget = gas_limit / BN254_PAIRING_FACTOR;
    return scaled(try precompiles.bn254_pairing.execute(allocator, input, budget), BN254_PAIRING_FACTOR);
}

/// BLAKE2F at two gas per round.
pub fn blake2f(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    const budget = gas_limit / BLAKE2F_FACTOR;
    return scaled(try precompiles.blake2f.execute(allocator, input, budget), BLAKE2F_FACTOR);
}

/// KZG POINT_EVALUATION at four times the Cancun price. The trusted setup loads on
/// the first call, as it does for the built-in precompile.
pub fn pointEvaluation(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    const budget = gas_limit / POINT_EVALUATION_FACTOR;
    if (budget < precompiles.point_evaluation.GAS) return error.OutOfGas;
    if (input.len != 192) return error.InvalidInput;
    if (!kzg_setup.isInitialized()) {
        kzg_setup.initPointEval() catch return error.TrustedSetupNotLoaded;
    }
    return scaled(try precompiles.point_evaluation.execute(allocator, input, budget), POINT_EVALUATION_FACTOR);
}

/// `P256VERIFY` at the EIP-7951 price, for the Prague-based revisions that have it.
pub fn p256Verify(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return precompiles.p256verify.execute(allocator, input, gas_limit, P256_VERIFY_GAS);
}

const REPRICED = [_]PrecompileEntry{
    .{ .address = ECRECOVER_ADDRESS, .execute = &ecrecover },
    .{ .address = BN254_ADD_ADDRESS, .execute = &bn254Add },
    .{ .address = BN254_MUL_ADDRESS, .execute = &bn254Mul },
    .{ .address = BN254_PAIRING_ADDRESS, .execute = &bn254Pairing },
    .{ .address = BLAKE2F_ADDRESS, .execute = &blake2f },
    .{ .address = POINT_EVALUATION_ADDRESS, .execute = &pointEvaluation },
};

const P256 = [_]PrecompileEntry{.{ .address = P256_VERIFY_ADDRESS, .execute = &p256Verify }};

/// Precompile replacements and additions for `rev` on top of its Ethereum base fork.
pub fn entries(comptime rev: MonadRevision) []const PrecompileEntry {
    // Osaka (MONAD_NINE+) has P256VERIFY at 6900 gas natively.
    const needs_p256 = rev.p256VerifyActive() and !rev.toEthHardfork().isAtLeast(.OSAKA);
    if (rev.pricingVersion() >= 1) {
        return if (needs_p256) &(REPRICED ++ P256) else &REPRICED;
    }
    return if (needs_p256) &P256 else &.{};
}

/// Addresses that are warm at the start of every transaction beyond the Ethereum
/// precompiles (`is_precompile`): the staking contract, and the reserve balance
/// contract once MIP-4 is active.
pub fn statefulPrecompiles(comptime rev: MonadRevision) []const Address {
    if (rev.mip4Active()) return &.{ STAKING_ADDRESS, RESERVE_BALANCE_ADDRESS };
    if (rev.stakingActive()) return &.{STAKING_ADDRESS};
    return &.{};
}

const testing = std.testing;

test "Monad precompiles: entries follow pricing version and P256VERIFY activation" {
    try testing.expectEqual(@as(usize, 0), entries(.MONAD_THREE).len);
    try testing.expectEqual(@as(usize, 1), entries(.MONAD_FOUR).len);
    try testing.expect(entries(.MONAD_SIX)[0].address.equals(P256_VERIFY_ADDRESS));
    try testing.expectEqual(@as(usize, 7), entries(.MONAD_SEVEN).len);
    try testing.expectEqual(@as(usize, 7), entries(.MONAD_EIGHT).len);
    try testing.expectEqual(@as(usize, 6), entries(.MONAD_NINE).len);
    try testing.expectEqual(@as(usize, 6), entries(.MONAD_TEN).len);

    try testing.expectEqual(@as(usize, 0), statefulPrecompiles(.MONAD_THREE).len);
    try testing.expectEqual(@as(usize, 1), statefulPrecompiles(.MONAD_EIGHT).len);
    try testing.expectEqual(@as(usize, 2), statefulPrecompiles(.MONAD_NINE).len);
    try testing.expect(statefulPrecompiles(.MONAD_EIGHT)[0].equals(STAKING_ADDRESS));
}

test "Monad precompiles: ECRECOVER costs 6000 and fails one gas short" {
    var input: [128]u8 = @splat(0);
    try testing.expectError(error.OutOfGas, ecrecover(testing.allocator, &input, 5_999));
    const result = try ecrecover(testing.allocator, &input, 6_000);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 6_000), result.gas_used);
    try testing.expectEqual(@as(usize, 0), result.output.len);
}

test "Monad precompiles: BN254 ADD costs 300 and MUL costs 30000" {
    var point: [128]u8 = @splat(0);
    try testing.expectError(error.OutOfGas, bn254Add(testing.allocator, &point, 299));
    const sum = try bn254Add(testing.allocator, &point, 300);
    defer sum.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 300), sum.gas_used);
    try testing.expectEqual(@as(usize, 64), sum.output.len);

    var scalar: [96]u8 = @splat(0);
    try testing.expectError(error.OutOfGas, bn254Mul(testing.allocator, &scalar, 29_999));
    const product = try bn254Mul(testing.allocator, &scalar, 30_000);
    defer product.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 30_000), product.gas_used);
}

test "Monad precompiles: BN254 PAIRING costs 225000 plus 170000 per pair" {
    try testing.expectError(error.OutOfGas, bn254Pairing(testing.allocator, &.{}, 224_999));
    const empty = try bn254Pairing(testing.allocator, &.{}, 225_000);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 225_000), empty.gas_used);
    try testing.expectEqual(@as(u8, 1), empty.output[31]);

    var pair: [192]u8 = @splat(0);
    try testing.expectError(error.OutOfGas, bn254Pairing(testing.allocator, &pair, 394_999));
    const one = try bn254Pairing(testing.allocator, &pair, 395_000);
    defer one.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 395_000), one.gas_used);
}

test "Monad precompiles: BLAKE2F costs two gas per round" {
    var input: [213]u8 = @splat(0);
    input[3] = 12;
    input[212] = 1;
    try testing.expectError(error.OutOfGas, blake2f(testing.allocator, &input, 23));
    const result = try blake2f(testing.allocator, &input, 24);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 24), result.gas_used);
    try testing.expectEqual(@as(usize, 64), result.output.len);
    try testing.expectError(error.InvalidInput, blake2f(testing.allocator, input[0..212], 1_000));
}

test "Monad precompiles: POINT_EVALUATION costs 200000 and P256VERIFY costs 6900" {
    var blob: [192]u8 = @splat(0);
    try testing.expectError(error.OutOfGas, pointEvaluation(testing.allocator, &blob, 199_999));
    try testing.expectError(error.InvalidInput, pointEvaluation(testing.allocator, blob[0..191], 200_000));

    var vector: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&vector, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    try testing.expectError(error.OutOfGas, p256Verify(testing.allocator, &vector, 6_899));
    const verified = try p256Verify(testing.allocator, &vector, 6_900);
    defer verified.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 6_900), verified.gas_used);
    try testing.expectEqual(@as(u8, 1), verified.output[31]);
}
