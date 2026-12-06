//! Ink (Kraken OP Stack Superchain L2) networks and hardfork activation timestamps.
//!
//! Source: `ethereum-optimism/superchain-registry` at commit `864c1508a49c`,
//! `superchain/configs/mainnet/ink.toml` and `superchain/configs/sepolia/ink.toml`.
//! Both networks produce one block per second from genesis (`block_time = 1`).
//!
//! Both networks start at Granite: every fork through Granite activates at or
//! before the L2 genesis timestamp. Karst and Lagoon are scheduled in the
//! registry and are not modeled by `src/layer2/optimism/`, so `specAt` returns
//! `error.UnmodeledInkUpgrade` from the Karst timestamp on instead of running
//! Jovian rules on a block that no longer follows them.

const std = @import("std");
const optimism_spec = @import("../../layer2/optimism/spec.zig");

pub const OpSpecId = optimism_spec.OpSpecId;

/// Seconds between consecutive Ink blocks on both networks.
pub const BLOCK_TIME_SECONDS: u64 = 1;
/// Sequencing window in L1 blocks (`seq_window_size`).
pub const SEQ_WINDOW_SIZE: u64 = 3_600;
/// Maximum seconds an L2 timestamp may lead its L1 origin (`max_sequencer_drift`).
pub const MAX_SEQUENCER_DRIFT: u64 = 600;

pub const ScheduleError = error{
    /// The timestamp is earlier than the L2 genesis block.
    BeforeGenesis,
    /// The timestamp is at or after a scheduled upgrade this module does not model.
    UnmodeledInkUpgrade,
};

/// Canonical Ink networks.
pub const InkChain = enum {
    mainnet,
    sepolia,

    pub fn chainId(self: InkChain) u64 {
        return switch (self) {
            .mainnet => 57_073,
            .sepolia => 763_373,
        };
    }

    pub fn l1ChainId(self: InkChain) u64 {
        return switch (self) {
            .mainnet => 1,
            .sepolia => 11_155_111,
        };
    }

    pub fn name(self: InkChain) []const u8 {
        return switch (self) {
            .mainnet => "ink",
            .sepolia => "ink-sepolia",
        };
    }

    pub fn schedule(self: InkChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .sepolia => SEPOLIA,
        };
    }

    pub fn fromChainId(chain_id: u64) ?InkChain {
        return switch (chain_id) {
            57_073 => .mainnet,
            763_373 => .sepolia,
            else => null,
        };
    }
};

/// OP Stack specs an Ink block can run under, in activation order.
pub const SUPPORTED_SPECS = [_]OpSpecId{ .GRANITE, .HOLOCENE, .ISTHMUS, .JOVIAN };

/// True if `spec` is one of `SUPPORTED_SPECS`.
pub fn isSupported(spec: OpSpecId) bool {
    return spec.isAtLeast(.GRANITE) and !spec.isAtLeast(.AZUL);
}

/// Activation timestamps (seconds) for one Ink network.
pub const Schedule = struct {
    /// L2 genesis timestamp (`genesis.l2_time`); block 0.
    genesis_time: u64,
    canyon: u64,
    /// Delta: span batches. Consensus layer only.
    delta: u64,
    ecotone: u64,
    fjord: u64,
    granite: u64,
    holocene: u64,
    /// Sepolia only: L1 Prague blob schedule for the L1 blob base fee.
    pectra_blob_schedule: ?u64,
    isthmus: u64,
    jovian: u64,
    /// Scheduled in the registry; not modeled here.
    karst: u64,
    /// Scheduled in the registry; not modeled here.
    lagoon: u64,

    /// First scheduled upgrade this module does not model.
    pub fn firstUnmodeled(self: Schedule) u64 {
        return @min(self.karst, self.lagoon);
    }

    /// OP Stack spec active at `timestamp`.
    pub fn specAt(self: Schedule, timestamp: u64) ScheduleError!OpSpecId {
        if (timestamp < self.genesis_time) return error.BeforeGenesis;
        if (timestamp >= self.firstUnmodeled()) return error.UnmodeledInkUpgrade;
        if (timestamp >= self.jovian) return .JOVIAN;
        if (timestamp >= self.isthmus) return .ISTHMUS;
        if (timestamp >= self.holocene) return .HOLOCENE;
        return .GRANITE;
    }

    /// First timestamp at which `spec` governs a block, or null when `spec`
    /// never governs one. Granite governs from genesis.
    pub fn activation(self: Schedule, spec: OpSpecId) ?u64 {
        return switch (spec) {
            .GRANITE => self.genesis_time,
            .HOLOCENE => self.holocene,
            .ISTHMUS => self.isthmus,
            .JOVIAN => self.jovian,
            else => null,
        };
    }

    /// Timestamp of block `number` (`genesis_time + number * BLOCK_TIME_SECONDS`).
    pub fn timestampOf(self: Schedule, number: u64) error{TimestampOverflow}!u64 {
        const elapsed = std.math.mul(u64, number, BLOCK_TIME_SECONDS) catch return error.TimestampOverflow;
        return std.math.add(u64, self.genesis_time, elapsed) catch return error.TimestampOverflow;
    }

    /// Number of the block produced at `timestamp`.
    pub fn blockNumberAt(self: Schedule, timestamp: u64) error{BeforeGenesis}!u64 {
        if (timestamp < self.genesis_time) return error.BeforeGenesis;
        return (timestamp - self.genesis_time) / BLOCK_TIME_SECONDS;
    }
};

