//! World Chain precompile configuration by `OpSpecId`.
//!
//! World Chain runs the standard OP Stack precompile set of op-revm (`precompiles.rs`),
//! taken from `src/layer2/optimism/precompiles.zig`. It adds no precompile of its own:
//! PBH is enforced by the `PBHEntryPoint` contract and the block builder.
//! - Ecotone: the Cancun set, no override
//! - Fjord: `P256VERIFY` (`0x100`, RIP-7212, 3450 gas)
//! - Granite, Holocene: BN254 pairing (`0x08`) input capped at 112,687 bytes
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

const unsupported = "World Chain runs Ecotone through Jovian only";

/// Chain-specific precompile entries for a World Chain block at `spec`.
pub fn entries(comptime spec: OpSpecId) []const PrecompileEntry {
    if (!hardforks.isSupported(spec)) @compileError(unsupported);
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

/// Built-in Ethereum precompiles suppressed on World Chain: none.
pub fn disabledPrecompiles(comptime spec: OpSpecId) []const Address {
    if (!hardforks.isSupported(spec)) @compileError(unsupported);
    return &.{};
}

/// BN254 pairing input limit in bytes under `spec`, or null before Granite (no limit).
pub fn bn254PairingMaxInput(spec: OpSpecId) ?usize {
    if (spec.isAtLeast(.JOVIAN)) return op_precompiles.BN254_PAIRING_MAX_INPUT_JOVIAN;
    if (spec.isAtLeast(.GRANITE)) return op_precompiles.BN254_PAIRING_MAX_INPUT_GRANITE;
    return null;
}

const testing = std.testing;

fn hasEntry(list: []const PrecompileEntry, address: Address) bool {
    for (list) |entry| {
        if (entry.address.equals(address)) return true;
    }
    return false;
}

test "World Chain precompile entries grow from Ecotone to Jovian" {
    const ecotone = comptime entries(.ECOTONE);
    const fjord = comptime entries(.FJORD);
    const granite = comptime entries(.GRANITE);
    const holocene = comptime entries(.HOLOCENE);
    const isthmus = comptime entries(.ISTHMUS);
    const jovian = comptime entries(.JOVIAN);
    try testing.expectEqual(@as(usize, 0), ecotone.len);
    try testing.expectEqual(@as(usize, 1), fjord.len);
    try testing.expectEqual(@as(usize, 2), granite.len);
    try testing.expectEqual(@as(usize, 2), holocene.len);
    try testing.expectEqual(@as(usize, 5), isthmus.len);
    try testing.expectEqual(@as(usize, 5), jovian.len);
    try testing.expect(hasEntry(fjord, P256_VERIFY_ADDRESS));
    try testing.expect(!hasEntry(fjord, BN254_PAIRING_ADDRESS));
    inline for (.{ granite, holocene, isthmus, jovian }) |list| {
        try testing.expect(hasEntry(list, P256_VERIFY_ADDRESS));
        try testing.expect(hasEntry(list, BN254_PAIRING_ADDRESS));
    }
    inline for (.{ isthmus, jovian }) |list| {
        try testing.expect(hasEntry(list, BLS12_G1_MSM_ADDRESS));
        try testing.expect(hasEntry(list, BLS12_G2_MSM_ADDRESS));
        try testing.expect(hasEntry(list, BLS12_PAIRING_ADDRESS));
    }
    try testing.expect(!hasEntry(granite, BLS12_PAIRING_ADDRESS));
    try testing.expectEqual(@as(usize, 0), (comptime disabledPrecompiles(.JOVIAN)).len);
    try testing.expectEqual(@as(u64, 3_450), P256_VERIFY_GAS);
}

test "World Chain BN254 pairing input limit tightens at Granite and Jovian" {
    try testing.expect(bn254PairingMaxInput(.ECOTONE) == null);
    try testing.expect(bn254PairingMaxInput(.FJORD) == null);
    try testing.expectEqual(@as(?usize, 112_687), bn254PairingMaxInput(.GRANITE));
    try testing.expectEqual(@as(?usize, 112_687), bn254PairingMaxInput(.ISTHMUS));
    try testing.expectEqual(@as(?usize, 81_984), bn254PairingMaxInput(.JOVIAN));

    // An input over the Jovian limit is rejected before any pairing work; one pair of
    // points at infinity is under the limit and passes the pairing check.
    const pairing = comptime entries(.JOVIAN)[1];
    try testing.expect(pairing.address.equals(BN254_PAIRING_ADDRESS));
    const over = try testing.allocator.alloc(u8, 81_984 + 192);
    defer testing.allocator.free(over);
    @memset(over, 0);
    try testing.expectError(error.InvalidInput, pairing.execute(testing.allocator, over, 100_000_000));
    try testing.expectEqual(@as(u8, 1), try pairingVerdict(pairing, over[0..192]));
}

fn pairingVerdict(entry: PrecompileEntry, input: []const u8) !u8 {
    const result = try entry.execute(testing.allocator, input, 100_000_000);
    defer result.deinit(testing.allocator);
    return result.output[31];
}
