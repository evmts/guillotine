//! World Chain EIP-1559 base fee: Superchain constants over the OP Stack formula.
//!
//! The formula is op-geth `CalcBaseFee`, shared through
//! `src/layer2/optimism/eip1559.zig`. World Chain supplies:
//! - `eip1559_elasticity = 10`, `eip1559_denominator = 50`,
//!   `eip1559_denominator_canyon = 250` (`superchain-registry` `[optimism]`), used
//!   until Holocene. Canyon is active from genesis, so the denominator is always 250.
//! - From Holocene, the parent header's `extraData` carries the denominator and
//!   elasticity `SystemConfig` set; from Jovian it also carries `minBaseFee`.
//! - `genesis.system_config.gasLimit = 100,000,000`.

const std = @import("std");
const op_eip1559 = @import("../../layer2/optimism/eip1559.zig");
const hardforks = @import("hardforks.zig");

pub const OpSpecId = hardforks.OpSpecId;
pub const WorldChain = hardforks.WorldChain;
pub const Parent = op_eip1559.Parent;
pub const Params = op_eip1559.Params;
pub const Error = op_eip1559.Error || hardforks.ScheduleError || error{ TimestampOverflow, BaseFeeMismatch };

pub const decodeExtraData = op_eip1559.decodeExtraData;
pub const encodeExtraData = op_eip1559.encodeExtraData;
pub const JOVIAN_EXTRA_DATA_LEN = op_eip1559.JOVIAN_EXTRA_DATA_LEN;

/// `superchain-registry` `[optimism]` EIP-1559 constants of both World Chain networks.
pub const CONSTANTS = op_eip1559.Constants{
    .elasticity = 10,
    .denominator = 50,
    .denominator_canyon = 250,
};

/// `genesis.system_config.gasLimit` of both networks.
pub const GENESIS_GAS_LIMIT: u64 = 100_000_000;
/// Gas target of the genesis configuration: `gasLimit / elasticity`.
pub const GENESIS_GAS_TARGET: u64 = GENESIS_GAS_LIMIT / CONSTANTS.elasticity;

/// Base fee of the block after `parent` on `chain`. `parent_timestamp` is the parent
/// header's timestamp; the child block is one block time later.
pub fn nextBaseFee(chain: WorldChain, parent_timestamp: u64, parent: Parent) Error!u256 {
    const schedule = chain.schedule();
    const child_timestamp = std.math.add(u64, parent_timestamp, hardforks.BLOCK_TIME_SECONDS) catch {
        return error.TimestampOverflow;
    };
    const parent_spec = try schedule.specAt(parent_timestamp);
    const child_spec = try schedule.specAt(child_timestamp);
    return op_eip1559.nextBaseFee(CONSTANTS, parent_spec, child_spec, parent);
}

/// Check a child header's base fee against the value derived from `parent`.
pub fn verifyBaseFee(chain: WorldChain, parent_timestamp: u64, parent: Parent, child_base_fee: u256) Error!void {
    const expected = try nextBaseFee(chain, parent_timestamp, parent);
    if (child_base_fee != expected) return error.BaseFeeMismatch;
}

const testing = std.testing;

test "World Chain pre-Holocene base fee uses elasticity 10 and Canyon denominator 250" {
    try testing.expectEqual(@as(u64, 10_000_000), GENESIS_GAS_TARGET);
    const at = hardforks.MAINNET.granite;
    const base: u256 = 1_000_000_000;
    // At the 10M gas target the base fee is unchanged.
    const on_target = Parent{ .gas_limit = GENESIS_GAS_LIMIT, .gas_used = 10_000_000, .base_fee = base };
    try testing.expectEqual(base, try nextBaseFee(.mainnet, at, on_target));
    // A full 100M block is 9 targets over: +9/250 = +3.6%.
    const full = Parent{ .gas_limit = GENESIS_GAS_LIMIT, .gas_used = GENESIS_GAS_LIMIT, .base_fee = base };
    try testing.expectEqual(@as(u256, 1_036_000_000), try nextBaseFee(.mainnet, at, full));
    // An empty block: -1/250 = -0.4%.
    const empty = Parent{ .gas_limit = GENESIS_GAS_LIMIT, .gas_used = 0, .base_fee = base };
    try testing.expectEqual(@as(u256, 996_000_000), try nextBaseFee(.mainnet, at, empty));
    try verifyBaseFee(.mainnet, at, empty, 996_000_000);
    try testing.expectError(error.BaseFeeMismatch, verifyBaseFee(.mainnet, at, empty, 996_000_001));
}

