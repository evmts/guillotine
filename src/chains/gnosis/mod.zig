//! Gnosis Chain fork schedule, configuration, and chain-specific execution exports.
const std = @import("std");
const spec = @import("../chain_spec.zig");
const Address = spec.Address;
const Hardfork = spec.Hardfork;

/// London is block-triggered. Later execution forks follow the beacon timestamps.
pub const Schedule = struct {
    london: u64,
    merge: u64,
    shanghai: u64,
    cancun: u64,
    prague: u64,
    osaka: u64,

    pub fn forkAt(self: Schedule, block: u64, timestamp: u64) error{PreLondonBlock}!Hardfork {
        if (block < self.london) return error.PreLondonBlock;
        if (block < self.merge) return .LONDON;
        if (timestamp >= self.osaka) return .OSAKA;
        if (timestamp >= self.prague) return .PRAGUE;
        if (timestamp >= self.cancun) return .CANCUN;
        if (timestamp >= self.shanghai) return .SHANGHAI;
        return .MERGE;
    }
};

pub const MAINNET = Schedule{
    .london = 19_040_000,
    .merge = 25_349_537,
    .shanghai = 1_690_889_660,
    .cancun = 1_710_181_820,
    .prague = 1_746_021_820,
    .osaka = 1_776_168_380,
};
pub const CHIADO = Schedule{
    .london = 0,
    .merge = 680_930,
    .shanghai = 1_684_934_220,
    .cancun = 1_706_724_940,
    .prague = 1_741_254_220,
    .osaka = 1_773_653_580,
};

pub const Network = enum {
    mainnet,
    chiado,

    pub fn schedule(net: Network) Schedule {
        return if (net == .mainnet) MAINNET else CHIADO;
    }

    pub fn rewards(net: Network) Address {
        return switch (net) {
            .mainnet => Address.fromU256(0x481c034c6d9441db23ea48de68bcae812c5d39ba),
            .chiado => Address.fromU256(0x2000000000000000000000000000000000000001),
        };
    }

    pub fn deposits(net: Network) Address {
        return switch (net) {
            .mainnet => Address.fromU256(0x0b98057ea310f4d31f2a452b414647007d1645d9),
            .chiado => Address.fromU256(0xb97036a26259b7147018913bd58a774cf91acf25),
        };
    }
};

pub const XDAI_BRIDGE = Address.fromU256(0x7301cfa0e1756b71869e93d4e4dca5c7d0eb0aa6);
pub const BLOB_SCHEDULE = spec.BlobScheduleParams{
    .target = 1,
    .max = 2,
    .base_fee_update_fraction = 1_112_826,
    .min_blob_fee = 1_000_000_000,
};

pub fn chainSpec(comptime net: Network, comptime fork: Hardfork) spec.ChainSpec {
    if (!fork.isAtLeast(.LONDON) or fork.isAtLeast(.AMSTERDAM)) @compileError("Unsupported Gnosis fork");
    return .{
        .name = if (net == .mainnet) "gnosis" else "gnosis-chiado",
        .chain_id = if (net == .mainnet) 100 else 10_200,
        .native_symbol = "xDAI",
        .family = .custom_l1,
        .hardfork = fork,
        .eip_overrides = if (fork.isAtLeast(.SHANGHAI)) &.{} else &.{.{ .eip = 170, .enabled = false }},
        .block_gas_limit = 17_000_000,
        .block_time_ms = 5_000,
        .tx_gas_limit_cap = if (fork.isAtLeast(.OSAKA)) 16_777_216 else null,
        .base_fee_sink = .{ .collector = Address.fromU256(if (net == .mainnet)
            0x6bbe78ee9e474842dbd4ab4987b3cefe88426a92
        else
            0x1559000000000000000000000000000000000000) },
        .enable_beacon_roots = fork.isAtLeast(.CANCUN),
        .enable_historical_block_hashes = fork.isAtLeast(.PRAGUE),
        .enable_validator_deposits = fork.isAtLeast(.PRAGUE),
        .enable_validator_withdrawals = fork.isAtLeast(.PRAGUE),
        .blob_schedule = if (fork.isAtLeast(.CANCUN)) BLOB_SCHEDULE else null,
        .collect_blob_fee = fork.isAtLeast(.PRAGUE),
    };
}
pub const MAINNET_SPEC = chainSpec(.mainnet, .OSAKA);
pub const CHIADO_SPEC = chainSpec(.chiado, .OSAKA);

test "Gnosis fork boundaries and network-specific collectors" {
    inline for ([_]Network{ .mainnet, .chiado }) |net| {
        const s = net.schedule();
        try std.testing.expectEqual(.LONDON, try s.forkAt(s.london, 0));
        try std.testing.expectEqual(.LONDON, try s.forkAt(s.merge - 1, 0));
        try std.testing.expectEqual(.MERGE, try s.forkAt(s.merge, s.shanghai - 1));
        try std.testing.expectEqual(.SHANGHAI, try s.forkAt(s.merge, s.shanghai));
        try std.testing.expectEqual(.SHANGHAI, try s.forkAt(s.merge, s.cancun - 1));
        try std.testing.expectEqual(.CANCUN, try s.forkAt(s.merge, s.cancun));
        try std.testing.expectEqual(.CANCUN, try s.forkAt(s.merge, s.prague - 1));
        try std.testing.expectEqual(.PRAGUE, try s.forkAt(s.merge, s.prague));
        try std.testing.expectEqual(.PRAGUE, try s.forkAt(s.merge, s.osaka - 1));
        try std.testing.expectEqual(.OSAKA, try s.forkAt(s.merge, s.osaka));
    }
    try std.testing.expectError(error.PreLondonBlock, MAINNET.forkAt(19_039_999, 1_636_753_580));
    try std.testing.expectEqual(
        Address.fromU256(0x6bbe78ee9e474842dbd4ab4987b3cefe88426a92),
        MAINNET_SPEC.base_fee_sink.collector,
    );
    try std.testing.expectEqual(
        Address.fromU256(0x1559000000000000000000000000000000000000),
        CHIADO_SPEC.base_fee_sink.collector,
    );
}
