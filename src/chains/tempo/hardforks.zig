//! Tempo hardfork identifiers and Mainnet (Presto) / Moderato activation schedules.
//!
//! Source: `tempoxyz/tempo` `crates/hardfork/src/lib.rs` (`TempoHardfork`),
//! `crates/hardfork/src/constants.rs` (`mainnet`, `moderato`, `gas`) and
//! `crates/chainspec/src/genesis/{presto,moderato}.json`.

const std = @import("std");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;

/// Protocol block gas limit (`gasLimit = 0x1dcd6500` in both genesis files).
pub const BLOCK_GAS_LIMIT: u64 = 500_000_000;
/// Simplex BFT target block time.
pub const BLOCK_TIME_MS: u64 = 500;
/// EIP-7825 transaction gas cap that applies before T1A.
pub const OSAKA_TX_GAS_LIMIT_CAP: u64 = 16_777_216;
/// `TEMPO_T1_TX_GAS_LIMIT_CAP` and `TEMPO_T1_GENERAL_GAS_LIMIT`.
pub const T1_TX_GAS_LIMIT_CAP: u64 = 30_000_000;
pub const T1_GENERAL_GAS_LIMIT: u64 = 30_000_000;

/// Canonical Tempo networks.
pub const TempoChain = enum {
    mainnet,
    moderato,

    pub fn chainId(self: TempoChain) u64 {
        return switch (self) {
            .mainnet => 4_217,
            .moderato => 42_431,
        };
    }

    pub fn name(self: TempoChain) []const u8 {
        return switch (self) {
            .mainnet => "tempo",
            .moderato => "tempo-moderato",
        };
    }

    pub fn schedule(self: TempoChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .moderato => MODERATO,
        };
    }

    pub fn fromChainId(chain_id: u64) ?TempoChain {
        return switch (chain_id) {
            4_217 => .mainnet,
            42_431 => .moderato,
            else => null,
        };
    }
};

/// Tempo hardforks in activation order (`TempoHardfork::VARIANTS`).
pub const TempoSpecId = enum(u8) {
    GENESIS = 0,
    T0 = 1,
    T1 = 2,
    T1A = 3,
    T1B = 4,
    T1C = 5,
    T2 = 6,
    T3 = 7,
    T4 = 8,
    T5 = 9,
    T6 = 10,
    T7 = 11,
    T8 = 12,
    T9 = 13,
    T10 = 14,
    T11 = 15,
    T12 = 16,
    T13 = 17,
    T14 = 18,
    T15 = 19,

    pub const COUNT = 20;
    pub const ALL = [COUNT]TempoSpecId{
        .GENESIS, .T0, .T1, .T1A, .T1B, .T1C, .T2,  .T3,  .T4,  .T5,
        .T6,      .T7, .T8, .T9,  .T10, .T11, .T12, .T13, .T14, .T15,
    };
    /// The ruleset `TempoHost` executes. T1 reprices `SSTORE`, `CREATE` and code
    /// deposit (TIP-1000), which `EvmConfig` cannot express, so later forks are
    /// schedule and parameter data only.
    pub const HOST: TempoSpecId = .T0;

    pub fn isAtLeast(self: TempoSpecId, other: TempoSpecId) bool {
        return @backingInt(self) >= @backingInt(other);
    }

    pub fn isBefore(self: TempoSpecId, other: TempoSpecId) bool {
        return @backingInt(self) < @backingInt(other);
    }

    pub fn slug(self: TempoSpecId) []const u8 {
        return switch (self) {
            .GENESIS => "genesis",
            .T0 => "t0",
            .T1 => "t1",
            .T1A => "t1a",
            .T1B => "t1b",
            .T1C => "t1c",
            .T2 => "t2",
            .T3 => "t3",
            .T4 => "t4",
            .T5 => "t5",
            .T6 => "t6",
            .T7 => "t7",
            .T8 => "t8",
            .T9 => "t9",
            .T10 => "t10",
            .T11 => "t11",
            .T12 => "t12",
            .T13 => "t13",
            .T14 => "t14",
            .T15 => "t15",
        };
    }

    /// `From<TempoHardfork> for SpecId`: every Tempo fork runs Osaka opcodes.
    pub fn toEthHardfork(_: TempoSpecId) Hardfork {
        return .OSAKA;
    }

    /// `TempoPrecompiles::base_precompiles`: the Ethereum precompile set is Prague
    /// before T1C and Osaka (adds `P256VERIFY`, reprices `MODEXP`) from T1C.
    pub fn precompileHardfork(self: TempoSpecId) Hardfork {
        return if (self.isAtLeast(.T1C)) .OSAKA else .PRAGUE;
    }

    /// True when `TempoHost` can execute this fork with exact gas.
    pub fn isExecutable(self: TempoSpecId) bool {
        return self == HOST;
    }

    /// `tx_gas_limit_cap`: EIP-7825 before T1A, 30M from T1A.
    pub fn txGasLimitCap(self: TempoSpecId) u64 {
        return if (self.isAtLeast(.T1A)) T1_TX_GAS_LIMIT_CAP else OSAKA_TX_GAS_LIMIT_CAP;
    }

    /// `shared_gas_limit`: a tenth of the block before T4, zero from T4.
    pub fn sharedGasLimit(self: TempoSpecId, block_gas_limit: u64) u64 {
        return if (self.isAtLeast(.T4)) 0 else block_gas_limit / 10;
    }

    /// `general_gas_limit_at`: fixed 30M from T1, half of the non-shared gas before.
    pub fn generalGasLimit(self: TempoSpecId, block_gas_limit: u64) u64 {
        if (self.isAtLeast(.T1)) return T1_GENERAL_GAS_LIMIT;
        return (block_gas_limit - self.sharedGasLimit(block_gas_limit)) / 2;
    }

    /// `gas_existing_nonce_key`: cold `SLOAD` + warm `SSTORE` reset (+2 warm reads from T2).
    pub fn gasExistingNonceKey(self: TempoSpecId) u64 {
        return if (self.isAtLeast(.T2)) 5_200 else 5_000;
    }

    /// `gas_new_nonce_key`: cold `SLOAD` + `SSTORE` set (+2 warm reads from T2).
    pub fn gasNewNonceKey(self: TempoSpecId) u64 {
        return if (self.isAtLeast(.T2)) 22_300 else 22_100;
    }

    /// `expiring_nonce_set_capacity`.
    pub fn expiringNonceSetCapacity(self: TempoSpecId) u32 {
        return if (self.isAtLeast(.T11)) 3_000_000 else 300_000;
    }

    /// `expiring_nonce_max_expiry_secs`.
    pub fn expiringNonceMaxExpirySecs(self: TempoSpecId) u64 {
        return if (self.isAtLeast(.T11)) 300 else 30;
    }

    /// `input_cost` per 32-byte word of precompile calldata.
    pub fn precompileInputWordCost(self: TempoSpecId) u64 {
        return if (self.isAtLeast(.T11)) 30 else 6;
    }
};

