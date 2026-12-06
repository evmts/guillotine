//! Historical ArbOS versions in canonical Robinhood Chain block headers.
const std = @import("std");

pub const Version = enum(u64) {
    v51 = 51,
    v60 = 60,
    v61 = 61,
};

pub const Network = enum(u64) {
    mainnet = 4_663,
    testnet = 46_630,

    pub fn fromChainId(id: u64) ?Network {
        return std.enums.fromInt(Network, id);
    }

    pub fn parentChainId(self: Network) u64 {
        return switch (self) {
            .mainnet => 1,
            .testnet => 11_155_111,
        };
    }

    /// ArbOS format in the L2 block header, after Nitro's start-block transition.
    pub fn versionAt(self: Network, block: u64) Version {
        return switch (self) {
            .mainnet => if (block < 64_715) .v51 else .v61,
            .testnet => if (block < 63_024_492) .v51 else if (block < 72_774_412) .v60 else .v61,
        };
    }

    /// Historical state immediately before a transaction, including Nitro internal transactions in the index.
    pub fn calldataFloorBeforeTx(self: Network, block: u64, index: u64) bool {
        const activation: struct { block: u64, index: u64 } = switch (self) {
            .mainnet => .{ .block = 129_991_937, .index = 6 },
            .testnet => .{ .block = 154_565_387, .index = 1 },
        };
        return block > activation.block or (block == activation.block and index > activation.index);
    }
};

test "Robinhood Chain mainnet and Sepolia have distinct ArbOS activation blocks" {
    const expect = std.testing.expectEqual;
    try expect(Version.v51, Network.mainnet.versionAt(0));
    try expect(Version.v51, Network.mainnet.versionAt(64_714));
    try expect(Version.v61, Network.mainnet.versionAt(64_715));
    try expect(Version.v51, Network.testnet.versionAt(63_024_491));
    try expect(Version.v60, Network.testnet.versionAt(63_024_492));
    try expect(Version.v60, Network.testnet.versionAt(72_774_411));
    try expect(Version.v61, Network.testnet.versionAt(72_774_412));
}

test "Robinhood Chain version recognition rejects unrelated Orbit networks" {
    try std.testing.expectEqual(Network.mainnet, Network.fromChainId(4_663).?);
    try std.testing.expectEqual(Network.testnet, Network.fromChainId(46_630).?);
    try std.testing.expectEqual(@as(?Network, null), Network.fromChainId(42_161));
}

test "Robinhood Chain calldata floor follows the owner call within the activation block" {
    const expect = std.testing.expect;
    try expect(!Network.mainnet.calldataFloorBeforeTx(129_991_936, 100));
    try expect(!Network.mainnet.calldataFloorBeforeTx(129_991_937, 6));
    try expect(Network.mainnet.calldataFloorBeforeTx(129_991_937, 7));
    try expect(Network.mainnet.calldataFloorBeforeTx(129_991_938, 0));
    try expect(!Network.testnet.calldataFloorBeforeTx(154_565_387, 1));
    try expect(Network.testnet.calldataFloorBeforeTx(154_565_387, 2));
}