/// Ink Mainnet (chain ID 57073).
pub const MAINNET = Schedule{
    .genesis_time = 1_733_498_411, // Fri 6 Dec 2024 15:20:11 UTC
    .canyon = 0,
    .delta = 0,
    .ecotone = 0,
    .fjord = 0,
    .granite = 0,
    .holocene = 1_742_396_400, // Wed 19 Mar 2025 15:00:00 UTC
    .pectra_blob_schedule = null,
    .isthmus = 1_746_806_401, // Fri 9 May 2025 16:00:01 UTC
    .jovian = 1_764_691_201, // Tue 2 Dec 2025 16:00:01 UTC
    .karst = 1_783_526_401, // Wed 8 Jul 2026 16:00:01 UTC
    .lagoon = 1_799_683_201, // Mon 11 Jan 2027 16:00:01 UTC
};

/// Ink Sepolia (chain ID 763373).
pub const SEPOLIA = Schedule{
    .genesis_time = 1_729_003_296, // Tue 15 Oct 2024 14:41:36 UTC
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

const testing = std.testing;

test "InkChain ids, names and schedules roundtrip" {
    try testing.expectEqual(@as(u64, 57_073), InkChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 763_373), InkChain.sepolia.chainId());
    try testing.expectEqual(@as(u64, 1), InkChain.mainnet.l1ChainId());
    try testing.expectEqual(@as(u64, 11_155_111), InkChain.sepolia.l1ChainId());
    try testing.expectEqualStrings("ink", InkChain.mainnet.name());
    try testing.expectEqualStrings("ink-sepolia", InkChain.sepolia.name());
    for ([_]InkChain{ .mainnet, .sepolia }) |chain| {
        try testing.expectEqual(chain, InkChain.fromChainId(chain.chainId()).?);
    }
    try testing.expect(InkChain.fromChainId(10) == null);
    try testing.expectEqual(MAINNET.jovian, InkChain.mainnet.schedule().jovian);
    try testing.expectEqual(SEPOLIA.jovian, InkChain.sepolia.schedule().jovian);
}

test "Ink Mainnet specAt follows the superchain-registry timestamps" {
    const s = MAINNET;
    try testing.expectError(error.BeforeGenesis, s.specAt(s.genesis_time - 1));
    try testing.expectEqual(OpSpecId.GRANITE, try s.specAt(s.genesis_time));
    try testing.expectEqual(OpSpecId.GRANITE, try s.specAt(1_742_396_399));
    try testing.expectEqual(OpSpecId.HOLOCENE, try s.specAt(1_742_396_400));
    try testing.expectEqual(OpSpecId.HOLOCENE, try s.specAt(1_746_806_400));
    try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(1_746_806_401));
    try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(1_764_691_200));
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(1_764_691_201));
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(1_783_526_400));
    try testing.expectError(error.UnmodeledInkUpgrade, s.specAt(1_783_526_401));
    try testing.expectError(error.UnmodeledInkUpgrade, s.specAt(std.math.maxInt(u64)));
}

test "Ink Sepolia specAt follows the superchain-registry timestamps" {
    const s = SEPOLIA;
    try testing.expectError(error.BeforeGenesis, s.specAt(1_729_003_295));
    try testing.expectEqual(OpSpecId.GRANITE, try s.specAt(1_729_003_296));
    try testing.expectEqual(OpSpecId.HOLOCENE, try s.specAt(1_732_633_200));
    try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(1_744_905_600));
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(1_763_568_001));
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(1_781_712_000));
    try testing.expectError(error.UnmodeledInkUpgrade, s.specAt(1_781_712_001));
}

test "both networks start at Granite and order their forks" {
    for ([_]Schedule{ MAINNET, SEPOLIA }) |s| {
        for ([_]u64{ s.canyon, s.delta, s.ecotone, s.fjord, s.granite }) |at| {
            try testing.expect(at <= s.genesis_time);
        }
        try testing.expect(s.genesis_time < s.holocene);
        try testing.expect(s.holocene < s.isthmus);
        try testing.expect(s.isthmus < s.jovian);
        try testing.expect(s.jovian < s.karst);
        try testing.expect(s.karst < s.lagoon);
        try testing.expectEqual(s.karst, s.firstUnmodeled());
        for (SUPPORTED_SPECS) |spec| {
            try testing.expect(isSupported(spec));
            try testing.expectEqual(spec, try s.specAt(s.activation(spec).?));
        }
        try testing.expect(s.activation(.FJORD) == null);
        try testing.expect(s.activation(.AZUL) == null);
    }
    try testing.expect(!isSupported(.FJORD));
    try testing.expect(!isSupported(.AZUL));
    try testing.expect(MAINNET.pectra_blob_schedule == null);
    try testing.expectEqual(@as(u64, 1_742_486_400), SEPOLIA.pectra_blob_schedule.?);
}

test "one-second blocks map block numbers to timestamps and back" {
    const s = MAINNET;
    try testing.expectEqual(s.genesis_time, try s.timestampOf(0));
    try testing.expectEqual(s.genesis_time + 86_400, try s.timestampOf(86_400));
    try testing.expectEqual(@as(u64, 86_400), try s.blockNumberAt(s.genesis_time + 86_400));
    try testing.expectEqual(@as(u64, 8_897_989), try s.blockNumberAt(s.holocene));
    try testing.expectError(error.BeforeGenesis, s.blockNumberAt(s.genesis_time - 1));
    try testing.expectError(error.TimestampOverflow, s.timestampOf(std.math.maxInt(u64)));
    try testing.expectEqual(@as(u64, 1), BLOCK_TIME_SECONDS);
    try testing.expectEqual(@as(u64, 3_600), SEQ_WINDOW_SIZE);
    try testing.expectEqual(@as(u64, 600), MAX_SEQUENCER_DRIFT);
}
