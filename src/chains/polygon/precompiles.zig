//! Polygon PoS (Bor) precompile configuration by `BorSpecId`.
//!
//! Mirrors `0xPolygon/bor` `core/vm/contracts.go`:
//! - Napoli..Dandeli: `P256VERIFY` (`0x100`) active at RIP-7212 gas (`3450`)
//! - Lisovo+: `P256VERIFY` (`0x100`) repriced to EIP-7951 gas (`6900`)
//! - Napoli..Bhilai and LisovoPro+: KZG `0x0A` disabled (no EIP-4844 blobs on Polygon PoS)

const std = @import("std");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const BorSpecId = hardforks.BorSpecId;
pub const PrecompileEntry = chain_spec.PrecompileEntry;
pub const p256verify = precompiles.p256verify;

pub const P256_VERIFY_ADDRESS: Address = p256verify.P256VERIFY_ADDRESS;
pub const KZG_POINT_EVAL_ADDRESS: Address = precompiles.POINT_EVALUATION_ADDRESS;
pub const P256_GAS_RIP7212: u64 = p256verify.GAS_COST_RIP7212;
pub const P256_GAS_EIP7951: u64 = p256verify.GAS_COST_EIP7951;

/// Execute `P256VERIFY` at RIP-7212 gas (`3450`), used on Polygon Napoli through Dandeli.
pub fn p256VerifyRip7212(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) precompiles.PrecompileError!precompiles.PrecompileResult {
    return p256verify.execute(allocator, input, gas_limit, P256_GAS_RIP7212);
}

/// Execute `P256VERIFY` at EIP-7951 gas (`6900`), used on Polygon Lisovo onward.
pub fn p256VerifyEip7951(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) precompiles.PrecompileError!precompiles.PrecompileResult {
    return p256verify.execute(allocator, input, gas_limit, P256_GAS_EIP7951);
}

/// Chain-specific precompile entries for `spec`.
/// On Napoli..Dandeli, installs RIP-7212 (`3450` gas) at `0x100`. On Lisovo+, Osaka's
/// native EIP-7951 (`6900` gas) already matches Bor, so no override is needed.
pub fn entries(comptime spec: BorSpecId) []const PrecompileEntry {
    if (spec.isAtLeast(.NAPOLI) and spec.isBefore(.LISOVO)) {
        return &.{
            .{ .address = P256_VERIFY_ADDRESS, .execute = &p256VerifyRip7212 },
        };
    }
    return &.{};
}

/// Built-in Ethereum precompiles suppressed under `spec`.
pub fn disabledPrecompiles(comptime spec: BorSpecId) []const Address {
    if (spec.disablesKzgPrecompile()) {
        return &.{KZG_POINT_EVAL_ADDRESS};
    }
    return &.{};
}

const testing = std.testing;

test "Polygon precompile entries and KZG suppression across Bor specs" {
    try testing.expectEqual(@as(usize, 0), entries(.AGRA).len);
    try testing.expectEqual(@as(usize, 1), entries(.NAPOLI).len);
    try testing.expectEqual(@as(usize, 1), entries(.BHILAI).len);
    try testing.expectEqual(@as(usize, 1), entries(.MADHUGIRI).len);
    try testing.expectEqual(@as(usize, 0), entries(.LISOVO).len);
    try testing.expectEqual(@as(usize, 0), entries(.LISOVO_PRO).len);

    try testing.expectEqual(@as(usize, 1), disabledPrecompiles(.NAPOLI).len);
    try testing.expectEqual(@as(usize, 1), disabledPrecompiles(.BHILAI).len);
    try testing.expectEqual(@as(usize, 0), disabledPrecompiles(.MADHUGIRI).len);
    try testing.expectEqual(@as(usize, 1), disabledPrecompiles(.LISOVO_PRO).len);
    try testing.expect(disabledPrecompiles(.LISOVO_PRO)[0].equals(KZG_POINT_EVAL_ADDRESS));
}

test "Polygon P256VERIFY RIP-7212 (3450) vs EIP-7951 (6900) verifies valid vector" {
    var input: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&input, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");

    const r_napoli = try p256VerifyRip7212(testing.allocator, &input, 3_450);
    defer r_napoli.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 3_450), r_napoli.gas_used);
    try testing.expectEqual(@as(u8, 1), r_napoli.output[31]);

    try testing.expectError(error.OutOfGas, p256VerifyEip7951(testing.allocator, &input, 3_450));
    const r_lisovo = try p256VerifyEip7951(testing.allocator, &input, 6_900);
    defer r_lisovo.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 6_900), r_lisovo.gas_used);
    try testing.expectEqual(@as(u8, 1), r_lisovo.output[31]);
}
