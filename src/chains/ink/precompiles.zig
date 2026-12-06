//! Ink precompile configuration by `OpSpecId`.
//!
//! Ink runs the standard OP Stack precompile set of op-revm (`precompiles.rs`),
//! taken from `src/layer2/optimism/precompiles.zig`:
//! - Granite, Holocene: `P256VERIFY` (`0x100`, RIP-7212, 3450 gas) and BN254
//!   pairing (`0x08`) input capped at 112,687 bytes
//! - Isthmus: BLS12-381 G1 MSM (`0x0c`) <= 513,760, G2 MSM (`0x0e`) <= 488,448 and
//!   pairing (`0x0f`) <= 235,008 input bytes
//! - Jovian: BN254 pairing <= 81,984, G1 MSM <= 288,960, G2 MSM <= 278,784 and
//!   BLS12-381 pairing <= 156,672 input bytes
//!
//! KZG point evaluation (`0x0A`) stays enabled: the OP Stack keeps the Cancun
//! precompile although L2 blocks carry no blobs.

const std = @import("std");
const primitives = @import("voltaire");
const chain_spec = @import("../chain_spec.zig");
const op_precompiles = @import("../../layer2/optimism/precompiles.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const OpSpecId = hardforks.OpSpecId;
pub const PrecompileEntry = chain_spec.PrecompileEntry;

pub const P256_VERIFY_ADDRESS: Address = op_precompiles.P256_VERIFY_ADDRESS;
pub const BN254_PAIRING_ADDRESS: Address = op_precompiles.BN254_PAIRING_ADDRESS;
pub const BLS12_G1_MSM_ADDRESS: Address = op_precompiles.BLS12_G1_MSM_ADDRESS;
pub const BLS12_G2_MSM_ADDRESS: Address = op_precompiles.BLS12_G2_MSM_ADDRESS;
pub const BLS12_PAIRING_ADDRESS: Address = op_precompiles.BLS12_PAIRING_ADDRESS;
pub const P256_VERIFY_GAS: u64 = op_precompiles.P256_VERIFY_GAS;

/// Chain-specific precompile entries for an Ink block at `spec`.
pub fn entries(comptime spec: OpSpecId) []const PrecompileEntry {
    if (!hardforks.isSupported(spec)) @compileError("Ink runs Granite through Jovian only");
    const table = comptime blk: {
        const list = op_precompiles.entries(spec);
        var out: [list.len]PrecompileEntry = undefined;
        for (list, 0..) |entry, i| {
            out[i] = .{ .address = entry.address, .execute = entry.execute };
        }
        break :blk out;
    };
    return &table;
}

/// Built-in Ethereum precompiles suppressed on Ink: none.
pub fn disabledPrecompiles(comptime spec: OpSpecId) []const Address {
    if (!hardforks.isSupported(spec)) @compileError("Ink runs Granite through Jovian only");
    return &.{};
}

/// BN254 pairing input limit in bytes under `spec`.
pub fn bn254PairingMaxInput(spec: OpSpecId) usize {
    return if (spec.isAtLeast(.JOVIAN))
        op_precompiles.BN254_PAIRING_MAX_INPUT_JOVIAN
    else
        op_precompiles.BN254_PAIRING_MAX_INPUT_GRANITE;
}

const testing = std.testing;

fn hasEntry(list: []const PrecompileEntry, address: Address) bool {
    for (list) |entry| {
        if (entry.address.equals(address)) return true;
    }
    return false;
}

test "Ink precompile entries grow from Granite to Jovian" {
    const granite = comptime entries(.GRANITE);
    const holocene = comptime entries(.HOLOCENE);
    const isthmus = comptime entries(.ISTHMUS);
    const jovian = comptime entries(.JOVIAN);
    try testing.expectEqual(@as(usize, 2), granite.len);
    try testing.expectEqual(@as(usize, 2), holocene.len);
    try testing.expectEqual(@as(usize, 5), isthmus.len);
    try testing.expectEqual(@as(usize, 5), jovian.len);
    inline for (.{ granite, holocene, isthmus, jovian }) |list| {
        try testing.expect(hasEntry(list, P256_VERIFY_ADDRESS));
        try testing.expect(hasEntry(list, BN254_PAIRING_ADDRESS));
    }
    try testing.expect(!hasEntry(granite, BLS12_PAIRING_ADDRESS));
    try testing.expect(hasEntry(isthmus, BLS12_G1_MSM_ADDRESS));
    try testing.expect(hasEntry(jovian, BLS12_G2_MSM_ADDRESS));
    try testing.expect(hasEntry(jovian, BLS12_PAIRING_ADDRESS));
    try testing.expectEqual(@as(usize, 0), (comptime disabledPrecompiles(.JOVIAN)).len);
}

test "Ink P256VERIFY costs 3450 gas and BN254 pairing limits tighten at Jovian" {
    try testing.expectEqual(@as(u64, 3_450), P256_VERIFY_GAS);
    try testing.expectEqual(@as(u256, 0x100), P256_VERIFY_ADDRESS.toU256());
    try testing.expectEqual(@as(usize, 112_687), bn254PairingMaxInput(.GRANITE));
    try testing.expectEqual(@as(usize, 112_687), bn254PairingMaxInput(.ISTHMUS));
    try testing.expectEqual(@as(usize, 81_984), bn254PairingMaxInput(.JOVIAN));

    // An input one pair above the Jovian limit fails before any pairing work.
    const oversized: [81_984 + 192]u8 = @splat(0);
    const jovian = comptime entries(.JOVIAN);
    for (jovian) |entry| {
        if (!entry.address.equals(BN254_PAIRING_ADDRESS)) continue;
        try testing.expectError(error.InvalidInput, entry.execute(testing.allocator, &oversized, 100_000_000));
    }
}