test "World Chain Holocene and Jovian parents read parameters from extraData" {
    var buf: [JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const holocene_extra = encodeExtraData(&buf, .{ .denominator = 100, .elasticity = 20 });
    const holocene = Parent{
        .gas_limit = GENESIS_GAS_LIMIT,
        .gas_used = 10_000_000,
        .base_fee = 1_000_000,
        .extra_data = holocene_extra,
    };
    // Target is 100M / 20 = 5M, so 10M used is one target over: +1/100.
    try testing.expectEqual(@as(u256, 1_010_000), try nextBaseFee(.mainnet, hardforks.MAINNET.holocene, holocene));
    // The same header is malformed without extraData once Holocene is active.
    var bare = holocene;
    bare.extra_data = &.{};
    try testing.expectError(
        error.InvalidExtraDataLength,
        nextBaseFee(.mainnet, hardforks.MAINNET.holocene, bare),
    );

    // extraData of World Chain Mainnet block 38,610,628: denominator 100, elasticity 22,
    // minBaseFee 500,000 wei.
    const live = [_]u8{ 0x01, 0, 0, 0, 0x64, 0, 0, 0, 0x16, 0, 0, 0, 0, 0, 0x07, 0xa1, 0x20 };
    const params = (try decodeExtraData(.JOVIAN, &live)).?;
    try testing.expectEqual(@as(u32, 100), params.denominator);
    try testing.expectEqual(@as(u32, 22), params.elasticity);
    try testing.expectEqual(@as(?u64, 500_000), params.min_base_fee);
    const jovian = Parent{
        .gas_limit = 280_000_000,
        .gas_used = 1_000_000,
        .blob_gas_used = 400_000,
        .base_fee = 500_000,
        .extra_data = &live,
    };
    // Below target the fee would fall, but the Jovian minimum holds it at 500,000 wei.
    try testing.expectEqual(@as(u256, 500_000), try nextBaseFee(.mainnet, hardforks.MAINNET.jovian, jovian));
    var no_footprint = jovian;
    no_footprint.blob_gas_used = null;
    try testing.expectError(
        error.MissingBlobGasUsed,
        nextBaseFee(.mainnet, hardforks.MAINNET.jovian, no_footprint),
    );
}

test "World Chain base fee fails closed outside the modeled schedule" {
    const parent = Parent{ .gas_limit = GENESIS_GAS_LIMIT, .gas_used = 0, .base_fee = 1 };
    try testing.expectError(error.BeforeGenesis, nextBaseFee(.mainnet, 0, parent));
    try testing.expectError(
        error.UnmodeledKarstUpgrade,
        nextBaseFee(.mainnet, hardforks.MAINNET.karst - 1, parent),
    );
    try testing.expectError(error.UnmodeledKarstUpgrade, nextBaseFee(.sepolia, hardforks.SEPOLIA.karst, parent));
    try testing.expectError(error.TimestampOverflow, nextBaseFee(.mainnet, std.math.maxInt(u64), parent));
    // The Sepolia network shares the constants.
    const at = hardforks.SEPOLIA.granite;
    const full = Parent{ .gas_limit = GENESIS_GAS_LIMIT, .gas_used = GENESIS_GAS_LIMIT, .base_fee = 1_000_000_000 };
    try testing.expectEqual(@as(u256, 1_036_000_000), try nextBaseFee(.sepolia, at, full));
}
