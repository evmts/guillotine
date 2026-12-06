//! OP Mainnet (`10`) and OP Sepolia (`11155420`) hardfork schedules.
//!
//! Source: ethereum-optimism/superchain-registry @ 864c1508 (2026-12-04),
//! `superchain/configs/mainnet/op.toml` and `superchain/configs/sepolia/op.toml`.
//!
//! OP Mainnet's Bedrock transition is L2 block 105,235,063 (`l2_time` 1,686,068,903).
//! Regolith was active from that block, so `BEDROCK` is never the running spec.
//! Delta (span batches) and the Sepolia Pectra blob schedule change derivation
//! only; they are recorded here and do not change the EVM spec.
//!
//! Karst and Lagoon are scheduled in the registry and are not modeled:
//! `specAt` returns `error.UnmodeledOpUpgrade` from the Karst timestamp on
//! instead of running those blocks under Jovian rules.

const std = @import("std");
const primitives = @import("voltaire");

pub const Hardfork = primitives.Hardfork;

/// OP Stack execution spec, Bedrock through Jovian. Discriminants equal op-revm
/// `OpSpecId` and `src/layer2/optimism/spec.zig` (`BEDROCK = 100`, then sequential).
pub const OpFork = enum(u8) {
    BEDROCK = 100,
    REGOLITH = 101,
    CANYON = 102,
    ECOTONE = 103,
    FJORD = 104,
    GRANITE = 105,
    HOLOCENE = 106,
    ISTHMUS = 107,
    JOVIAN = 108,

    /// Latest spec this module models.
    pub const LATEST = OpFork.JOVIAN;

    pub const ALL = [_]OpFork{
        .BEDROCK, .REGOLITH, .CANYON,  .ECOTONE, .FJORD,
        .GRANITE, .HOLOCENE, .ISTHMUS, .JOVIAN,
    };

    pub fn toInt(self: OpFork) u8 {
        return @backingInt(self);
    }

    pub fn isAtLeast(self: OpFork, target: OpFork) bool {
        return @backingInt(self) >= @backingInt(target);
    }

    pub fn isBefore(self: OpFork, target: OpFork) bool {
        return @backingInt(self) < @backingInt(target);
    }

    /// Underlying Ethereum hardfork (op-revm `OpSpecId::into_eth_spec`).
    pub fn ethHardfork(self: OpFork) Hardfork {
        return switch (self) {
            .BEDROCK, .REGOLITH => .MERGE,
            .CANYON => .SHANGHAI,
            .ECOTONE, .FJORD, .GRANITE, .HOLOCENE => .CANCUN,
            .ISTHMUS, .JOVIAN => .PRAGUE,
        };
    }

    pub fn name(self: OpFork) []const u8 {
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
        };
    }
};

pub const ScheduleError = error{
    /// Timestamp precedes the Bedrock transition block.
    BeforeGenesis,
    /// Timestamp is at or after an upgrade this module does not model (Karst, Lagoon).
    UnmodeledOpUpgrade,
};

/// L2 block time of both chains, in seconds (`block_time = 2`).
pub const BLOCK_TIME_SECONDS: u64 = 2;

