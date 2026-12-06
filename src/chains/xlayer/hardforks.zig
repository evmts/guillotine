//! X Layer (OKX OP Stack L2) networks, re-genesis anchors, and OP Stack spec schedule.
//!
//! Source: `okx/xlayer-reth` `crates/chainspec/src/{lib,xlayer_mainnet,xlayer_testnet}.rs`
//! and `crates/chainspec/res/genesis/xlayer-{mainnet,testnet}.json` (commit `d50c433d`).
//!
//! X Layer ran Polygon CDK until its OP Stack re-genesis. The chainspec activates
//! Bedrock through Isthmus at timestamp 0, so the first OP Stack block is already
//! Isthmus; Jovian is the only later activation. Blocks below `genesis_block` belong
//! to the legacy chain and are not executable under these rules.

const std = @import("std");
const optimism_spec = @import("../../layer2/optimism/spec.zig");

pub const OpSpecId = optimism_spec.OpSpecId;

/// Target block time of both networks in seconds.
pub const BLOCK_TIME_SECONDS: u64 = 1;

pub const ScheduleError = error{
    /// The timestamp precedes the OP Stack re-genesis (legacy Polygon CDK era).
    PreOpStackTimestamp,
};

/// Canonical X Layer networks.
pub const XLayerChain = enum {
    mainnet,
    testnet,

    pub fn chainId(self: XLayerChain) u64 {
        return switch (self) {
            .mainnet => 196,
            .testnet => 1_952,
        };
    }

    pub fn name(self: XLayerChain) []const u8 {
        return switch (self) {
            .mainnet => "xlayer",
            .testnet => "xlayer-testnet",
        };
    }

    pub fn schedule(self: XLayerChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .testnet => TESTNET,
        };
    }

    pub fn fromChainId(chain_id: u64) ?XLayerChain {
        return switch (chain_id) {
            196 => .mainnet,
            1_952 => .testnet,
            else => null,
        };
    }
};

/// OP Stack specs X Layer has executed: Isthmus from the re-genesis, then Jovian.
pub const SUPPORTED = [_]OpSpecId{ .ISTHMUS, .JOVIAN };

/// Latest X Layer spec (`okx/xlayer-reth` schedules nothing after Jovian).
pub const DEFAULT_SPEC: OpSpecId = .JOVIAN;

pub fn isSupported(spec: OpSpecId) bool {
    return spec == .ISTHMUS or spec == .JOVIAN;
}

/// Re-genesis anchors and timestamp activations of one X Layer network.
pub const Schedule = struct {
    /// Number of the OP Stack genesis block (`legacyXLayerBlock`).
    genesis_block: u64,
    /// Timestamp of the OP Stack genesis block.
    genesis_timestamp: u64,
    /// Hash of the OP Stack genesis block.
    genesis_hash: [32]u8,
    /// State root imported from the legacy chain at the genesis block.
    genesis_state_root: [32]u8,
    /// Gas limit of the genesis header.
    genesis_gas_limit: u64,
    /// Base fee of the genesis header in wei.
    genesis_base_fee: u64,
    /// Jovian activation timestamp.
    jovian_time: u64,

    /// Spec of the block produced at `timestamp`.
    pub fn specAt(self: Schedule, timestamp: u64) ScheduleError!OpSpecId {
        if (timestamp < self.genesis_timestamp) return error.PreOpStackTimestamp;
        if (timestamp >= self.jovian_time) return .JOVIAN;
        return .ISTHMUS;
    }

    /// True for a block of the legacy Polygon CDK chain.
    pub fn isLegacyBlock(self: Schedule, number: u64) bool {
        return number < self.genesis_block;
    }

    /// First timestamp at which `spec` executes on this network, or null when X Layer
    /// never runs it as the tip (every spec before Isthmus is superseded at genesis).
    pub fn activationTime(self: Schedule, spec: OpSpecId) ?u64 {
        return switch (spec) {
            .ISTHMUS => self.genesis_timestamp,
            .JOVIAN => self.jovian_time,
            else => null,
        };
    }
};

fn hash(comptime hex: *const [64]u8) [32]u8 {
    return comptime blk: {
        var out: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid 32-byte hex literal");
        break :blk out;
    };
}

/// X Layer Mainnet (chain ID 196). Jovian: 2025-12-02 16:00:01 UTC.
pub const MAINNET = Schedule{
    .genesis_block = 42_810_021,
    .genesis_timestamp = 1_761_579_057,
    .genesis_hash = hash("dc33d8c0ec9de14fc2c21bd6077309a0a856df22821bd092a2513426e096a789"),
    .genesis_state_root = hash("5d335834cb1c1c20a1f44f964b16cd409aa5d10891d5c6cf26f1f2c26726efcf"),
    .genesis_gas_limit = 50_000_000,
    .genesis_base_fee = 100_401_605,
    .jovian_time = 1_764_691_201,
};

