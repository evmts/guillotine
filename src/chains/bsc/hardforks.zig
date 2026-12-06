//! BNB Smart Chain (BSC) hardfork identifiers and Mainnet/Chapel activation schedules.
//!
//! Source: `bnb-chain/bsc` `params/config.go` (`BSCChainConfig`, `ChapelChainConfig`),
//! `params/protocol_params.go`, and `consensus/parlia/parlia.go`, pinned to commit
//! `26d60afe34077c39b428c79a51f1e3b4dfb669d7`.
//!
//! Forks before London activate by block number; Shanghai/Kepler and later activate
//! by block timestamp (`IsX(num, time) = IsLondon(num) && time >= XTime`).

const std = @import("std");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;

/// Canonical BSC networks.
pub const BscChain = enum {
    mainnet,
    chapel,

    pub fn chainId(self: BscChain) u64 {
        return switch (self) {
            .mainnet => 56,
            .chapel => 97,
        };
    }

    pub fn name(self: BscChain) []const u8 {
        return switch (self) {
            .mainnet => "bsc",
            .chapel => "bsc-chapel",
        };
    }

    pub fn schedule(self: BscChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .chapel => CHAPEL,
        };
    }

    pub fn fromChainId(chain_id: u64) ?BscChain {
        return switch (chain_id) {
            56 => .mainnet,
            97 => .chapel,
            else => null,
        };
    }
};

/// BSC execution specs modeled by Guillotine, in activation order.
///
/// Pascal activates together with Prague (EIP-7702, EIP-2537, EIP-7623, EIP-2935).
/// Mendel activates together with Osaka (EIP-7825, EIP-7823, EIP-7883, EIP-7939,
/// EIP-7951). Jenner (BEP-706 CAS20 stateful precompiles) is not modeled:
/// `Schedule.specAt` returns `error.JennerNotSupported` from its activation time.
pub const BscSpecId = enum(u8) {
    PASCAL = 0,
    LORENTZ = 1,
    MAXWELL = 2,
    FERMI = 3,
    MENDEL = 4,
    PASTEUR = 5,

    /// Latest modeled spec (mainnet-active since 2026-08-25).
    pub const DEFAULT = BscSpecId.PASTEUR;

    pub const ALL = [_]BscSpecId{ .PASCAL, .LORENTZ, .MAXWELL, .FERMI, .MENDEL, .PASTEUR };

    pub fn isAtLeast(self: BscSpecId, target: BscSpecId) bool {
        return @backingInt(self) >= @backingInt(target);
    }

    pub fn isBefore(self: BscSpecId, target: BscSpecId) bool {
        return @backingInt(self) < @backingInt(target);
    }

    /// Underlying Ethereum execution hardfork (`PragueTime == PascalTime`, `OsakaTime == MendelTime`).
    pub fn toEthHardfork(self: BscSpecId) Hardfork {
        return if (self.isAtLeast(.MENDEL)) .OSAKA else .PRAGUE;
    }

    /// Parlia block interval in milliseconds (`parlia.go`: 3000 -> 1500 -> 750 -> 450).
    pub fn blockIntervalMs(self: BscSpecId) u64 {
        if (self.isAtLeast(.FERMI)) return 450;
        if (self.isAtLeast(.MAXWELL)) return 750;
        if (self.isAtLeast(.LORENTZ)) return 1_500;
        return 3_000;
    }

    /// Parlia validator-set epoch length in blocks (`parlia.go`: 200 -> 500 -> 1000).
    pub fn epochLength(self: BscSpecId) u64 {
        if (self.isAtLeast(.MAXWELL)) return 1_000;
        if (self.isAtLeast(.LORENTZ)) return 500;
        return 200;
    }

    /// Divisor bounding the per-block gas limit change (`256` before Lorentz, `1024` after).
    pub fn gasLimitBoundDivisor(self: BscSpecId) u64 {
        return if (self.isAtLeast(.LORENTZ)) 1_024 else 256;
    }

    /// Upper bound of the validator-voted block gas limit used to size the EVM.
    /// The header gas limit is not a protocol constant on BSC: validators move it
    /// within `parent / gasLimitBoundDivisor`. `140_000_000` is the highest value
    /// mainnet has run (3 s blocks); `MINER_DEFAULT_GAS_CEIL` is today's default.
    pub fn blockGasLimit(_: BscSpecId) u64 {
        return MAX_BLOCK_GAS_LIMIT;
    }

    /// EIP-7825 per-transaction gas cap (`params.MaxTxGas = 1 << 24`, Osaka/Mendel onward).
    pub fn txGasLimitCap(self: BscSpecId) ?u64 {
        return if (self.isAtLeast(.MENDEL)) 16_777_216 else null;
    }

    /// Maximum deployed runtime bytecode size (`params.MaxCodeSize`).
    pub fn maxCodeSize(_: BscSpecId) u32 {
        return 24_576;
    }

    /// Maximum initcode size (`params.MaxInitCodeSize`).
    pub fn maxInitCodeSize(_: BscSpecId) u32 {
        return 49_152;
    }

    /// `P256VERIFY` (`0x100`) gas: `3450` before Osaka, `6900` (EIP-7951) from Mendel.
    pub fn p256VerifyGas(self: BscSpecId) u64 {
        return if (self.isAtLeast(.MENDEL)) 6_900 else 3_450;
    }

    /// True when EIP-7939 `CLZ` (`0x1E`) is active (Osaka, from Mendel).
    pub fn hasClz(self: BscSpecId) bool {
        return self.isAtLeast(.MENDEL);
    }

    /// BEP-657 (Mendel): blob transactions are only allowed in blocks where
    /// `number % interval == 0`. Returns null before Mendel (every block is eligible).
    pub fn blobEligibleBlockInterval(self: BscSpecId) ?u64 {
        return if (self.isAtLeast(.MENDEL)) BLOB_ELIGIBLE_BLOCK_INTERVAL else null;
    }

    /// True when the Beacon Chain light-client precompiles `0x64` and `0x65` are
    /// deprecated and fail on every input (`PrecompiledContractsPasteur`).
    pub fn deprecatesBeaconLightClient(self: BscSpecId) bool {
        return self.isAtLeast(.PASTEUR);
    }

    pub fn name(self: BscSpecId) []const u8 {
        return switch (self) {
            .PASCAL => "pascal",
            .LORENTZ => "lorentz",
            .MAXWELL => "maxwell",
            .FERMI => "fermi",
            .MENDEL => "mendel",
            .PASTEUR => "pasteur",
        };
    }
};

