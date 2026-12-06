//! Cronos chain upgrades through Smarturn, with inclusive activation heights.

const std = @import("std");
const Hardfork = @import("voltaire").Hardfork;

pub const Network = enum {
    mainnet,
    testnet,

    pub fn chainId(self: Network) u64 {
        return switch (self) {
            .mainnet => 25,
            .testnet => 338,
        };
    }

    pub fn denom(self: Network) []const u8 {
        return switch (self) {
            .mainnet => "basecro",
            .testnet => "basetcro",
        };
    }

    /// MaxGas from archived EVM headers. Consensus parameter writes take effect in the next block.
    pub fn gasLimitAt(self: Network, height: u64) u64 {
        const heights = switch (self) {
            .mainnet => [3]u64{ 2_772_214, 3_696_227, MAINNET.v1_1 + 1 },
            .testnet => [3]u64{ 3_714_356, 3_899_440, TESTNET.v1_1 + 1 },
        };
        if (height >= heights[2]) return 60_000_000;
        if (height >= heights[1]) return 40_000_000;
        if (height >= heights[0]) return 20_000_000;
        if (self == .testnet and height < 2_483_601) return 81_500_000;
        return 10_000_000;
    }

    pub fn schedule(self: Network) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .testnet => TESTNET,
        };
    }
};

pub const Schedule = struct {
    london: u64,
    v1_0: u64,
    v1_1: u64,
    shanghai: u64,
    v1_2: u64,
    v1_3: u64,
    v1_4: u64,
    v1_5: u64,

    pub fn hardforkAt(self: Schedule, height: u64) Hardfork {
        if (height >= self.v1_5) return .PRAGUE; // Cancun and Prague enabled together.
        if (height >= self.shanghai) return .SHANGHAI;
        if (height >= self.london) return .LONDON;
        return .BERLIN;
    }
};

pub const MAINNET: Schedule = .{
    .london = 2_693_800,
    .v1_0 = 6_542_800,
    .v1_1 = 13_184_000,
    .shanghai = 13_184_000,
    .v1_2 = 13_520_000,
    .v1_3 = 14_920_000,
    .v1_4 = 17_155_000,
    .v1_5 = 38_432_212,
};

pub const TESTNET: Schedule = .{
    .london = 1_553_700,
    .v1_0 = 6_134_000, // v1.0.0-testnet3 with v1.0.0-rc4 binary.
    .v1_1 = 14_046_800, // First v1.1 testnet release (rc0).
    .shanghai = 17_382_000, // v1.1.0-rc2 and Ethermint x/evm v5 -> v6.
    .v1_2 = 20_142_500,
    .v1_3 = 22_200_000,
    .v1_4 = 27_101_800,
    .v1_5 = 50_026_000,
};

test "Cronos hardforks transition at the confirmed mainnet and testnet blocks" {
    try std.testing.expectEqual(@as(u64, 81_500_000), Network.testnet.gasLimitAt(2_483_600));
    try std.testing.expectEqual(@as(u64, 10_000_000), Network.testnet.gasLimitAt(2_483_601));
    try std.testing.expectEqual(@as(u64, 40_000_000), Network.mainnet.gasLimitAt(MAINNET.v1_1));
    try std.testing.expectEqual(@as(u64, 60_000_000), Network.mainnet.gasLimitAt(MAINNET.v1_1 + 1));
    for ([_]Network{ .mainnet, .testnet }) |network| {
        const schedule = network.schedule();
        try std.testing.expectEqual(.BERLIN, schedule.hardforkAt(schedule.london - 1));
        try std.testing.expectEqual(.LONDON, schedule.hardforkAt(schedule.london));
        try std.testing.expectEqual(.LONDON, schedule.hardforkAt(schedule.shanghai - 1));
        try std.testing.expectEqual(.SHANGHAI, schedule.hardforkAt(schedule.shanghai));
        try std.testing.expectEqual(.SHANGHAI, schedule.hardforkAt(schedule.v1_5 - 1));
        try std.testing.expectEqual(.PRAGUE, schedule.hardforkAt(schedule.v1_5));
    }
}
