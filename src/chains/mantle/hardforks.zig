//! Mantle V2 execution schedules from op-geth params/mantle.go and core/genesis.go.
const std = @import("std");
const Hardfork = @import("voltaire").Hardfork;

pub const Fork = enum {
    bedrock,
    base_fee,
    everest,
    skadi,
    limb,
    arsia,

    pub fn ethereum(self: Fork) Hardfork {
        return switch (self) {
            .bedrock, .base_fee, .everest => .MERGE,
            .skadi => .PRAGUE,
            .limb, .arsia => .OSAKA,
        };
    }
};

pub const Schedule = struct {
    genesis: u64,
    block: u64,
    base_fee: u64,
    everest: u64,
    skadi: u64,
    limb: u64,
    arsia: u64,

    pub fn at(self: Schedule, time: u64) !Fork {
        if (time < self.genesis) return error.BeforeBedrock;
        if (time >= self.arsia) return .arsia;
        if (time >= self.limb) return .limb;
        if (time >= self.skadi) return .skadi;
        if (time >= self.everest) return .everest;
        if (time >= self.base_fee) return .base_fee;
        return .bedrock;
    }
};

pub const MAINNET = Schedule{
    .genesis = 1_710_468_791,
    .block = 61_171_946,
    .base_fee = 0,
    .everest = 1_742_367_600,
    .skadi = 1_756_278_000,
    .limb = 1_768_374_000,
    .arsia = 1_776_841_200,
};
pub const SEPOLIA = Schedule{
    .genesis = 1_702_194_288,
    .block = 325_709,
    .base_fee = 1_704_891_600,
    .everest = 1_737_010_800,
    .skadi = 1_752_649_200,
    .limb = 1_764_745_200,
    .arsia = 1_774_422_000,
};

pub const Network = enum {
    mainnet,
    sepolia,

    pub fn schedule(self: Network) Schedule {
        return if (self == .mainnet) MAINNET else SEPOLIA;
    }

    pub fn id(self: Network) u64 {
        return if (self == .mainnet) 5000 else 5003;
    }
};

test "Mantle V2 fork boundaries on both networks" {
    for ([_]Schedule{ MAINNET, SEPOLIA }) |s| {
        try std.testing.expectError(error.BeforeBedrock, s.at(s.genesis - 1));
        inline for (.{ Fork.everest, Fork.skadi, Fork.limb, Fork.arsia }) |fork| {
            const activation = @field(s, @tagName(fork));
            try std.testing.expectEqual(fork, try s.at(activation));
            try std.testing.expectEqual(@backingInt(fork) - 1, @backingInt(try s.at(activation - 1)));
        }
    }
    try std.testing.expectEqual(Fork.bedrock, try SEPOLIA.at(SEPOLIA.base_fee - 1));
    try std.testing.expectEqual(Fork.base_fee, try SEPOLIA.at(SEPOLIA.base_fee));
}