/// Highest block gas limit BSC mainnet has run (pre-Lorentz, 3 s blocks).
pub const MAX_BLOCK_GAS_LIMIT: u64 = 140_000_000;
/// `miner/minerconfig/config.go` `defaultGasCeil` at the pinned commit.
pub const MINER_DEFAULT_GAS_CEIL: u64 = 55_000_000;
/// `params.MinGasLimit`.
pub const MIN_GAS_LIMIT: u64 = 5_000;
/// `params.BlobEligibleBlockInterval` (BEP-657).
pub const BLOB_ELIGIBLE_BLOCK_INTERVAL: u64 = 5;

pub const SpecError = error{ PrePascalTimestamp, JennerNotSupported };

/// Hardfork activation schedule for one BSC network.
/// `*_block` fields are block numbers; `*_time` fields are Unix timestamps in seconds.
pub const Schedule = struct {
    ramanujan_block: u64,
    niels_block: u64,
    mirror_sync_block: u64,
    bruno_block: u64,
    euler_block: u64,
    gibbs_block: u64,
    nano_block: u64,
    moran_block: u64,
    planck_block: u64,
    luban_block: u64,
    plato_block: u64,
    /// Berlin, London, and Hertz share one activation block on both networks.
    london_block: u64,
    hertzfix_block: u64,
    shanghai_time: u64,
    kepler_time: u64,
    feynman_time: u64,
    feynman_fix_time: u64,
    cancun_time: u64,
    haber_time: u64,
    haber_fix_time: u64,
    bohr_time: u64,
    /// Pascal and Prague share one activation time.
    pascal_time: u64,
    lorentz_time: u64,
    maxwell_time: u64,
    fermi_time: u64,
    /// Mendel and Osaka share one activation time.
    mendel_time: u64,
    pasteur_time: u64,
    jenner_time: u64,

    /// Resolve the active modeled `BscSpecId` at block `timestamp` (seconds).
    pub fn specAt(self: Schedule, timestamp: u64) SpecError!BscSpecId {
        if (timestamp < self.pascal_time) return error.PrePascalTimestamp;
        if (timestamp >= self.jenner_time) return error.JennerNotSupported;
        if (timestamp >= self.pasteur_time) return .PASTEUR;
        if (timestamp >= self.mendel_time) return .MENDEL;
        if (timestamp >= self.fermi_time) return .FERMI;
        if (timestamp >= self.maxwell_time) return .MAXWELL;
        if (timestamp >= self.lorentz_time) return .LORENTZ;
        return .PASCAL;
    }

    pub fn activationTime(self: Schedule, spec: BscSpecId) u64 {
        return switch (spec) {
            .PASCAL => self.pascal_time,
            .LORENTZ => self.lorentz_time,
            .MAXWELL => self.maxwell_time,
            .FERMI => self.fermi_time,
            .MENDEL => self.mendel_time,
            .PASTEUR => self.pasteur_time,
        };
    }
};