/// Activation timestamps (and blocks, where upstream pins them) of one network.
pub const Schedule = struct {
    /// Indexed by `@intFromEnum(TempoSpecId)`; null means not scheduled.
    timestamps: [TempoSpecId.COUNT]?u64,
    /// Activation blocks; upstream records them through T2 only.
    blocks: [TempoSpecId.COUNT]?u64,

    pub fn activationTimestamp(self: Schedule, spec: TempoSpecId) ?u64 {
        return self.timestamps[@backingInt(spec)];
    }

    pub fn activationBlock(self: Schedule, spec: TempoSpecId) ?u64 {
        return self.blocks[@backingInt(spec)];
    }

    /// `tempo_hardfork_at`: the latest fork whose activation is at or before `timestamp`.
    pub fn specAt(self: Schedule, timestamp: u64) TempoSpecId {
        var idx: usize = TempoSpecId.COUNT;
        while (idx > 0) {
            idx -= 1;
            if (self.timestamps[idx]) |activation| {
                if (timestamp >= activation) return TempoSpecId.ALL[idx];
            }
        }
        return .GENESIS;
    }
};

pub const MAINNET = Schedule{
    .timestamps = .{
        0,             0,             1_770_908_400, 1_770_908_400, 1_771_858_800,
        1_773_327_600, 1_774_965_600, 1_777_298_400, 1_779_112_800, 1_781_013_600,
        1_782_223_200, 1_783_605_600, 1_785_420_000, 1_786_024_800, 1_787_320_800,
        1_789_048_800, 1_791_900_000, 1_793_718_000, 1_796_742_000, null,
    },
    .blocks = .{
        0,         0,          4_494_230, 4_494_230, 6_253_936,
        8_967_991, 12_286_033, null,      null,      null,
        null,      null,       null,      null,      null,
        null,      null,       null,      null,      null,
    },
};

pub const MODERATO = Schedule{
    .timestamps = .{
        0,             1_770_303_600, 1_770_303_600, 1_771_858_800, 1_771_858_800,
        1_773_068_400, 1_774_537_200, 1_776_780_000, 1_778_767_200, 1_780_495_200,
        1_781_791_200, 1_783_000_800, 1_785_160_800, 1_785_938_400, 1_787_234_400,
        1_788_962_400, 1_791_468_000, 1_793_286_000, 1_795_532_400, null,
    },
    .blocks = .{
        0,         3_767_359,  3_767_359, 6_033_587, 6_033_587,
        7_768_256, 10_072_242, null,      null,      null,
        null,      null,       null,      null,      null,
        null,      null,       null,      null,      null,
    },
};