/// Activation timestamps (seconds) for one chain.
pub const Schedule = struct {
    /// Timestamp of the first Bedrock block (`genesis.l2_time`).
    genesis_time: u64,
    /// Number of the first Bedrock block (`genesis.l2.number`).
    genesis_block: u64,
    regolith: u64,
    canyon: u64,
    /// Span batches. Derivation only.
    delta: u64,
    ecotone: u64,
    fjord: u64,
    granite: u64,
    holocene: u64,
    /// Sepolia only: L1 Prague blob schedule for the L1 blob base fee. Derivation only.
    pectra_blob_schedule: ?u64,
    isthmus: u64,
    jovian: u64,
    /// Scheduled and not modeled.
    karst: ?u64,
    /// Scheduled and not modeled.
    lagoon: ?u64,

    /// First scheduled upgrade this module does not model.
    pub fn firstUnmodeled(self: Schedule) ?u64 {
        return self.karst orelse self.lagoon;
    }

    /// Spec active at `timestamp`.
    pub fn specAt(self: Schedule, timestamp: u64) ScheduleError!OpFork {
        if (timestamp < self.genesis_time) return error.BeforeGenesis;
        if (self.firstUnmodeled()) |unmodeled| {
            if (timestamp >= unmodeled) return error.UnmodeledOpUpgrade;
        }
        if (timestamp >= self.jovian) return .JOVIAN;
        if (timestamp >= self.isthmus) return .ISTHMUS;
        if (timestamp >= self.holocene) return .HOLOCENE;
        if (timestamp >= self.granite) return .GRANITE;
        if (timestamp >= self.fjord) return .FJORD;
        if (timestamp >= self.ecotone) return .ECOTONE;
        if (timestamp >= self.canyon) return .CANYON;
        if (timestamp >= self.regolith) return .REGOLITH;
        return .BEDROCK;
    }

    /// Activation timestamp of `fork`.
    pub fn activation(self: Schedule, fork: OpFork) u64 {
        return switch (fork) {
            .BEDROCK => self.genesis_time,
            .REGOLITH => self.regolith,
            .CANYON => self.canyon,
            .ECOTONE => self.ecotone,
            .FJORD => self.fjord,
            .GRANITE => self.granite,
            .HOLOCENE => self.holocene,
            .ISTHMUS => self.isthmus,
            .JOVIAN => self.jovian,
        };
    }

    pub fn isActive(self: Schedule, fork: OpFork, timestamp: u64) bool {
        return timestamp >= self.activation(fork);
    }

    /// Number of the block with `timestamp`. Blocks are `BLOCK_TIME_SECONDS` apart
    /// from the Bedrock block on; a timestamp between two blocks maps to the earlier.
    pub fn blockNumberAt(self: Schedule, timestamp: u64) ScheduleError!u64 {
        if (timestamp < self.genesis_time) return error.BeforeGenesis;
        return self.genesis_block +| (timestamp - self.genesis_time) / BLOCK_TIME_SECONDS;
    }
};

/// OP Mainnet (chain ID 10).
pub const MAINNET = Schedule{
    .genesis_time = 1_686_068_903, // Tue 6 Jun 2023 16:28:23 UTC
    .genesis_block = 105_235_063,
    .regolith = 1_686_068_903,
    .canyon = 1_704_992_401, // Thu 11 Jan 2024 17:00:01 UTC
    .delta = 1_708_560_000, // Thu 22 Feb 2024 00:00:00 UTC
    .ecotone = 1_710_374_401, // Thu 14 Mar 2024 00:00:01 UTC
    .fjord = 1_720_627_201, // Wed 10 Jul 2024 16:00:01 UTC
    .granite = 1_726_070_401, // Wed 11 Sep 2024 16:00:01 UTC
    .holocene = 1_736_445_601, // Thu 9 Jan 2025 18:00:01 UTC
    .pectra_blob_schedule = null,
    .isthmus = 1_746_806_401, // Fri 9 May 2025 16:00:01 UTC
    .jovian = 1_764_691_201, // Tue 2 Dec 2025 16:00:01 UTC
    .karst = 1_783_526_401, // Wed 8 Jul 2026 16:00:01 UTC
    .lagoon = 1_799_683_201, // Mon 11 Jan 2027 16:00:01 UTC
};

/// OP Sepolia (chain ID 11155420).
pub const SEPOLIA = Schedule{
    .genesis_time = 1_691_802_540, // Sat 12 Aug 2023 01:09:00 UTC
    .genesis_block = 0,
    .regolith = 1_691_802_540,
    .canyon = 1_699_981_200, // Tue 14 Nov 2023 17:00:00 UTC
    .delta = 1_703_203_200, // Fri 22 Dec 2023 00:00:00 UTC
    .ecotone = 1_708_534_800, // Wed 21 Feb 2024 17:00:00 UTC
    .fjord = 1_716_998_400, // Wed 29 May 2024 16:00:00 UTC
    .granite = 1_723_478_400, // Mon 12 Aug 2024 16:00:00 UTC
    .holocene = 1_732_633_200, // Tue 26 Nov 2024 15:00:00 UTC
    .pectra_blob_schedule = 1_742_486_400, // Thu 20 Mar 2025 16:00:00 UTC
    .isthmus = 1_744_905_600, // Thu 17 Apr 2025 16:00:00 UTC
    .jovian = 1_763_568_001, // Wed 19 Nov 2025 16:00:01 UTC
    .karst = 1_781_712_001, // Wed 17 Jun 2026 16:00:01 UTC
    .lagoon = 1_796_918_401, // Thu 10 Dec 2026 16:00:01 UTC
};

