/// OP Stack hardfork identifiers.
///
/// Mirrors `OpSpecId` in op-revm:
/// https://github.com/ethereum-optimism/optimism/blob/develop/rust/op-revm/src/spec.rs
///
/// Discriminants match op-revm (`BEDROCK = 100`, then sequential). Base's Azul
/// upgrade (`AZUL = 109`) maps to Ethereum Osaka (EIP-7825, EIP-7951, EIP-7883,
/// EIP-7939) while keeping Jovian L1/operator fees and precompile input caps.
/// Later Base upgrades (Beryl, Cobalt, Denim, Everest) and post-Jovian OP Stack
/// upgrades (Karst, Lagoon) are not modeled in this enum.
const std = @import("std");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;

pub const OpSpecId = enum(u8) {
    /// Bedrock (June 2023). Maps to Ethereum MERGE.
    BEDROCK = 100,
    /// Regolith. Removes the 68-byte L1 data overhead and system transactions. Maps to MERGE.
    REGOLITH = 101,
    /// Canyon. Ethereum Shanghai features. Maps to SHANGHAI.
    CANYON = 102,
    /// Ecotone. Ethereum Cancun features and the blob-aware L1 fee. Maps to CANCUN.
    ECOTONE = 103,
    /// Fjord. RIP-7212 P256VERIFY and the FastLZ L1 fee estimate. Maps to CANCUN.
    FJORD = 104,
    /// Granite. BN254 pairing input limit of 112,687 bytes. Maps to CANCUN.
    GRANITE = 105,
    /// Holocene. Consensus-layer changes only; EVM matches Granite. Maps to CANCUN.
    HOLOCENE = 106,
    /// Isthmus. Ethereum Prague features, operator fee, BLS12-381 input limits. Maps to PRAGUE.
    ISTHMUS = 107,
    /// Jovian. Operator fee x100, DA footprint block limit, tighter precompile input limits.
    /// Maps to PRAGUE.
    JOVIAN = 108,
    /// Base Azul (May 2026). Ethereum Osaka features (EIP-7825 gas cap for user txs,
    /// EIP-7951 P256VERIFY at 6900 gas, EIP-7883 ModExp, EIP-7939 CLZ) with Jovian
    /// L1/operator fees and precompile input limits. Maps to OSAKA.
    AZUL = 109,
    /// Base Beryl. Adds native stateful precompiles (ActivationRegistry, PolicyRegistry V1,
    /// B-20 factory and Asset/Stablecoin V1 tokens). Maps to OSAKA.
    BERYL = 110,
    /// Base Cobalt. Adds PolicyRegistry V2 (composite policies), B-20 V2 (seize & UI
    /// multiplier), TxContext (0x8130..aa02), and NonceManager (0x8130..aa01) getters.
    /// Maps to OSAKA.
    COBALT = 111,
    /// Base Denim (mainnet tip). Adds 200 ms subsecond blocks (BaseTime predeploy),
    /// PolicyRegistry V3 (inverted policies), and B-20 V3 rules. Maps to OSAKA.
    DENIM = 112,

    /// Latest modeled OP Stack spec. Matches op-revm's `#[default]`.
    pub const DEFAULT = OpSpecId.JOVIAN;

    /// All modeled specs in activation order.
    pub const ALL = [_]OpSpecId{
        .BEDROCK,
        .REGOLITH,
        .CANYON,
        .ECOTONE,
        .FJORD,
        .GRANITE,
        .HOLOCENE,
        .ISTHMUS,
        .JOVIAN,
        .AZUL,
        .BERYL,
        .COBALT,
        .DENIM,
    };

    /// Underlying Ethereum hardfork (op-revm `into_eth_spec` + base/base Azul+ -> Osaka).
    pub fn toEthHardfork(self: OpSpecId) Hardfork {
        return switch (self) {
            .BEDROCK, .REGOLITH => Hardfork.MERGE,
            .CANYON => Hardfork.SHANGHAI,
            .ECOTONE, .FJORD, .GRANITE, .HOLOCENE => Hardfork.CANCUN,
            .ISTHMUS, .JOVIAN => Hardfork.PRAGUE,
            .AZUL, .BERYL, .COBALT, .DENIM => Hardfork.OSAKA,
        };
    }

    /// True if `self` activates at or after `target` (op-revm `is_enabled_in`).
    pub fn isAtLeast(self: OpSpecId, target: OpSpecId) bool {
        return @backingInt(self) >= @backingInt(target);
    }

    /// True if `self` activates before `target`.
    pub fn isBefore(self: OpSpecId, target: OpSpecId) bool {
        return @backingInt(self) < @backingInt(target);
    }

    pub fn toInt(self: OpSpecId) u8 {
        return @backingInt(self);
    }

    /// Lowercase name used by op-revm and chain configs (e.g. "jovian").
    pub fn name(self: OpSpecId) []const u8 {
        return switch (self) {
            .BEDROCK => "bedrock",
            .REGOLITH => "regolith",
            .CANYON => "canyon",
            .ECOTONE => "ecotone",
            .FJORD => "fjord",
            .GRANITE => "granite",
            .HOLOCENE => "holocene",
            .ISTHMUS => "isthmus",
            .JOVIAN => "jovian",
            .AZUL => "azul",
            .BERYL => "beryl",
            .COBALT => "cobalt",
            .DENIM => "denim",
        };
    }
};