/// X Layer Testnet (chain ID 1952). Jovian: 2025-11-28 11:00:00 UTC.
pub const TESTNET = Schedule{
    .genesis_block = 12_241_700,
    .genesis_timestamp = 1_760_700_537,
    .genesis_hash = hash("ccb16eb07b7a718c2ee374df57b0e28c9ac9d8d18ca6d3204cfbba661067855a"),
    .genesis_state_root = hash("3de62c8ade3d3adaa88d48a3ffeebd7c8b6c5b81906d706c22f02f0d2dd3b8fa"),
    .genesis_gas_limit = 30_000_000,
    .genesis_base_fee = 100_000_000,
    .jovian_time = 1_764_327_600,
};

const testing = std.testing;

test "XLayerChain IDs, names and lookup" {
    try testing.expectEqual(@as(u64, 196), XLayerChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 1_952), XLayerChain.testnet.chainId());
    try testing.expectEqual(XLayerChain.mainnet, XLayerChain.fromChainId(196).?);
    try testing.expectEqual(XLayerChain.testnet, XLayerChain.fromChainId(1_952).?);
    try testing.expect(XLayerChain.fromChainId(195) == null);
    try testing.expect(XLayerChain.fromChainId(10) == null);
    try testing.expectEqualStrings("xlayer", XLayerChain.mainnet.name());
    try testing.expectEqualStrings("xlayer-testnet", XLayerChain.testnet.name());
}

test "X Layer spec transitions at the exact okx/xlayer-reth timestamps" {
    for ([_]XLayerChain{ .mainnet, .testnet }) |chain| {
        const s = chain.schedule();
        try testing.expectError(error.PreOpStackTimestamp, s.specAt(s.genesis_timestamp - 1));
        try testing.expectError(error.PreOpStackTimestamp, s.specAt(0));
        try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(s.genesis_timestamp));
        try testing.expectEqual(OpSpecId.ISTHMUS, try s.specAt(s.jovian_time - 1));
        try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(s.jovian_time));
        try testing.expectEqual(OpSpecId.JOVIAN, try s.specAt(std.math.maxInt(u64)));
        try testing.expectEqual(@as(?u64, s.genesis_timestamp), s.activationTime(.ISTHMUS));
        try testing.expectEqual(@as(?u64, s.jovian_time), s.activationTime(.JOVIAN));
        try testing.expectEqual(@as(?u64, null), s.activationTime(.HOLOCENE));
        try testing.expect(s.isLegacyBlock(s.genesis_block - 1));
        try testing.expect(!s.isLegacyBlock(s.genesis_block));
    }
}

test "X Layer re-genesis anchors match the genesis headers" {
    try testing.expectEqual(@as(u64, 0x28d3aa5), MAINNET.genesis_block);
    try testing.expectEqual(@as(u64, 0x68ff9031), MAINNET.genesis_timestamp);
    try testing.expectEqual(@as(u64, 0x2faf080), MAINNET.genesis_gas_limit);
    try testing.expectEqual(@as(u64, 0x5fc01c5), MAINNET.genesis_base_fee);
    try testing.expectEqual(@as(u8, 0xdc), MAINNET.genesis_hash[0]);
    try testing.expectEqual(@as(u8, 0x89), MAINNET.genesis_hash[31]);
    try testing.expectEqual(@as(u64, 0xbacb24), TESTNET.genesis_block);
    try testing.expectEqual(@as(u64, 0x68f22879), TESTNET.genesis_timestamp);
    try testing.expectEqual(@as(u64, 0x1c9c380), TESTNET.genesis_gas_limit);
    try testing.expectEqual(@as(u64, 0x5f5e100), TESTNET.genesis_base_fee);
    try testing.expectEqual(@as(u8, 0xcc), TESTNET.genesis_hash[0]);
}

test "X Layer supports exactly Isthmus and Jovian" {
    for (OpSpecId.ALL) |spec| {
        try testing.expectEqual(spec == .ISTHMUS or spec == .JOVIAN, isSupported(spec));
    }
    for (SUPPORTED) |spec| try testing.expect(isSupported(spec));
    try testing.expectEqual(OpSpecId.JOVIAN, DEFAULT_SPEC);
    try testing.expectEqual(optimism_spec.OpSpecId.DEFAULT, DEFAULT_SPEC);
}