/// The two networks this package covers.
pub const OpChain = enum {
    mainnet,
    sepolia,

    pub const ALL = [_]OpChain{ .mainnet, .sepolia };

    pub fn chainId(self: OpChain) u64 {
        return switch (self) {
            .mainnet => 10,
            .sepolia => 11_155_420,
        };
    }

    pub fn fromChainId(id: u64) ?OpChain {
        return switch (id) {
            10 => .mainnet,
            11_155_420 => .sepolia,
            else => null,
        };
    }

    pub fn schedule(self: OpChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .sepolia => SEPOLIA,
        };
    }

    pub fn name(self: OpChain) []const u8 {
        return switch (self) {
            .mainnet => "op-mainnet",
            .sepolia => "op-sepolia",
        };
    }
};

const testing = std.testing;

test "OpFork discriminants match op-revm OpSpecId and are strictly increasing" {
    try testing.expectEqual(@as(u8, 100), OpFork.BEDROCK.toInt());
    try testing.expectEqual(@as(u8, 108), OpFork.JOVIAN.toInt());
    try testing.expectEqual(@typeInfo(OpFork).@"enum".field_names.len, OpFork.ALL.len);
    for (OpFork.ALL[0 .. OpFork.ALL.len - 1], OpFork.ALL[1..]) |prev, next| {
        try testing.expectEqual(prev.toInt() + 1, next.toInt());
        try testing.expect(prev.isBefore(next));
        try testing.expect(next.isAtLeast(prev));
    }
    try testing.expectEqualStrings("jovian", OpFork.LATEST.name());
}

test "OpFork maps to the Ethereum hardfork of op-revm into_eth_spec" {
    try testing.expectEqual(Hardfork.MERGE, OpFork.BEDROCK.ethHardfork());
    try testing.expectEqual(Hardfork.MERGE, OpFork.REGOLITH.ethHardfork());
    try testing.expectEqual(Hardfork.SHANGHAI, OpFork.CANYON.ethHardfork());
    try testing.expectEqual(Hardfork.CANCUN, OpFork.ECOTONE.ethHardfork());
    try testing.expectEqual(Hardfork.CANCUN, OpFork.HOLOCENE.ethHardfork());
    try testing.expectEqual(Hardfork.PRAGUE, OpFork.ISTHMUS.ethHardfork());
    try testing.expectEqual(Hardfork.PRAGUE, OpFork.JOVIAN.ethHardfork());
}

test "OP Mainnet spec at every activation boundary" {
    const s = MAINNET;
    try testing.expectError(error.BeforeGenesis, s.specAt(s.genesis_time - 1));
    try testing.expectEqual(OpFork.REGOLITH, try s.specAt(s.genesis_time));
    try testing.expectEqual(OpFork.REGOLITH, try s.specAt(s.canyon - 1));
    try testing.expectEqual(OpFork.CANYON, try s.specAt(s.canyon));
    try testing.expectEqual(OpFork.CANYON, try s.specAt(s.delta));
    try testing.expectEqual(OpFork.ECOTONE, try s.specAt(s.ecotone));
    try testing.expectEqual(OpFork.FJORD, try s.specAt(s.fjord));
    try testing.expectEqual(OpFork.GRANITE, try s.specAt(s.granite));
    try testing.expectEqual(OpFork.HOLOCENE, try s.specAt(s.holocene));
    try testing.expectEqual(OpFork.ISTHMUS, try s.specAt(s.isthmus));
    try testing.expectEqual(OpFork.ISTHMUS, try s.specAt(s.jovian - 1));
    try testing.expectEqual(OpFork.JOVIAN, try s.specAt(s.jovian));
    try testing.expectEqual(OpFork.JOVIAN, try s.specAt(s.karst.? - 1));
    try testing.expectError(error.UnmodeledOpUpgrade, s.specAt(s.karst.?));
    try testing.expectError(error.UnmodeledOpUpgrade, s.specAt(s.lagoon.?));
    try testing.expectError(error.UnmodeledOpUpgrade, s.specAt(std.math.maxInt(u64)));
}

