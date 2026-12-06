//! World Chain networks and their OP Stack Superchain hardfork timestamp schedules.
//!
//! Source: `ethereum-optimism/superchain-registry`
//! `superchain/configs/mainnet/worldchain.toml` and `superchain/configs/sepolia/worldchain.toml`,
//! cross-checked against `worldcoin/world-chain` `crates/chainspec/src/spec.rs`
//! (`JOVIAN_UPGRADE_TIMESTAMP_*`, `KARST_UPGRADE_TIMESTAMP_*`).
//!
//! Canyon, Delta and Ecotone have activation time 0, so both networks start on
//! Ecotone at genesis. Karst (Osaka execution) is scheduled but not modeled by
//! `OpSpecId`; `Schedule.specAt` fails closed from the Karst timestamp onward.

const std = @import("std");
const op_spec = @import("../../layer2/optimism/spec.zig");

pub const OpSpecId = op_spec.OpSpecId;

/// Target block time of both networks in seconds (`block_time = 2`).
pub const BLOCK_TIME_SECONDS: u64 = 2;

pub const ScheduleError = error{
    /// The timestamp precedes the network's L2 genesis block.
    BeforeGenesis,
    /// The timestamp is at or after Karst, which `OpSpecId` does not model.
    UnmodeledKarstUpgrade,
};

/// OP Stack specs World Chain has run, in activation order.
pub const SUPPORTED_SPECS = [_]OpSpecId{ .ECOTONE, .FJORD, .GRANITE, .HOLOCENE, .ISTHMUS, .JOVIAN };

/// True when World Chain has produced blocks under `spec` and this module models it.
pub fn isSupported(spec: OpSpecId) bool {
    for (SUPPORTED_SPECS) |supported| {
        if (supported == spec) return true;
    }
    return false;
}

/// Canonical World Chain networks.
pub const WorldChain = enum {
    mainnet,
    sepolia,

    pub fn chainId(self: WorldChain) u64 {
        return switch (self) {
            .mainnet => 480,
            .sepolia => 4_801,
        };
    }

    pub fn l1ChainId(self: WorldChain) u64 {
        return switch (self) {
            .mainnet => 1,
            .sepolia => 11_155_111,
        };
    }

    pub fn name(self: WorldChain) []const u8 {
        return switch (self) {
            .mainnet => "worldchain",
            .sepolia => "worldchain-sepolia",
        };
    }

    pub fn schedule(self: WorldChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .sepolia => SEPOLIA,
        };
    }

    pub fn fromChainId(chain_id: u64) ?WorldChain {
        return switch (chain_id) {
            480 => .mainnet,
            4_801 => .sepolia,
            else => null,
        };
    }
};

/// Activation timestamps (Unix seconds) of one World Chain network.
pub const Schedule = struct {
    /// `genesis.l2_time`: timestamp of L2 block 0 (Ecotone from genesis).
    genesis_time: u64,
    fjord: u64,
    granite: u64,
    holocene: u64,
    isthmus: u64,
    jovian: u64,
    /// Scheduled Karst activation. Blocks from here on are not modeled.
    karst: u64,

    /// Timestamp at which `spec` activates, or null for a spec outside `SUPPORTED_SPECS`.
    pub fn activation(self: Schedule, spec: OpSpecId) ?u64 {
        return switch (spec) {
            .ECOTONE => self.genesis_time,
            .FJORD => self.fjord,
            .GRANITE => self.granite,
            .HOLOCENE => self.holocene,
            .ISTHMUS => self.isthmus,
            .JOVIAN => self.jovian,
            else => null,
        };
    }

    /// OP Stack spec of the block with `timestamp`.
    pub fn specAt(self: Schedule, timestamp: u64) ScheduleError!OpSpecId {
        if (timestamp < self.genesis_time) return error.BeforeGenesis;
        if (timestamp >= self.karst) return error.UnmodeledKarstUpgrade;
        if (timestamp >= self.jovian) return .JOVIAN;
        if (timestamp >= self.isthmus) return .ISTHMUS;
        if (timestamp >= self.holocene) return .HOLOCENE;
        if (timestamp >= self.granite) return .GRANITE;
        if (timestamp >= self.fjord) return .FJORD;
        return .ECOTONE;
    }

    /// Timestamp of L2 block `number` at the fixed two-second block time.
    pub fn blockTimestamp(self: Schedule, number: u64) error{TimestampOverflow}!u64 {
        const elapsed = std.math.mul(u64, number, BLOCK_TIME_SECONDS) catch return error.TimestampOverflow;
        return std.math.add(u64, self.genesis_time, elapsed) catch error.TimestampOverflow;
    }

    /// Number of the L2 block with `timestamp`, or null when no block has it.
    pub fn blockNumberAt(self: Schedule, timestamp: u64) ?u64 {
        if (timestamp < self.genesis_time) return null;
        const elapsed = timestamp - self.genesis_time;
        if (elapsed % BLOCK_TIME_SECONDS != 0) return null;
        return elapsed / BLOCK_TIME_SECONDS;
    }
};

