//! Coreth params/extras/network_upgrades.go delegates to AvalancheGo df4a8e531761 upgrade/upgrade.go.
const std = @import("std");
pub const Fork = enum(u8) {
    genesis,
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
    pub const DUpgrade = Fork.Durango;
    pub fn active(self: Fork, minimum: Fork) bool {
        return @backingInt(self) >= @backingInt(minimum);
    }
};

pub const Network = enum {
    mainnet,
    fuji,
    pub fn id(self: Network) u64 {
        return if (self == .mainnet) 43114 else 43113;
    }
    pub fn activation(self: Network, fork: Fork) u64 {
        const times = [_][2]u64{
            .{ 0, 0 }, // genesis
            .{ 1617199200, 1616767200 }, // ApricotPhase1
            .{ 1620644400, 1620223200 }, // ApricotPhase2
            .{ 1629813600, 1629140400 }, // ApricotPhase3
            .{ 1632344400, 1631826000 }, // ApricotPhase4
            .{ 1638468000, 1637766000 }, // ApricotPhase5
            .{ 1662341400, 1662494400 }, // ApricotPhasePre6
            .{ 1662494400, 1662494400 }, // ApricotPhase6
            .{ 1662519600, 1662530400 }, // ApricotPhasePost6
            .{ 1666108800, 1664805600 }, // Banff
            .{ 1682434800, 1680793200 }, // Cortina
            .{ 1709740800, 1707840000 }, // Durango
            .{ 1734368400, 1732550400 }, // Etna
            .{ 1744124400, 1741878000 }, // Fortuna
            .{ 1763568000, 1761750000 }, // Granite
        };
        return times[@backingInt(fork)][@backingInt(self)];
    }
    pub fn forkAt(self: Network, timestamp: u64) Fork {
        var result: Fork = .genesis;
        for (std.enums.values(Fork)) |fork| {
            if (timestamp < self.activation(fork)) break;
            result = fork;
        }
        return result;
    }
};

test "Avalanche inclusive activations and simultaneous Fuji Pre6/6" {
    for (std.enums.values(Network)) |net| {
        for (std.enums.values(Fork)[1..]) |fork| {
            const t = net.activation(fork);
            try std.testing.expect(!net.forkAt(t - 1).active(fork));
            try std.testing.expect(net.forkAt(t).active(fork));
        }
    }
    try std.testing.expectEqual(Fork.ApricotPhase6, Network.fuji.forkAt(1662494400));
    try std.testing.expectEqual(Fork.Granite, Network.mainnet.forkAt(1763568000));
}
