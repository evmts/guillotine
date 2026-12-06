//! Plasma network identifiers and execution hardfork schedule.
//!
//! Source: `PlasmaLaboratories/node-templates` `config/{mainnet,testnet}/genesis.json`
//! and `non-validator.toml`. Plasma runs stock `paradigmxyz/reth`: every fork
//! through Prague activates at block 0 / time 0 on both networks, and the genesis
//! files carry no `osakaTime`.

const std = @import("std");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;

/// Canonical Plasma networks.
pub const PlasmaChain = enum {
    mainnet,
    testnet,

    pub const ALL = [_]PlasmaChain{ .mainnet, .testnet };

    pub fn chainId(self: PlasmaChain) u64 {
        return switch (self) {
            .mainnet => 9_745,
            .testnet => 9_746,
        };
    }

    pub fn name(self: PlasmaChain) []const u8 {
        return switch (self) {
            .mainnet => "plasma",
            .testnet => "plasma-testnet",
        };
    }

    pub fn schedule(self: PlasmaChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .testnet => TESTNET,
        };
    }

    pub fn fromChainId(chain_id: u64) ?PlasmaChain {
        return switch (chain_id) {
            9_745 => .mainnet,
            9_746 => .testnet,
            else => null,
        };
    }
};

/// Plasma execution hardfork identifiers in activation order.
pub const PlasmaSpecId = enum(u8) {
    /// Genesis rules: Prague (EIP-7702, EIP-2537, EIP-7623, EIP-2935) with a zero blob schedule.
    PRAGUE = 0,

    /// Latest mainnet-active Plasma spec.
    pub const DEFAULT = PlasmaSpecId.PRAGUE;

    pub const ALL = [_]PlasmaSpecId{.PRAGUE};

    pub fn isAtLeast(self: PlasmaSpecId, target: PlasmaSpecId) bool {
        return @backingInt(self) >= @backingInt(target);
    }

    /// Underlying Ethereum execution hardfork for this Plasma spec.
    pub fn toEthHardfork(self: PlasmaSpecId) Hardfork {
        return switch (self) {
            .PRAGUE => .PRAGUE,
        };
    }

    /// Maximum deployed runtime bytecode size in bytes (EIP-170, unchanged).
    pub fn maxCodeSize(_: PlasmaSpecId) u32 {
        return 24_576;
    }

    /// Maximum initcode size in bytes (EIP-3860, unchanged).
    pub fn maxInitCodeSize(_: PlasmaSpecId) u32 {
        return 49_152;
    }

    /// Per-transaction gas cap. Prague has none (EIP-7825 is Osaka).
    pub fn txGasLimitCap(_: PlasmaSpecId) ?u64 {
        return null;
    }
};

/// Live block gas limit on both networks (`0x2255100`). The testnet genesis
/// header started at 25,000,000 and validators raised it to this value.
pub const BLOCK_GAS_LIMIT: u64 = 36_000_000;
/// PlasmaBFT target block time in milliseconds.
pub const BLOCK_TIME_MS: u64 = 1_000;

/// Activation points of one Plasma network.
pub const Schedule = struct {
    /// Block at which Prague rules start. Zero: active from genesis.
    prague_block: u64,
    /// Unix time at which Prague rules start. Zero: active from genesis.
    prague_time: u64,
    /// Unix timestamp of block 1 (the genesis header timestamp is 0).
    first_block_time: u64,
    /// Block gas limit in the genesis header.
    genesis_gas_limit: u64,
    /// PlasmaBFT "Aquila" consensus upgrade height. It changes no EVM rule.
    aquila_block: ?u64,

    /// Execution spec active at `block_number` and `timestamp`, or null before Prague.
    pub fn specAt(self: Schedule, block_number: u64, timestamp: u64) ?PlasmaSpecId {
        if (block_number < self.prague_block or timestamp < self.prague_time) return null;
        return .PRAGUE;
    }
};

pub const MAINNET = Schedule{
    .prague_block = 0,
    .prague_time = 0,
    .first_block_time = 1_756_928_217,
    .genesis_gas_limit = 36_000_000,
    .aquila_block = 33_300_000,
};

pub const TESTNET = Schedule{
    .prague_block = 0,
    .prague_time = 0,
    .first_block_time = 1_755_798_017,
    .genesis_gas_limit = 25_000_000,
    .aquila_block = null,
};

const testing = std.testing;

test "Plasma chain ids, names, and round trip" {
    try testing.expectEqual(@as(u64, 9_745), PlasmaChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 9_746), PlasmaChain.testnet.chainId());
    for (PlasmaChain.ALL) |chain| {
        try testing.expectEqual(chain, PlasmaChain.fromChainId(chain.chainId()).?);
    }
    try testing.expect(PlasmaChain.fromChainId(9_747) == null);
    try testing.expectEqualStrings("plasma", PlasmaChain.mainnet.name());
    try testing.expectEqualStrings("plasma-testnet", PlasmaChain.testnet.name());
}

test "Plasma runs Prague from genesis with no per-transaction gas cap" {
    for (PlasmaChain.ALL) |chain| {
        const sched = chain.schedule();
        try testing.expectEqual(PlasmaSpecId.PRAGUE, sched.specAt(0, 0).?);
        try testing.expectEqual(PlasmaSpecId.PRAGUE, sched.specAt(50_000_000, 1_900_000_000).?);
    }
    try testing.expectEqual(Hardfork.PRAGUE, PlasmaSpecId.DEFAULT.toEthHardfork());
    try testing.expect(PlasmaSpecId.DEFAULT.txGasLimitCap() == null);
    try testing.expectEqual(@as(u32, 24_576), PlasmaSpecId.DEFAULT.maxCodeSize());
    try testing.expectEqual(@as(u32, 49_152), PlasmaSpecId.DEFAULT.maxInitCodeSize());
    try testing.expectEqual(@as(u64, 33_300_000), MAINNET.aquila_block.?);
    try testing.expect(TESTNET.aquila_block == null);
    try testing.expectEqual(BLOCK_GAS_LIMIT, MAINNET.genesis_gas_limit);
}