/// BSC Mainnet (chain ID 56), `params.BSCChainConfig`.
pub const MAINNET = Schedule{
    .ramanujan_block = 0,
    .niels_block = 0,
    .mirror_sync_block = 5_184_000,
    .bruno_block = 13_082_000,
    .euler_block = 18_907_621,
    .gibbs_block = 23_846_001,
    .nano_block = 21_962_149,
    .moran_block = 22_107_423,
    .planck_block = 27_281_024,
    .luban_block = 29_020_050,
    .plato_block = 30_720_096,
    .london_block = 31_302_048,
    .hertzfix_block = 34_140_700,
    .shanghai_time = 1_705_996_800,
    .kepler_time = 1_705_996_800,
    .feynman_time = 1_713_419_340,
    .feynman_fix_time = 1_713_419_340,
    .cancun_time = 1_718_863_500,
    .haber_time = 1_718_863_500,
    .haber_fix_time = 1_727_316_120,
    .bohr_time = 1_727_317_200,
    .pascal_time = 1_742_436_600,
    .lorentz_time = 1_745_903_100,
    .maxwell_time = 1_751_250_600,
    .fermi_time = 1_768_357_800,
    .mendel_time = 1_777_343_400,
    .pasteur_time = 1_787_625_000,
    .jenner_time = 1_796_697_000,
};

/// BSC Chapel Testnet (chain ID 97), `params.ChapelChainConfig`.
pub const CHAPEL = Schedule{
    .ramanujan_block = 1_010_000,
    .niels_block = 1_014_369,
    .mirror_sync_block = 5_582_500,
    .bruno_block = 13_837_000,
    .euler_block = 19_203_503,
    .gibbs_block = 22_800_220,
    .nano_block = 23_482_428,
    .moran_block = 23_603_940,
    .planck_block = 28_196_022,
    .luban_block = 29_295_050,
    .plato_block = 29_861_024,
    .london_block = 31_103_030,
    .hertzfix_block = 35_682_300,
    .shanghai_time = 1_702_972_800,
    .kepler_time = 1_702_972_800,
    .feynman_time = 1_710_136_800,
    .feynman_fix_time = 1_711_342_800,
    .cancun_time = 1_713_330_442,
    .haber_time = 1_716_962_820,
    .haber_fix_time = 1_719_986_788,
    .bohr_time = 1_724_116_996,
    .pascal_time = 1_740_452_880,
    .lorentz_time = 1_744_097_580,
    .maxwell_time = 1_748_243_100,
    .fermi_time = 1_762_741_500,
    .mendel_time = 1_774_319_400,
    .pasteur_time = 1_784_601_000,
    .jenner_time = 1_793_241_000,
};

const testing = std.testing;

test "BscChain IDs and lookup" {
    try testing.expectEqual(@as(u64, 56), BscChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 97), BscChain.chapel.chainId());
    try testing.expectEqual(BscChain.mainnet, BscChain.fromChainId(56).?);
    try testing.expectEqual(BscChain.chapel, BscChain.fromChainId(97).?);
    try testing.expect(BscChain.fromChainId(1) == null);
    try testing.expectEqualStrings("bsc", BscChain.mainnet.name());
}