test "OpSpecId discriminants match op-revm" {
    try std.testing.expectEqual(@as(u8, 100), OpSpecId.BEDROCK.toInt());
    try std.testing.expectEqual(@as(u8, 101), OpSpecId.REGOLITH.toInt());
    try std.testing.expectEqual(@as(u8, 102), OpSpecId.CANYON.toInt());
    try std.testing.expectEqual(@as(u8, 103), OpSpecId.ECOTONE.toInt());
    try std.testing.expectEqual(@as(u8, 104), OpSpecId.FJORD.toInt());
    try std.testing.expectEqual(@as(u8, 105), OpSpecId.GRANITE.toInt());
    try std.testing.expectEqual(@as(u8, 106), OpSpecId.HOLOCENE.toInt());
    try std.testing.expectEqual(@as(u8, 107), OpSpecId.ISTHMUS.toInt());
    try std.testing.expectEqual(@as(u8, 108), OpSpecId.JOVIAN.toInt());
    try std.testing.expectEqual(@as(u8, 109), OpSpecId.AZUL.toInt());
    try std.testing.expectEqual(@as(u8, 110), OpSpecId.BERYL.toInt());
    try std.testing.expectEqual(@as(u8, 111), OpSpecId.COBALT.toInt());
    try std.testing.expectEqual(@as(u8, 112), OpSpecId.DENIM.toInt());
}

test "OpSpecId ALL is strictly increasing" {
    for (OpSpecId.ALL[0 .. OpSpecId.ALL.len - 1], OpSpecId.ALL[1..]) |prev, next| {
        try std.testing.expect(prev.isBefore(next));
        try std.testing.expect(next.isAtLeast(prev));
        try std.testing.expect(!prev.isAtLeast(next));
    }
    try std.testing.expectEqual(@typeInfo(OpSpecId).@"enum".field_names.len, OpSpecId.ALL.len);
}

test "OpSpecId default is JOVIAN" {
    try std.testing.expectEqual(OpSpecId.JOVIAN, OpSpecId.DEFAULT);
}

test "OpSpecId toEthHardfork matches op-revm into_eth_spec" {
    try std.testing.expectEqual(Hardfork.MERGE, OpSpecId.BEDROCK.toEthHardfork());
    try std.testing.expectEqual(Hardfork.MERGE, OpSpecId.REGOLITH.toEthHardfork());
    try std.testing.expectEqual(Hardfork.SHANGHAI, OpSpecId.CANYON.toEthHardfork());
    try std.testing.expectEqual(Hardfork.CANCUN, OpSpecId.ECOTONE.toEthHardfork());
    try std.testing.expectEqual(Hardfork.CANCUN, OpSpecId.FJORD.toEthHardfork());
    try std.testing.expectEqual(Hardfork.CANCUN, OpSpecId.GRANITE.toEthHardfork());
    try std.testing.expectEqual(Hardfork.CANCUN, OpSpecId.HOLOCENE.toEthHardfork());
    try std.testing.expectEqual(Hardfork.PRAGUE, OpSpecId.ISTHMUS.toEthHardfork());
    try std.testing.expectEqual(Hardfork.PRAGUE, OpSpecId.JOVIAN.toEthHardfork());
    try std.testing.expectEqual(Hardfork.OSAKA, OpSpecId.AZUL.toEthHardfork());
    try std.testing.expectEqual(Hardfork.OSAKA, OpSpecId.BERYL.toEthHardfork());
    try std.testing.expectEqual(Hardfork.OSAKA, OpSpecId.COBALT.toEthHardfork());
    try std.testing.expectEqual(Hardfork.OSAKA, OpSpecId.DENIM.toEthHardfork());
}

test "OpSpecId isAtLeast is reflexive" {
    for (OpSpecId.ALL) |spec| {
        try std.testing.expect(spec.isAtLeast(spec));
        try std.testing.expect(!spec.isBefore(spec));
    }
}

test "OpSpecId names" {
    try std.testing.expectEqualStrings("bedrock", OpSpecId.BEDROCK.name());
    try std.testing.expectEqualStrings("jovian", OpSpecId.JOVIAN.name());
    try std.testing.expectEqualStrings("azul", OpSpecId.AZUL.name());
    try std.testing.expectEqualStrings("denim", OpSpecId.DENIM.name());
}
