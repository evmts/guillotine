//! Polygon PoS (Bor) hardfork identifiers and Mainnet/Amoy block schedules.
//!
//! Source: `0xPolygon/bor` `params/config.go` (`BorMainnetChainConfig`, `AmoyChainConfig`)
//! and `params/protocol_params.go`.

const std = @import("std");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;

/// Canonical Polygon PoS networks.
pub const PolygonChain = enum {
    mainnet,
    amoy,

    pub fn chainId(self: PolygonChain) u64 {
        return switch (self) {
            .mainnet => 137,
            .amoy => 80_002,
        };
    }

    pub fn l1ChainId(self: PolygonChain) u64 {
        return switch (self) {
            .mainnet => 1,
            .amoy => 11_155_111,
        };
    }

    pub fn name(self: PolygonChain) []const u8 {
        return switch (self) {
            .mainnet => "polygon",
            .amoy => "polygon-amoy",
        };
    }

    pub fn schedule(self: PolygonChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .amoy => AMOY,
        };
    }

    pub fn fromChainId(chain_id: u64) ?PolygonChain {
        return switch (chain_id) {
            137 => .mainnet,
            80_002 => .amoy,
            else => null,
        };
    }
};

/// Polygon PoS Bor execution hardfork identifiers in activation order.
pub const BorSpecId = enum(u8) {
    LONDON = 0,
    DELHI = 1,
    INDORE = 2,
    AGRA = 3,
    NAPOLI = 4,
    AHMEDABAD = 5,
    BHILAI = 6,
    RIO = 7,
    MADHUGIRI = 8,
    DANDELI = 9,
    LISOVO = 10,
    LISOVO_PRO = 11,
    GIUGLIANO = 12,
    CHICAGO = 13,
    VALENCIA = 14,
    AUSTIN = 15,
    UBURU = 16,
    SALVADOR = 17,

    /// Latest mainnet-active Polygon PoS spec (LisovoPro+ / Osaka execution parity).
    pub const DEFAULT = BorSpecId.LISOVO_PRO;

    pub const ALL = [_]BorSpecId{
        .LONDON,
        .DELHI,
        .INDORE,
        .AGRA,
        .NAPOLI,
        .AHMEDABAD,
        .BHILAI,
        .RIO,
        .MADHUGIRI,
        .DANDELI,
        .LISOVO,
        .LISOVO_PRO,
        .GIUGLIANO,
        .CHICAGO,
        .VALENCIA,
        .AUSTIN,
        .UBURU,
        .SALVADOR,
    };

    pub fn isAtLeast(self: BorSpecId, target: BorSpecId) bool {
        return @backingInt(self) >= @backingInt(target);
    }

    pub fn isBefore(self: BorSpecId, target: BorSpecId) bool {
        return @backingInt(self) < @backingInt(target);
    }

    /// Underlying Ethereum execution hardfork for this Bor spec.
    pub fn toEthHardfork(self: BorSpecId) Hardfork {
        return switch (self) {
            .LONDON, .DELHI, .INDORE => .LONDON,
            .AGRA => .SHANGHAI,
            .NAPOLI, .AHMEDABAD => .CANCUN,
            .BHILAI, .RIO => .PRAGUE,
            .MADHUGIRI,
            .DANDELI,
            .LISOVO,
            .LISOVO_PRO,
            .GIUGLIANO,
            .CHICAGO,
            .VALENCIA,
            .AUSTIN,
            .UBURU,
            .SALVADOR,
            => .OSAKA,
        };
    }

    /// Maximum deployed runtime bytecode size in bytes (`MaxCodeSizePostAhmedabad = 32768`).
    pub fn maxCodeSize(self: BorSpecId) u32 {
        return if (self.isAtLeast(.AHMEDABAD)) 32_768 else 24_576;
    }

    /// Maximum initcode size in bytes (Bor `core/state_transition.go` keeps 49152).
    pub fn maxInitCodeSize(_: BorSpecId) u32 {
        return 49_152;
    }

    /// Typical block gas limit in gas units (30M -> 45M Bhilai PIP-60 -> 60M Madhugiri+).
    pub fn blockGasLimit(self: BorSpecId) u64 {
        if (self.isAtLeast(.MADHUGIRI)) return 60_000_000;
        if (self.isAtLeast(.BHILAI)) return 45_000_000;
        return 30_000_000;
    }

    /// EIP-7825 per-transaction gas limit cap (`16_777_216` from Madhugiri onward).
    pub fn txGasLimitCap(self: BorSpecId) ?u64 {
        return if (self.isAtLeast(.MADHUGIRI)) 16_777_216 else null;
    }

    /// Target block time in milliseconds (`2000` ms pre-Madhugiri, `1000` ms Madhugiri+).
    pub fn blockTimeMs(self: BorSpecId) u64 {
        return if (self.isAtLeast(.MADHUGIRI)) 1_000 else 2_000;
    }

    /// Bor EIP-1559 `BaseFeeChangeDenominator` (8 -> 16 Delhi -> 64 Bhilai PIP-58).
    pub fn baseFeeChangeDenominator(self: BorSpecId) u64 {
        if (self.isAtLeast(.BHILAI)) return 64;
        if (self.isAtLeast(.DELHI)) return 16;
        return 8;
    }

    /// Bor EIP-1559 target gas percentage (`50%` pre-Dandeli, `65%` Dandeli+ PIP-75).
    pub fn targetGasPercentage(self: BorSpecId) u64 {
        return if (self.isAtLeast(.DANDELI)) 65 else 50;
    }

    /// True if RIP-7212 / EIP-7951 `P256VERIFY` (`0x100`) is active.
    pub fn hasP256Verify(self: BorSpecId) bool {
        return self.isAtLeast(.NAPOLI);
    }

    /// Gas cost for `P256VERIFY` (`3450` Napoli..Dandeli, `6900` Lisovo+, null before Napoli).
    pub fn p256VerifyGas(self: BorSpecId) ?u64 {
        if (self.isAtLeast(.LISOVO)) return 6_900;
        if (self.isAtLeast(.NAPOLI)) return 3_450;
        return null;
    }

    /// True when EIP-7939 `CLZ` (`0x1E`) is active (Lisovo onward).
    pub fn hasClz(self: BorSpecId) bool {
        return self.isAtLeast(.LISOVO);
    }

    /// True when Bor removes KZG `0x0A` (no EIP-4844 blobs on Polygon PoS Napoli..Bhilai and LisovoPro+).
    pub fn disablesKzgPrecompile(self: BorSpecId) bool {
        return self.isAtLeast(.NAPOLI) and (self.isBefore(.MADHUGIRI) or self.isAtLeast(.LISOVO_PRO));
    }

    pub fn name(self: BorSpecId) []const u8 {
        return switch (self) {
            .LONDON => "london",
            .DELHI => "delhi",
            .INDORE => "indore",
            .AGRA => "agra",
            .NAPOLI => "napoli",
            .AHMEDABAD => "ahmedabad",
            .BHILAI => "bhilai",
            .RIO => "rio",
            .MADHUGIRI => "madhugiri",
            .DANDELI => "dandeli",
            .LISOVO => "lisovo",
            .LISOVO_PRO => "lisovo-pro",
            .GIUGLIANO => "giugliano",
            .CHICAGO => "chicago",
            .VALENCIA => "valencia",
            .AUSTIN => "austin",
            .UBURU => "uburu",
            .SALVADOR => "salvador",
        };
    }
};