const testing = std.testing;

test "Tempo schedules match upstream activation timestamps and stay monotonic" {
    try testing.expectEqual(@as(u64, 4_217), TempoChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 42_431), TempoChain.moderato.chainId());
    try testing.expectEqual(TempoChain.moderato, TempoChain.fromChainId(42_431).?);
    try testing.expect(TempoChain.fromChainId(1) == null);
    try testing.expectEqual(@typeInfo(TempoSpecId).@"enum".field_names.len, TempoSpecId.ALL.len);

    for ([_]TempoChain{ .mainnet, .moderato }) |chain| {
        const sched = chain.schedule();
        var last: u64 = 0;
        for (TempoSpecId.ALL, 0..) |spec, idx| {
            try testing.expectEqual(idx, @as(usize, @backingInt(spec)));
            const ts = sched.activationTimestamp(spec) orelse continue;
            try testing.expect(ts >= last);
            last = ts;
        }
        try testing.expect(sched.activationTimestamp(.T15) == null);
    }
    try testing.expectEqual(TempoSpecId.T0, MAINNET.specAt(0));
    try testing.expectEqual(TempoSpecId.T0, MAINNET.specAt(1_770_908_399));
    try testing.expectEqual(TempoSpecId.T1A, MAINNET.specAt(1_770_908_400));
    try testing.expectEqual(TempoSpecId.T13, MAINNET.specAt(1_796_741_999));
    try testing.expectEqual(TempoSpecId.T14, MAINNET.specAt(std.math.maxInt(u64)));
    try testing.expectEqual(TempoSpecId.GENESIS, MODERATO.specAt(1_770_303_599));
    try testing.expectEqual(TempoSpecId.T1, MODERATO.specAt(1_770_303_600));
    try testing.expectEqual(@as(?u64, 12_286_033), MAINNET.activationBlock(.T2));
    try testing.expect(MAINNET.activationBlock(.T3) == null);
}

test "Tempo per-fork gas limits, nonce gas and expiring nonce parameters" {
    try testing.expectEqual(@as(u64, 16_777_216), TempoSpecId.T0.txGasLimitCap());
    try testing.expectEqual(@as(u64, 16_777_216), TempoSpecId.T1.txGasLimitCap());
    try testing.expectEqual(@as(u64, 30_000_000), TempoSpecId.T1A.txGasLimitCap());
    try testing.expectEqual(@as(u64, 50_000_000), TempoSpecId.T0.sharedGasLimit(BLOCK_GAS_LIMIT));
    try testing.expectEqual(@as(u64, 225_000_000), TempoSpecId.T0.generalGasLimit(BLOCK_GAS_LIMIT));
    try testing.expectEqual(@as(u64, 30_000_000), TempoSpecId.T1.generalGasLimit(BLOCK_GAS_LIMIT));
    try testing.expectEqual(@as(u64, 0), TempoSpecId.T4.sharedGasLimit(BLOCK_GAS_LIMIT));
    try testing.expectEqual(@as(u64, 5_000), TempoSpecId.T1.gasExistingNonceKey());
    try testing.expectEqual(@as(u64, 5_200), TempoSpecId.T2.gasExistingNonceKey());
    try testing.expectEqual(@as(u64, 22_100), TempoSpecId.T1C.gasNewNonceKey());
    try testing.expectEqual(@as(u64, 22_300), TempoSpecId.T2.gasNewNonceKey());
    try testing.expectEqual(@as(u32, 300_000), TempoSpecId.T10.expiringNonceSetCapacity());
    try testing.expectEqual(@as(u32, 3_000_000), TempoSpecId.T11.expiringNonceSetCapacity());
    try testing.expectEqual(@as(u64, 30), TempoSpecId.T10.expiringNonceMaxExpirySecs());
    try testing.expectEqual(@as(u64, 300), TempoSpecId.T11.expiringNonceMaxExpirySecs());
    try testing.expectEqual(@as(u64, 6), TempoSpecId.T10.precompileInputWordCost());
    try testing.expectEqual(@as(u64, 30), TempoSpecId.T11.precompileInputWordCost());
    try testing.expectEqual(Hardfork.PRAGUE, TempoSpecId.T1B.precompileHardfork());
    try testing.expectEqual(Hardfork.OSAKA, TempoSpecId.T1C.precompileHardfork());
    try testing.expectEqual(Hardfork.OSAKA, TempoSpecId.T0.toEthHardfork());
    try testing.expect(TempoSpecId.T0.isExecutable());
    try testing.expect(!TempoSpecId.T1.isExecutable());
    try testing.expect(TempoSpecId.T2.isBefore(.T3));
    try testing.expectEqualStrings("t1c", TempoSpecId.T1C.slug());
}
