//! Ink EIP-1559 base fee: Superchain constants over the OP Stack formula.
//!
//! The formula is `src/layer2/optimism/eip1559.zig` (a port of op-geth
//! `consensus/misc/eip1559`). This module supplies Ink's chain constants from
//! `superchain-registry` `[optimism]` (commit `864c1508a49c`), resolves the
//! parent and child specs from Ink's timestamps, and enforces one-second blocks.
//!
//! | Network | elasticity | denominator | denominator (Canyon) |
//! | --- | ---: | ---: | ---: |
//! | Ink Mainnet (`57073`) | 6 | 250 | 250 |
//! | Ink Sepolia (`763373`) | 6 | 50 | 250 |
//!
//! Both networks start past Canyon, so the Canyon denominator (250) governs every
//! block until the parent header is Holocene; from then on the parent `extraData`
//! carries the parameters, and from Jovian it also carries the minimum base fee.

const std = @import("std");
const op_eip1559 = @import("../../layer2/optimism/eip1559.zig");
const hardforks = @import("hardforks.zig");

pub const InkChain = hardforks.InkChain;
pub const Constants = op_eip1559.Constants;
pub const Params = op_eip1559.Params;
pub const decodeExtraData = op_eip1559.decodeExtraData;
pub const encodeExtraData = op_eip1559.encodeExtraData;
pub const JOVIAN_EXTRA_DATA_LEN = op_eip1559.JOVIAN_EXTRA_DATA_LEN;

pub const MAINNET_CONSTANTS = Constants{ .elasticity = 6, .denominator = 250, .denominator_canyon = 250 };
pub const SEPOLIA_CONSTANTS = Constants{ .elasticity = 6, .denominator = 50, .denominator_canyon = 250 };

/// `genesis.system_config.gasLimit` on both networks.
pub const GENESIS_GAS_LIMIT: u64 = 30_000_000;

pub const Error = op_eip1559.Error || hardforks.ScheduleError || error{
    /// The child timestamp is not the parent timestamp plus one block time.
    NonConsecutiveTimestamp,
    /// Payload attributes set exactly one of denominator and elasticity to zero.
    PartialEip1559Params,
};

pub fn constantsFor(chain: InkChain) Constants {
    return switch (chain) {
        .mainnet => MAINNET_CONSTANTS,
        .sepolia => SEPOLIA_CONSTANTS,
    };
}

/// Gas target of a block: `gas_limit / elasticity`.
pub fn gasTarget(gas_limit: u64, elasticity: u64) error{ZeroElasticity}!u64 {
    if (elasticity == 0) return error.ZeroElasticity;
    return gas_limit / elasticity;
}

/// Chain defaults as Holocene header parameters (Canyon denominator, chain elasticity).
pub fn defaultParams(chain: InkChain) Params {
    const constants = constantsFor(chain);
    return .{
        .denominator = @intCast(constants.denominator_canyon),
        .elasticity = @intCast(constants.elasticity),
    };
}

/// Parameters a Holocene+ block header encodes for payload-attribute values
/// `denominator` and `elasticity`. Both zero selects the chain defaults
/// (OP Stack Holocene `eip1559Params`); exactly one zero is invalid.
pub fn resolveParams(chain: InkChain, denominator: u32, elasticity: u32) error{PartialEip1559Params}!Params {
    if (denominator == 0 and elasticity == 0) return defaultParams(chain);
    if (denominator == 0 or elasticity == 0) return error.PartialEip1559Params;
    return .{ .denominator = denominator, .elasticity = elasticity };
}

/// Parent header fields the next base fee depends on.
pub const ParentHeader = struct {
    timestamp: u64,
    gas_limit: u64,
    gas_used: u64,
    /// Jovian+: the block DA footprint. Required when the parent is Jovian.
    blob_gas_used: ?u64 = null,
    base_fee: u256,
    extra_data: []const u8 = &.{},
};

/// Base fee of the Ink block produced one second after `parent`.
pub fn nextBaseFee(chain: InkChain, parent: ParentHeader, child_timestamp: u64) Error!u256 {
    const expected = std.math.add(u64, parent.timestamp, hardforks.BLOCK_TIME_SECONDS) catch {
        return error.NonConsecutiveTimestamp;
    };
    if (child_timestamp != expected) return error.NonConsecutiveTimestamp;
    const schedule = chain.schedule();
    const parent_spec = try schedule.specAt(parent.timestamp);
    const child_spec = try schedule.specAt(child_timestamp);
    return op_eip1559.nextBaseFee(constantsFor(chain), parent_spec, child_spec, .{
        .gas_limit = parent.gas_limit,
        .gas_used = parent.gas_used,
        .blob_gas_used = parent.blob_gas_used,
        .base_fee = parent.base_fee,
        .extra_data = parent.extra_data,
    });
}

const testing = std.testing;

test "Ink EIP-1559 constants match the superchain-registry" {
    try testing.expectEqual(@as(u64, 6), MAINNET_CONSTANTS.elasticity);
    try testing.expectEqual(@as(u64, 250), MAINNET_CONSTANTS.denominator);
    try testing.expectEqual(@as(u64, 250), MAINNET_CONSTANTS.denominator_canyon);
    try testing.expectEqual(@as(u64, 6), SEPOLIA_CONSTANTS.elasticity);
    try testing.expectEqual(@as(u64, 50), SEPOLIA_CONSTANTS.denominator);
    try testing.expectEqual(@as(u64, 250), SEPOLIA_CONSTANTS.denominator_canyon);
    try testing.expectEqual(@as(u64, 5_000_000), try gasTarget(GENESIS_GAS_LIMIT, 6));
    try testing.expectError(error.ZeroElasticity, gasTarget(GENESIS_GAS_LIMIT, 0));
    // Both networks are past Canyon at genesis, so Sepolia never uses denominator 50.
    for ([_]InkChain{ .mainnet, .sepolia }) |chain| {
        try testing.expectEqual(@as(u64, 250), constantsFor(chain).denominatorFor(.GRANITE));
        try testing.expectEqual(Params{ .denominator = 250, .elasticity = 6 }, defaultParams(chain));
    }
}