test "BSC mainnet and Chapel spec transitions at exact upstream timestamps" {
    for ([_]BscChain{ .mainnet, .chapel }) |chain| {
        const s = chain.schedule();
        try testing.expectError(error.PrePascalTimestamp, s.specAt(s.pascal_time - 1));
        try testing.expectEqual(BscSpecId.PASCAL, try s.specAt(s.pascal_time));
        try testing.expectEqual(BscSpecId.PASCAL, try s.specAt(s.lorentz_time - 1));
        try testing.expectEqual(BscSpecId.LORENTZ, try s.specAt(s.lorentz_time));
        try testing.expectEqual(BscSpecId.MAXWELL, try s.specAt(s.maxwell_time));
        try testing.expectEqual(BscSpecId.FERMI, try s.specAt(s.fermi_time));
        try testing.expectEqual(BscSpecId.FERMI, try s.specAt(s.mendel_time - 1));
        try testing.expectEqual(BscSpecId.MENDEL, try s.specAt(s.mendel_time));
        try testing.expectEqual(BscSpecId.PASTEUR, try s.specAt(s.pasteur_time));
        try testing.expectEqual(BscSpecId.PASTEUR, try s.specAt(s.jenner_time - 1));
        try testing.expectError(error.JennerNotSupported, s.specAt(s.jenner_time));
        for (BscSpecId.ALL) |spec| {
            try testing.expectEqual(spec, try s.specAt(s.activationTime(spec)));
        }
    }
    // Mainnet values quoted from `params.BSCChainConfig`.
    try testing.expectEqual(@as(u64, 1_742_436_600), MAINNET.pascal_time);
    try testing.expectEqual(@as(u64, 1_745_903_100), MAINNET.lorentz_time);
    try testing.expectEqual(@as(u64, 1_751_250_600), MAINNET.maxwell_time);
    try testing.expectEqual(@as(u64, 1_768_357_800), MAINNET.fermi_time);
    try testing.expectEqual(@as(u64, 31_302_048), MAINNET.london_block);
    // Chapel values quoted from `params.ChapelChainConfig`.
    try testing.expectEqual(@as(u64, 1_740_452_880), CHAPEL.pascal_time);
    try testing.expectEqual(@as(u64, 1_744_097_580), CHAPEL.lorentz_time);
    try testing.expectEqual(@as(u64, 1_748_243_100), CHAPEL.maxwell_time);
    try testing.expectEqual(@as(u64, 1_762_741_500), CHAPEL.fermi_time);
}

test "BscSpecId consensus parameters match bnb-chain/bsc" {
    try testing.expectEqual(Hardfork.PRAGUE, BscSpecId.PASCAL.toEthHardfork());
    try testing.expectEqual(Hardfork.PRAGUE, BscSpecId.FERMI.toEthHardfork());
    try testing.expectEqual(Hardfork.OSAKA, BscSpecId.MENDEL.toEthHardfork());
    try testing.expectEqual(@as(u64, 3_000), BscSpecId.PASCAL.blockIntervalMs());
    try testing.expectEqual(@as(u64, 1_500), BscSpecId.LORENTZ.blockIntervalMs());
    try testing.expectEqual(@as(u64, 750), BscSpecId.MAXWELL.blockIntervalMs());
    try testing.expectEqual(@as(u64, 450), BscSpecId.FERMI.blockIntervalMs());
    try testing.expectEqual(@as(u64, 200), BscSpecId.PASCAL.epochLength());
    try testing.expectEqual(@as(u64, 500), BscSpecId.LORENTZ.epochLength());
    try testing.expectEqual(@as(u64, 1_000), BscSpecId.MAXWELL.epochLength());
    try testing.expectEqual(@as(u64, 256), BscSpecId.PASCAL.gasLimitBoundDivisor());
    try testing.expectEqual(@as(u64, 1_024), BscSpecId.LORENTZ.gasLimitBoundDivisor());
    try testing.expectEqual(@as(u64, 140_000_000), BscSpecId.PASCAL.blockGasLimit());
    try testing.expectEqual(@as(?u64, null), BscSpecId.FERMI.txGasLimitCap());
    try testing.expectEqual(@as(?u64, 16_777_216), BscSpecId.MENDEL.txGasLimitCap());
    try testing.expectEqual(@as(u64, 3_450), BscSpecId.FERMI.p256VerifyGas());
    try testing.expectEqual(@as(u64, 6_900), BscSpecId.MENDEL.p256VerifyGas());
    try testing.expectEqual(@as(?u64, null), BscSpecId.FERMI.blobEligibleBlockInterval());
    try testing.expectEqual(@as(?u64, 5), BscSpecId.MENDEL.blobEligibleBlockInterval());
    try testing.expect(!BscSpecId.MENDEL.deprecatesBeaconLightClient());
    try testing.expect(BscSpecId.PASTEUR.deprecatesBeaconLightClient());
}
