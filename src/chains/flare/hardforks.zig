//! go-flare avalanchego/upgrade/upgrade.go. Times are UTC seconds.
const std = @import("std");
pub const Fork = enum(u8) {
    ApricotPhase1,
    ApricotPhase2,
    ApricotPhase3,
    ApricotPhase4,
    ApricotPhase5,
    ApricotPhasePre6,
    ApricotPhase6,
    ApricotPhasePost6,
    Banff,
    Cortina,
    Durango,
    Etna,
    Fortuna,
    Granite,
    Helicon,

    pub fn active(self: Fork, minimum: Fork) bool {
        return @backingInt(self) >= @backingInt(minimum);
    }
};
pub const Network = enum {
    mainnet,
    songbird,
    coston2,

    pub fn id(self: Network) u64 {
        return switch (self) {
            .mainnet => 14,
            .songbird => 19,
            .coston2 => 114,
        };
    }
    pub fn activation(self: Network, fork: Fork) u64 {
        const times = [_][3]u64{
            .{ 0, 0, 0 }, // ApricotPhase1
            .{ 0, 0, 0 }, // ApricotPhase2
            .{ 0, 1646661600, 0 }, // ApricotPhase3
            .{ 0, 1646665200, 0 }, // ApricotPhase4
            .{ 0, 1646668800, 0 }, // ApricotPhase5
            .{ 1734436800, 1738065600, 1732622400 }, // ApricotPhasePre6
            .{ 1734440400, 1738069200, 1732626000 }, // ApricotPhase6
            .{ 1734444000, 1738072800, 1732629600 }, // ApricotPhasePost6
            .{ 1734447600, 1738076400, 1732633200 }, // Banff
            .{ 1747137600, 1746532800, 1744113600 }, // Cortina
            .{ 1754395200, 1753185600, 1750766400 }, // Durango
            .{ 1764676800, 1764072000, 1763042400 }, // Etna
            .{ 1776168000, 1774958400, 1774353600 }, // Fortuna
            .{ 1784030400, 1783425600, 1781611200 }, // Granite
            .{ 1794405600, 1794384000, 1793707200 }, // Helicon
        };
        return times[@backingInt(fork)][@backingInt(self)];
    }
    pub fn forkAt(self: Network, timestamp: u64) Fork {
        var result: Fork = .ApricotPhase1;
        for (std.enums.values(Fork)) |fork| {
            if (timestamp < self.activation(fork)) break;
            result = fork;
        }
        return result;
    }
};
pub const songbird_transition: u64 = 1730203200;

test "Flare activation boundaries and genesis phases" {
    try std.testing.expectEqual(Fork.ApricotPhase5, Network.mainnet.forkAt(0));
    inline for (std.enums.values(Network)) |net| {
        for (std.enums.values(Fork)) |fork| {
            const time = net.activation(fork);
            if (time == 0) continue;
            try std.testing.expectEqual(fork, net.forkAt(time));
            try std.testing.expect(!net.forkAt(time - 1).active(fork));
        }
    }
}