test "Ink Granite blocks use the Canyon denominator around the 5M gas target" {
    for ([_]InkChain{ .mainnet, .sepolia }) |chain| {
        const at = chain.schedule().genesis_time + 100;
        const base: u256 = 1_000_000_000;
        const cases = [_]struct { used: u64, next: u256 }{
            .{ .used = 5_000_000, .next = 1_000_000_000 },
            .{ .used = 4_000_000, .next = 999_200_000 },
            .{ .used = 10_000_000, .next = 1_004_000_000 },
            .{ .used = 0, .next = 996_000_000 },
            .{ .used = 30_000_000, .next = 1_020_000_000 },
        };
        for (cases) |case| {
            const parent = ParentHeader{
                .timestamp = at,
                .gas_limit = GENESIS_GAS_LIMIT,
                .gas_used = case.used,
                .base_fee = base,
            };
            try testing.expectEqual(case.next, try nextBaseFee(chain, parent, at + 1));
        }
    }
}

test "Ink Holocene and Jovian parents read parameters from extraData" {
    const s = hardforks.MAINNET;
    var buf: [JOVIAN_EXTRA_DATA_LEN]u8 = undefined;

    // The Holocene activation block has a Granite parent: chain constants, empty extraData.
    const granite_parent = ParentHeader{
        .timestamp = s.holocene - 1,
        .gas_limit = GENESIS_GAS_LIMIT,
        .gas_used = 10_000_000,
        .base_fee = 1_000_000_000,
    };
    try testing.expectEqual(@as(u256, 1_004_000_000), try nextBaseFee(.mainnet, granite_parent, s.holocene));

    // Holocene parent: denominator 10, elasticity 2 (op-geth TestCalcBaseFeeOptimismHolocene).
    const holocene_extra = encodeExtraData(&buf, .{ .denominator = 10, .elasticity = 2 });
    const holocene_parent = ParentHeader{
        .timestamp = s.holocene,
        .gas_limit = GENESIS_GAS_LIMIT,
        .gas_used = 20_000_000,
        .base_fee = 10_000_000,
        .extra_data = holocene_extra,
    };
    try testing.expectEqual(@as(u256, 10_333_333), try nextBaseFee(.mainnet, holocene_parent, s.holocene + 1));
    var no_extra = holocene_parent;
    no_extra.extra_data = &.{};
    try testing.expectError(error.InvalidExtraDataLength, nextBaseFee(.mainnet, no_extra, s.holocene + 1));

    // Jovian parent: the minimum base fee floors the result and the DA footprint is required.
    const jovian_extra = encodeExtraData(&buf, .{ .denominator = 250, .elasticity = 6, .min_base_fee = 5_000 });
    var jovian_parent = ParentHeader{
        .timestamp = s.jovian,
        .gas_limit = GENESIS_GAS_LIMIT,
        .gas_used = 0,
        .blob_gas_used = 0,
        .base_fee = 5_000,
        .extra_data = jovian_extra,
    };
    try testing.expectEqual(@as(u256, 5_000), try nextBaseFee(.mainnet, jovian_parent, s.jovian + 1));
    // A DA footprint above the gas used drives the fee up.
    jovian_parent.blob_gas_used = 30_000_000;
    try testing.expectEqual(@as(u256, 5_100), try nextBaseFee(.mainnet, jovian_parent, s.jovian + 1));
    jovian_parent.blob_gas_used = null;
    try testing.expectError(error.MissingBlobGasUsed, nextBaseFee(.mainnet, jovian_parent, s.jovian + 1));
}

test "Ink nextBaseFee enforces one-second blocks and the modeled schedule" {
    const s = hardforks.MAINNET;
    const parent = ParentHeader{
        .timestamp = s.genesis_time + 5,
        .gas_limit = GENESIS_GAS_LIMIT,
        .gas_used = 5_000_000,
        .base_fee = 1_000,
    };
    try testing.expectError(error.NonConsecutiveTimestamp, nextBaseFee(.mainnet, parent, parent.timestamp));
    try testing.expectError(error.NonConsecutiveTimestamp, nextBaseFee(.mainnet, parent, parent.timestamp + 2));
    var early = parent;
    early.timestamp = s.genesis_time - 1;
    try testing.expectError(error.BeforeGenesis, nextBaseFee(.mainnet, early, s.genesis_time));
    var late = parent;
    late.timestamp = s.karst - 1;
    try testing.expectError(error.UnmodeledInkUpgrade, nextBaseFee(.mainnet, late, s.karst));
    var last = parent;
    last.timestamp = std.math.maxInt(u64);
    try testing.expectError(error.NonConsecutiveTimestamp, nextBaseFee(.mainnet, last, 0));
}

test "Ink resolveParams maps zero payload attributes to the chain defaults" {
    try testing.expectEqual(Params{ .denominator = 250, .elasticity = 6 }, try resolveParams(.mainnet, 0, 0));
    try testing.expectEqual(Params{ .denominator = 50, .elasticity = 3 }, try resolveParams(.sepolia, 50, 3));
    try testing.expectError(error.PartialEip1559Params, resolveParams(.mainnet, 0, 6));
    try testing.expectError(error.PartialEip1559Params, resolveParams(.mainnet, 250, 0));
}