test "OP Sepolia spec at every activation boundary" {
    const s = SEPOLIA;
    try testing.expectError(error.BeforeGenesis, s.specAt(0));
    try testing.expectEqual(OpFork.REGOLITH, try s.specAt(s.genesis_time));
    try testing.expectEqual(OpFork.CANYON, try s.specAt(s.canyon));
    try testing.expectEqual(OpFork.ECOTONE, try s.specAt(s.ecotone));
    try testing.expectEqual(OpFork.FJORD, try s.specAt(s.fjord));
    try testing.expectEqual(OpFork.GRANITE, try s.specAt(s.granite));
    try testing.expectEqual(OpFork.HOLOCENE, try s.specAt(s.holocene));
    try testing.expectEqual(OpFork.HOLOCENE, try s.specAt(s.pectra_blob_schedule.?));
    try testing.expectEqual(OpFork.ISTHMUS, try s.specAt(s.isthmus));
    try testing.expectEqual(OpFork.JOVIAN, try s.specAt(s.jovian));
    try testing.expectError(error.UnmodeledOpUpgrade, s.specAt(s.karst.?));
}

test "schedules are strictly increasing and activation agrees with specAt" {
    for (OpChain.ALL) |chain| {
        const s = chain.schedule();
        try testing.expectEqual(s.genesis_time, s.regolith);
        try testing.expect(s.regolith < s.canyon);
        try testing.expect(s.canyon < s.delta);
        try testing.expect(s.delta < s.ecotone);
        try testing.expect(s.ecotone < s.fjord);
        try testing.expect(s.fjord < s.granite);
        try testing.expect(s.granite < s.holocene);
        try testing.expect(s.holocene < s.isthmus);
        try testing.expect(s.isthmus < s.jovian);
        try testing.expect(s.jovian < s.karst.?);
        try testing.expect(s.karst.? < s.lagoon.?);
        try testing.expectEqual(s.karst, s.firstUnmodeled());
        for (OpFork.ALL[1..]) |fork| {
            try testing.expectEqual(fork, try s.specAt(s.activation(fork)));
            try testing.expect(s.isActive(fork, s.activation(fork)));
            try testing.expect(!s.isActive(fork, s.activation(fork) - 1));
        }
    }
}

test "OpChain resolves chain IDs and fails closed on other chains" {
    try testing.expectEqual(OpChain.mainnet, OpChain.fromChainId(10).?);
    try testing.expectEqual(OpChain.sepolia, OpChain.fromChainId(11_155_420).?);
    try testing.expect(OpChain.fromChainId(8_453) == null);
    for (OpChain.ALL) |chain| try testing.expectEqual(chain, OpChain.fromChainId(chain.chainId()).?);
    try testing.expectEqualStrings("op-sepolia", OpChain.sepolia.name());
}

test "blockNumberAt reproduces OP Mainnet block 147200612 at timestamp 1770000001" {
    // Header fetched from https://mainnet.optimism.io: number 0x8c61a64, timestamp 0x69800e81.
    try testing.expectEqual(@as(u64, 147_200_612), try MAINNET.blockNumberAt(1_770_000_001));
    try testing.expectEqual(@as(u64, 147_200_612), try MAINNET.blockNumberAt(1_770_000_002));
    try testing.expectEqual(@as(u64, 105_235_063), try MAINNET.blockNumberAt(MAINNET.genesis_time));
    try testing.expectEqual(@as(u64, 0), try SEPOLIA.blockNumberAt(SEPOLIA.genesis_time));
    try testing.expectError(error.BeforeGenesis, MAINNET.blockNumberAt(0));
}
