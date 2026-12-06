//! OP Mainnet precompile set and comptime `EvmConfig` builder.
//!
//! Owned by the `chains` package module. Reuses `src/layer2/optimism/precompiles.zig`
//! (op-revm `precompiles.rs`): P256VERIFY at `0x100` from Fjord, the BN254 pairing
//! input limit from Granite, and the BLS12-381 input limits from Isthmus, each
//! tightened at Jovian.

const std = @import("std");
const evm = @import("evm");
const evm_profiles = @import("../evm_profiles.zig");

const op = evm.chains.op_mainnet;
const optimism = evm.layer2.optimism;

pub const OpChain = op.OpChain;
pub const OpFork = op.OpFork;
pub const OpSpecId = optimism.OpSpecId;
pub const EvmProfile = evm_profiles.EvmProfile;
pub const Address = @import("voltaire").Address;

pub const P256_VERIFY_ADDRESS = optimism.precompiles.P256_VERIFY_ADDRESS;
pub const BN254_PAIRING_ADDRESS = optimism.precompiles.BN254_PAIRING_ADDRESS;
pub const BLS12_G1_MSM_ADDRESS = optimism.precompiles.BLS12_G1_MSM_ADDRESS;
pub const BLS12_G2_MSM_ADDRESS = optimism.precompiles.BLS12_G2_MSM_ADDRESS;
pub const BLS12_PAIRING_ADDRESS = optimism.precompiles.BLS12_PAIRING_ADDRESS;

/// Gas capacity of the frame. Deposit gas limits come from L1 and block gas limits
/// from `SystemConfig`, so the frame is sized for any `u32` limit, as `evm_host.zig` does.
pub const EVM_GAS_CAPACITY: u64 = std.math.maxInt(u32);

/// The `src/layer2/optimism` spec of `fork`.
pub fn opSpecId(fork: OpFork) OpSpecId {
    return switch (fork) {
        .BEDROCK => .BEDROCK,
        .REGOLITH => .REGOLITH,
        .CANYON => .CANYON,
        .ECOTONE => .ECOTONE,
        .FJORD => .FJORD,
        .GRANITE => .GRANITE,
        .HOLOCENE => .HOLOCENE,
        .ISTHMUS => .ISTHMUS,
        .JOVIAN => .JOVIAN,
    };
}

/// P256VERIFY gas at `fork`: RIP-7212 `3450` from Fjord, null before.
pub fn p256VerifyGas(fork: OpFork) ?u64 {
    return optimism.precompiles.p256VerifyGas(opSpecId(fork));
}

/// Largest BN254 pairing input at `fork`, or null when the fork sets no limit.
pub fn bn254PairingInputLimit(fork: OpFork) ?usize {
    if (fork.isAtLeast(.JOVIAN)) return optimism.precompiles.BN254_PAIRING_MAX_INPUT_JOVIAN;
    if (fork.isAtLeast(.GRANITE)) return optimism.precompiles.BN254_PAIRING_MAX_INPUT_GRANITE;
    return null;
}

/// Precompile overrides `Evm` consults before its fork's own set, nested calls included.
pub fn overrides(comptime fork: OpFork) []const evm.PrecompileOverride {
    return optimism.precompiles.overrides(evm.PrecompileOverride, opSpecId(fork));
}

/// Comptime `EvmConfig` of `chain` at `fork` for `profile`: the profile's tuning over
/// the fork's Ethereum hardfork, with the OP precompile overrides installed.
pub fn evmConfig(comptime chain: OpChain, comptime fork: OpFork, comptime profile: EvmProfile) evm.EvmConfig {
    var config = evm_profiles.buildEvmConfig(op.chainSpec(chain, fork), profile);
    config.block_gas_limit = EVM_GAS_CAPACITY;
    config.precompile_overrides = overrides(fork);
    return config;
}

const testing = std.testing;

test "opSpecId keeps the op-revm discriminant for every fork" {
    for (OpFork.ALL) |fork| {
        try testing.expectEqual(fork.toInt(), opSpecId(fork).toInt());
        try testing.expectEqual(fork.ethHardfork(), opSpecId(fork).toEthHardfork());
        try testing.expectEqualStrings(fork.name(), opSpecId(fork).name());
    }
}

test "OP precompile set by fork" {
    try testing.expectEqual(@as(usize, 0), overrides(.REGOLITH).len);
    try testing.expectEqual(@as(usize, 0), overrides(.ECOTONE).len);
    try testing.expectEqual(@as(usize, 1), overrides(.FJORD).len);
    try testing.expectEqual(@as(usize, 2), overrides(.GRANITE).len);
    try testing.expectEqual(@as(usize, 2), overrides(.HOLOCENE).len);
    try testing.expectEqual(@as(usize, 5), overrides(.ISTHMUS).len);
    try testing.expectEqual(@as(usize, 5), overrides(.JOVIAN).len);
    try testing.expect(overrides(.FJORD)[0].address.equals(P256_VERIFY_ADDRESS));
    try testing.expect(p256VerifyGas(.ECOTONE) == null);
    try testing.expectEqual(@as(u64, 3_450), p256VerifyGas(.FJORD).?);
    try testing.expectEqual(@as(u64, 3_450), p256VerifyGas(.JOVIAN).?);
    try testing.expect(bn254PairingInputLimit(.FJORD) == null);
    try testing.expectEqual(@as(usize, 112_687), bn254PairingInputLimit(.GRANITE).?);
    try testing.expectEqual(@as(usize, 81_984), bn254PairingInputLimit(.JOVIAN).?);
}

test "evmConfig installs the fork hardfork, OP overrides, and profile tuning" {
    const jovian = comptime evmConfig(.mainnet, .JOVIAN, .optimized);
    try testing.expectEqual(op.hardforks.Hardfork.PRAGUE, jovian.eips.hardfork);
    try testing.expectEqual(@as(usize, 5), jovian.precompile_overrides.len);
    try testing.expectEqual(EVM_GAS_CAPACITY, jovian.block_gas_limit);
    try testing.expect(!jovian.enable_beacon_roots);
    try testing.expect(!jovian.track_state_dump);
    const canyon = comptime evmConfig(.sepolia, .CANYON, .portable);
    try testing.expectEqual(op.hardforks.Hardfork.SHANGHAI, canyon.eips.hardfork);
    try testing.expectEqual(@as(usize, 0), canyon.precompile_overrides.len);
    try testing.expect(canyon.track_state_dump);
    const jit = comptime evmConfig(.mainnet, .JOVIAN, .jit_aggressive);
    try testing.expect(jit.enable_jit);
}
