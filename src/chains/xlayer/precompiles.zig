//! X Layer precompile set by OP Stack spec.
//!
//! X Layer adds no precompile of its own: `okx/xlayer-reth` runs the stock `op-revm`
//! 20.0.0 set. The entries come from `src/layer2/optimism/precompiles.zig`:
//!
//! | Address | Isthmus | Jovian |
//! | --- | --- | --- |
//! | `0x100` `P256VERIFY` | RIP-7212, `3450` gas | RIP-7212, `3450` gas |
//! | `0x08` BN254 pairing | input <= `112_687` B | input <= `81_984` B |
//! | `0x0c` BLS12-381 G1 MSM | input <= `513_760` B | input <= `288_960` B |
//! | `0x0e` BLS12-381 G2 MSM | input <= `488_448` B | input <= `278_784` B |
//! | `0x0f` BLS12-381 pairing | input <= `235_008` B | input <= `156_672` B |
//!
//! KZG point evaluation (`0x0a`) stays active: the OP Stack keeps the Cancun set.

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
/// RIP-7212 gas of `P256VERIFY` on both X Layer specs (Jovian keeps Prague, not Osaka).
pub const P256_VERIFY_GAS: u64 = op_precompiles.P256_VERIFY_GAS;

/// Largest BN254 pairing input `spec` accepts, in bytes.
pub fn bn254PairingMaxInput(spec: OpSpecId) usize {
    return if (spec.isAtLeast(.JOVIAN))
        op_precompiles.BN254_PAIRING_MAX_INPUT_JOVIAN
    else
        op_precompiles.BN254_PAIRING_MAX_INPUT_GRANITE;
}

/// OP Stack precompile additions and replacements for X Layer at `spec`.
pub fn entries(comptime spec: OpSpecId) []const PrecompileEntry {
    if (comptime !hardforks.isSupported(spec)) @compileError("X Layer runs Isthmus and Jovian only");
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

/// Built-in Ethereum precompiles suppressed on X Layer: none.
pub fn disabledPrecompiles(comptime spec: OpSpecId) []const Address {
    if (comptime !hardforks.isSupported(spec)) @compileError("X Layer runs Isthmus and Jovian only");
    return &.{};
}

const testing = std.testing;

fn find(list: []const PrecompileEntry, address: Address) ?PrecompileEntry {
    for (list) |entry| {
        if (entry.address.equals(address)) return entry;
    }
    return null;
}

test "X Layer precompile entries cover the OP Stack overrides on both specs" {
    inline for (hardforks.SUPPORTED) |spec| {
        const list = comptime entries(spec);
        try testing.expectEqual(@as(usize, 5), list.len);
        try testing.expect(find(list, P256_VERIFY_ADDRESS) != null);
        try testing.expect(find(list, BN254_PAIRING_ADDRESS) != null);
        try testing.expect(find(list, BLS12_G1_MSM_ADDRESS) != null);
        try testing.expect(find(list, BLS12_G2_MSM_ADDRESS) != null);
        try testing.expect(find(list, BLS12_PAIRING_ADDRESS) != null);
        try testing.expectEqual(@as(usize, 0), disabledPrecompiles(spec).len);
    }
    try testing.expectEqual(@as(usize, 112_687), bn254PairingMaxInput(.ISTHMUS));
    try testing.expectEqual(@as(usize, 81_984), bn254PairingMaxInput(.JOVIAN));
    try testing.expectEqual(@as(u64, 3_450), P256_VERIFY_GAS);
}

test "X Layer P256VERIFY verifies the RIP-7212 vector for exactly 3450 gas" {
    var input: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&input, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    inline for (hardforks.SUPPORTED) |spec| {
        const p256 = find(comptime entries(spec), P256_VERIFY_ADDRESS).?;
        try testing.expectError(error.OutOfGas, p256.execute(testing.allocator, &input, 3_449));
        const result = try p256.execute(testing.allocator, &input, 3_450);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(u64, 3_450), result.gas_used);
        try testing.expectEqual(@as(usize, 32), result.output.len);
        try testing.expectEqual(@as(u8, 1), result.output[31]);
    }
}

test "X Layer Jovian tightens the BN254 pairing input limit that Isthmus allows" {
    // 428 pairs (82,176 bytes): above the Jovian limit, below the Isthmus one.
    const input = try testing.allocator.alloc(u8, 428 * 192);
    defer testing.allocator.free(input);
    @memset(input, 0);
    const isthmus = find(comptime entries(.ISTHMUS), BN254_PAIRING_ADDRESS).?;
    const jovian = find(comptime entries(.JOVIAN), BN254_PAIRING_ADDRESS).?;
    const gas: u64 = 100_000_000;

    const accepted = try isthmus.execute(testing.allocator, input, gas);
    defer accepted.deinit(testing.allocator);
    // Pairs of points at infinity satisfy the pairing check.
    try testing.expectEqual(@as(u8, 1), accepted.output[31]);
    try testing.expectError(error.InvalidInput, jovian.execute(testing.allocator, input, gas));
}