/// World Chain Mainnet (`480`) schedule.
pub const MAINNET = Schedule{
    .genesis_time = 1_719_335_639,
    .fjord = 1_721_826_000,
    .granite = 1_727_780_400,
    .holocene = 1_738_238_400,
    .isthmus = 1_764_072_000,
    .jovian = 1_777_593_600,
    .karst = 1_789_992_000,
};

/// World Chain Sepolia (`4801`) schedule.
pub const SEPOLIA = Schedule{
    .genesis_time = 1_720_547_424,
    .fjord = 1_721_739_600,
    .granite = 1_726_570_800,
    .holocene = 1_737_633_600,
    .isthmus = 1_761_825_600,
    .jovian = 1_777_161_600,
    .karst = 1_788_868_800,
};

const testing = std.testing;

test "World Chain networks carry the registry chain IDs and names" {
    try testing.expectEqual(@as(u64, 480), WorldChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 4_801), WorldChain.sepolia.chainId());
    try testing.expectEqual(@as(u64, 1), WorldChain.mainnet.l1ChainId());
    try testing.expectEqual(@as(u64, 11_155_111), WorldChain.sepolia.l1ChainId());
    try testing.expectEqualStrings("worldchain", WorldChain.mainnet.name());
    try testing.expectEqualStrings("worldchain-sepolia", WorldChain.sepolia.name());
    try testing.expectEqual(WorldChain.mainnet, WorldChain.fromChainId(480).?);
    try testing.expectEqual(WorldChain.sepolia, WorldChain.fromChainId(4_801).?);
    try testing.expect(WorldChain.fromChainId(10) == null);
}

test "World Chain Mainnet schedule matches the superchain registry" {
    const s = WorldChain.mainnet.schedule();
    try testing.expectError(error.BeforeGenesis, s.specAt(s.genesis_time - 1));
    try testing.expectEqual(OpSpecId.ECOTONE, try s.specAt(1_719_335_639));
    try testing.expectEqual(OpSpecId.ECOTONE, try s.specAt(1_721_825_999));
    try testing.expectEqual(OpSpecId.FJORD, try s.specAt(1_721_826_000));
    try testing.expectEqual(OpSpecId.GRANITE, try s.specAt(1_727_780_400));
    try testing.expectEqual(OpSpecId.HOLOCENE, try s.specAt(1_738_238_400));
    try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(1_764_072_000));
    try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(1_777_593_599));
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(1_777_593_600));
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(1_789_991_999));
    try testing.expectError(error.UnmodeledKarstUpgrade, s.specAt(1_789_992_000));
}

test "World Chain Sepolia schedule matches the superchain registry" {
    const s = WorldChain.sepolia.schedule();
    try testing.expectError(error.BeforeGenesis, s.specAt(0));
    try testing.expectEqual(OpSpecId.ECOTONE, try s.specAt(1_720_547_424));
    try testing.expectEqual(OpSpecId.FJORD, try s.specAt(1_721_739_600));
    try testing.expectEqual(OpSpecId.GRANITE, try s.specAt(1_726_570_800));
    try testing.expectEqual(OpSpecId.HOLOCENE, try s.specAt(1_737_633_600));
    try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(1_761_825_600));
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(1_777_161_600));
    try testing.expectError(error.UnmodeledKarstUpgrade, s.specAt(1_788_868_800));
}

test "World Chain schedules are strictly increasing and agree with activation()" {
    for ([_]WorldChain{ .mainnet, .sepolia }) |chain| {
        const s = chain.schedule();
        var previous: u64 = 0;
        for (SUPPORTED_SPECS) |spec| {
            const at = s.activation(spec).?;
            try testing.expect(at > previous);
            try testing.expectEqual(spec, try s.specAt(at));
            try testing.expect(isSupported(spec));
            previous = at;
        }
        try testing.expect(s.karst > previous);
        try testing.expect(s.activation(.BEDROCK) == null);
        try testing.expect(s.activation(.AZUL) == null);
    }
    try testing.expect(!isSupported(.CANYON));
    try testing.expect(!isSupported(.DENIM));
}

test "World Chain produces one block every two seconds" {
    const s = MAINNET;
    try testing.expectEqual(s.genesis_time, try s.blockTimestamp(0));
    try testing.expectEqual(s.genesis_time + 2_000, try s.blockTimestamp(1_000));
    try testing.expectEqual(@as(?u64, 1_000), s.blockNumberAt(s.genesis_time + 2_000));
    try testing.expect(s.blockNumberAt(s.genesis_time + 1) == null);
    try testing.expect(s.blockNumberAt(s.genesis_time - 2) == null);
    try testing.expectError(error.TimestampOverflow, s.blockTimestamp(std.math.maxInt(u64)));
    // The genesis timestamp is odd, so an even fork timestamp falls between two blocks
    // and the first block of the fork is one second later.
    try testing.expect(s.blockNumberAt(s.jovian) == null);
    try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(s.jovian + 1));
}