/// Block-number hardfork activation schedule for one Polygon PoS network.
pub const Schedule = struct {
    london: u64,
    delhi: u64,
    indore: u64,
    agra: u64,
    napoli: u64,
    ahmedabad: u64,
    bhilai: u64,
    rio: u64,
    madhugiri: u64,
    dandeli: u64,
    lisovo: u64,
    lisovo_pro: u64,
    giugliano: u64,
    chicago: u64,
    valencia: u64,
    austin: u64,
    uburu: u64,
    salvador: u64,

    /// Resolve active `BorSpecId` at `block_number`.
    /// Returns `error.PreLondonBlock` before the London/Jaipur EIP-1559 activation block.
    pub fn specAt(self: Schedule, block_number: u64) error{PreLondonBlock}!BorSpecId {
        if (block_number < self.london) return error.PreLondonBlock;
        if (block_number >= self.salvador) return .SALVADOR;
        if (block_number >= self.uburu) return .UBURU;
        if (block_number >= self.austin) return .AUSTIN;
        if (block_number >= self.valencia) return .VALENCIA;
        if (block_number >= self.chicago) return .CHICAGO;
        if (block_number >= self.giugliano) return .GIUGLIANO;
        if (block_number >= self.lisovo_pro) return .LISOVO_PRO;
        if (block_number >= self.lisovo) return .LISOVO;
        if (block_number >= self.dandeli) return .DANDELI;
        if (block_number >= self.madhugiri) return .MADHUGIRI;
        if (block_number >= self.rio) return .RIO;
        if (block_number >= self.bhilai) return .BHILAI;
        if (block_number >= self.ahmedabad) return .AHMEDABAD;
        if (block_number >= self.napoli) return .NAPOLI;
        if (block_number >= self.agra) return .AGRA;
        if (block_number >= self.indore) return .INDORE;
        if (block_number >= self.delhi) return .DELHI;
        return .LONDON;
    }

    pub fn activationBlock(self: Schedule, spec: BorSpecId) u64 {
        return switch (spec) {
            .LONDON => self.london,
            .DELHI => self.delhi,
            .INDORE => self.indore,
            .AGRA => self.agra,
            .NAPOLI => self.napoli,
            .AHMEDABAD => self.ahmedabad,
            .BHILAI => self.bhilai,
            .RIO => self.rio,
            .MADHUGIRI => self.madhugiri,
            .DANDELI => self.dandeli,
            .LISOVO => self.lisovo,
            .LISOVO_PRO => self.lisovo_pro,
            .GIUGLIANO => self.giugliano,
            .CHICAGO => self.chicago,
            .VALENCIA => self.valencia,
            .AUSTIN => self.austin,
            .UBURU => self.uburu,
            .SALVADOR => self.salvador,
        };
    }
};

/// Polygon PoS Mainnet (chain ID 137), pinned to `0xPolygon/bor` `BorMainnetChainConfig`.
pub const MAINNET = Schedule{
    .london = 23_850_000,
    .delhi = 38_189_056,
    .indore = 44_934_656,
    .agra = 50_523_000,
    .napoli = 54_876_000,
    .ahmedabad = 62_278_656,
    .bhilai = 73_440_256,
    .rio = 77_414_656,
    .madhugiri = 80_084_800,
    .dandeli = 81_424_000,
    .lisovo = 83_756_500,
    .lisovo_pro = 83_756_500,
    .giugliano = 85_268_500,
    .chicago = 87_218_600,
    .valencia = 89_531_000,
    .austin = 91_949_700,
    .uburu = 96_787_900,
    .salvador = 98_688_600,
};

/// Polygon PoS Amoy Testnet (chain ID 80002), pinned to `0xPolygon/bor` `AmoyChainConfig`.
pub const AMOY = Schedule{
    .london = 73_100,
    .delhi = 73_100,
    .indore = 73_100,
    .agra = 73_100,
    .napoli = 5_423_600,
    .ahmedabad = 11_865_856,
    .bhilai = 22_765_056,
    .rio = 26_272_256,
    .madhugiri = 28_899_616,
    .dandeli = 31_890_000,
    .lisovo = 33_634_700,
    .lisovo_pro = 34_062_000,
    .giugliano = 35_573_500,
    .chicago = 38_358_000,
    .valencia = 40_776_000,
    .austin = 44_120_000,
    .uburu = 51_978_200,
    .salvador = 54_310_900,
};

const testing = std.testing;

test "PolygonChain IDs and lookup" {
    try testing.expectEqual(@as(u64, 137), PolygonChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 80_002), PolygonChain.amoy.chainId());
    try testing.expectEqual(PolygonChain.mainnet, PolygonChain.fromChainId(137).?);
    try testing.expectEqual(PolygonChain.amoy, PolygonChain.fromChainId(80_002).?);
    try testing.expect(PolygonChain.fromChainId(1) == null);
}

test "Polygon mainnet spec transitions at exact Bor block boundaries" {
    const s = MAINNET;
    try testing.expectError(error.PreLondonBlock, s.specAt(s.london - 1));
    try testing.expectEqual(BorSpecId.LONDON, try s.specAt(s.london));
    try testing.expectEqual(BorSpecId.DELHI, try s.specAt(s.delhi));
    try testing.expectEqual(BorSpecId.AGRA, try s.specAt(s.agra));
    try testing.expectEqual(BorSpecId.NAPOLI, try s.specAt(s.napoli));
    try testing.expectEqual(BorSpecId.AHMEDABAD, try s.specAt(s.ahmedabad));
    try testing.expectEqual(BorSpecId.BHILAI, try s.specAt(s.bhilai));
    try testing.expectEqual(BorSpecId.RIO, try s.specAt(s.rio));
    try testing.expectEqual(BorSpecId.MADHUGIRI, try s.specAt(s.madhugiri));
    try testing.expectEqual(BorSpecId.DANDELI, try s.specAt(s.dandeli));
    // Lisovo and LisovoPro activate at the same mainnet block (83,756,500).
    try testing.expectEqual(BorSpecId.LISOVO_PRO, try s.specAt(s.lisovo));
    try testing.expectEqual(BorSpecId.SALVADOR, try s.specAt(s.salvador));
}

test "BorSpecId consensus parameters match 0xPolygon/bor" {
    try testing.expectEqual(@as(u32, 24_576), BorSpecId.NAPOLI.maxCodeSize());
    try testing.expectEqual(@as(u32, 32_768), BorSpecId.AHMEDABAD.maxCodeSize());
    try testing.expectEqual(@as(u64, 8), BorSpecId.LONDON.baseFeeChangeDenominator());
    try testing.expectEqual(@as(u64, 16), BorSpecId.DELHI.baseFeeChangeDenominator());
    try testing.expectEqual(@as(u64, 64), BorSpecId.BHILAI.baseFeeChangeDenominator());
    try testing.expectEqual(@as(u64, 50), BorSpecId.MADHUGIRI.targetGasPercentage());
    try testing.expectEqual(@as(u64, 65), BorSpecId.DANDELI.targetGasPercentage());
    try testing.expectEqual(@as(?u64, null), BorSpecId.AGRA.p256VerifyGas());
    try testing.expectEqual(@as(?u64, 3_450), BorSpecId.NAPOLI.p256VerifyGas());
    try testing.expectEqual(@as(?u64, 6_900), BorSpecId.LISOVO.p256VerifyGas());
    try testing.expectEqual(@as(?u64, 16_777_216), BorSpecId.MADHUGIRI.txGasLimitCap());
    try testing.expectEqual(@as(u64, 1_000), BorSpecId.MADHUGIRI.blockTimeMs());
}
