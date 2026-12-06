//! X Layer EIP-1559 base fee: chain constants, header parameters, and next-block rule.
//!
//! The formula is the shared OP Stack rule in `src/layer2/optimism/eip1559.zig`
//! (op-geth `CalcBaseFee`). X Layer supplies only its parameters:
//!
//! | Source | Denominator | Elasticity | Minimum base fee |
//! | --- | ---: | ---: | ---: |
//! | Chainspec constants (`okx/xlayer-reth`, unused after genesis) | `100_000_000` | `1` | none |
//! | Genesis header `extraData` (`0x00000000fa00000006`) | `250` | `6` | none |
//! | First produced block `extraData` (`0x0005f5e10000000001`) | `100_000_000` | `1` | none |
//! | Jovian header `extraData` (Mainnet block `77_787_731`, Testnet `48_098_126`) | `50` | `1` | `20_000_000` wei |
//!
//! Every X Layer block is Holocene or later, so the parent header's `extraData`
//! always supplies the denominator and elasticity; the chainspec constants only
//! describe the pre-Holocene default. From Jovian the parent's `blobGasUsed` (the
//! block DA footprint) is metered alongside `gasUsed`, and the result is floored at
//! the parent's minimum base fee.

const std = @import("std");
const op_eip1559 = @import("../../layer2/optimism/eip1559.zig");
const hardforks = @import("hardforks.zig");

pub const XLayerChain = hardforks.XLayerChain;
pub const OpSpecId = hardforks.OpSpecId;
pub const Params = op_eip1559.Params;
pub const Parent = op_eip1559.Parent;
pub const Error = op_eip1559.Error || hardforks.ScheduleError || error{BaseFeeMismatch};

/// `optimism.eip1559Elasticity` / `eip1559Denominator` / `eip1559DenominatorCanyon`
/// of both genesis files (`XLAYER_*_BASE_FEE_DENOMINATOR` / `_ELASTICITY`).
pub const CHAIN_CONSTANTS = op_eip1559.Constants{
    .elasticity = 1,
    .denominator = 100_000_000,
    .denominator_canyon = 100_000_000,
};

/// Parameters encoded in both genesis headers.
pub const GENESIS_PARAMS = Params{ .denominator = 250, .elasticity = 6 };
/// `extraData` of both genesis headers.
pub const GENESIS_EXTRA_DATA = [_]u8{ 0x00, 0x00, 0x00, 0x00, 0xfa, 0x00, 0x00, 0x00, 0x06 };

/// Parameters `SystemConfig` held on both networks at Mainnet block `77_787_731`.
/// A `SystemConfig` update changes them without a hardfork; the header is authoritative.
pub const OBSERVED_JOVIAN_PARAMS = Params{ .denominator = 50, .elasticity = 1, .min_base_fee = 20_000_000 };
/// `extraData` of Mainnet block `77_787_731`.
pub const OBSERVED_JOVIAN_EXTRA_DATA = [_]u8{
    0x01, 0x00, 0x00, 0x00, 0x32, 0x00, 0x00, 0x00, 0x01,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x31, 0x2d, 0x00,
};

/// Decode and validate the `extraData` of an X Layer block produced at `timestamp`.
pub fn decodeExtraData(chain: XLayerChain, timestamp: u64, extra: []const u8) Error!Params {
    const spec = try chain.schedule().specAt(timestamp);
    // Every X Layer spec is Holocene or later, so parameters are always present.
    return (try op_eip1559.decodeExtraData(spec, extra)) orelse error.InvalidExtraDataLength;
}

/// Gas target of a block: `gas_limit / elasticity`.
pub fn gasTarget(gas_limit: u64, params: Params) Error!u64 {
    if (params.elasticity == 0) return error.ZeroElasticity;
    const target = gas_limit / params.elasticity;
    if (target == 0) return error.ZeroGasTarget;
    return target;
}

/// Base fee of the block at `child_timestamp` whose parent was produced at `parent_timestamp`.
pub fn nextBaseFee(
    chain: XLayerChain,
    parent_timestamp: u64,
    child_timestamp: u64,
    parent: Parent,
) Error!u256 {
    const schedule = chain.schedule();
    const parent_spec = try schedule.specAt(parent_timestamp);
    const child_spec = try schedule.specAt(child_timestamp);
    return op_eip1559.nextBaseFee(CHAIN_CONSTANTS, parent_spec, child_spec, parent);
}

/// Header validation: `child_base_fee` must equal the formula result exactly.
pub fn verifyBaseFee(
    chain: XLayerChain,
    parent_timestamp: u64,
    child_timestamp: u64,
    parent: Parent,
    child_base_fee: u256,
) Error!void {
    const expected = try nextBaseFee(chain, parent_timestamp, child_timestamp, parent);
    if (child_base_fee != expected) return error.BaseFeeMismatch;
}

const testing = std.testing;

test "X Layer Mainnet genesis and first-block base fees match the chain" {
    const genesis = hardforks.MAINNET;
    // Block 42,810,021 (genesis) -> 42,810,022.
    const from_genesis = Parent{
        .gas_limit = genesis.genesis_gas_limit,
        .gas_used = 0,
        .base_fee = genesis.genesis_base_fee,
        .extra_data = &GENESIS_EXTRA_DATA,
    };
    const ts = genesis.genesis_timestamp;
    try testing.expectEqual(@as(u256, 99_999_999), try nextBaseFee(.mainnet, ts, ts + 1, from_genesis));
    try verifyBaseFee(.mainnet, ts, ts + 1, from_genesis, 99_999_999);
    try testing.expectError(error.BaseFeeMismatch, verifyBaseFee(.mainnet, ts, ts + 1, from_genesis, 100_000_000));

    // Block 42,810,022 -> 42,810,023: denominator 100,000,000 freezes the base fee.
    const first_extra = [_]u8{ 0x00, 0x05, 0xf5, 0xe1, 0x00, 0x00, 0x00, 0x00, 0x01 };
    const first = Parent{
        .gas_limit = 50_000_000,
        .gas_used = 162_744,
        .base_fee = 99_999_999,
        .extra_data = &first_extra,
    };
    try testing.expectEqual(@as(u256, 99_999_999), try nextBaseFee(.mainnet, ts + 1, ts + 2, first));
    const decoded = try decodeExtraData(.mainnet, ts + 1, &first_extra);
    try testing.expectEqual(@as(u32, 100_000_000), decoded.denominator);
    try testing.expectEqual(@as(u32, 1), decoded.elasticity);
    try testing.expectEqual(@as(?u64, null), decoded.min_base_fee);
}

test "X Layer Mainnet Jovian blocks 77,787,729..77,787,731 hold the minimum base fee" {
    const blocks = [_]struct { ts: u64, used: u64, footprint: u64 }{
        .{ .ts = 1_796_556_765, .used = 3_019_004, .footprint = 3_255_600 },
        .{ .ts = 1_796_556_766, .used = 2_597_778, .footprint = 2_638_800 },
    };
    for (blocks) |block| {
        const parent = Parent{
            .gas_limit = 210_000_000,
            .gas_used = block.used,
            .blob_gas_used = block.footprint,
            .base_fee = 20_000_000,
            .extra_data = &OBSERVED_JOVIAN_EXTRA_DATA,
        };
        try verifyBaseFee(.mainnet, block.ts, block.ts + 1, parent, 20_000_000);
    }
    const decoded = try decodeExtraData(.mainnet, 1_796_556_767, &OBSERVED_JOVIAN_EXTRA_DATA);
    try testing.expectEqual(OBSERVED_JOVIAN_PARAMS, decoded);
    try testing.expectEqual(@as(u64, 210_000_000), try gasTarget(210_000_000, decoded));
}

test "X Layer Jovian meters the DA footprint and floors at the minimum base fee" {
    const ts = hardforks.MAINNET.jovian_time + 10;
    var parent = Parent{
        .gas_limit = 210_000_000,
        .gas_used = 1_000,
        .blob_gas_used = 210_000_000,
        .base_fee = 1_000_000_000,
        .extra_data = &OBSERVED_JOVIAN_EXTRA_DATA,
    };
    // Footprint equals the target: the base fee is unchanged although gasUsed is tiny.
    try testing.expectEqual(@as(u256, 1_000_000_000), try nextBaseFee(.mainnet, ts, ts + 1, parent));
    // Below target: -1/50 per fully empty block.
    parent.blob_gas_used = 0;
    parent.gas_used = 0;
    try testing.expectEqual(@as(u256, 980_000_000), try nextBaseFee(.mainnet, ts, ts + 1, parent));
    parent.base_fee = 20_100_000;
    try testing.expectEqual(@as(u256, 20_000_000), try nextBaseFee(.mainnet, ts, ts + 1, parent));
    parent.blob_gas_used = null;
    try testing.expectError(error.MissingBlobGasUsed, nextBaseFee(.mainnet, ts, ts + 1, parent));
}

test "X Layer extraData is validated against the spec at the block timestamp" {
    const genesis_ts = hardforks.MAINNET.genesis_timestamp;
    const jovian_ts = hardforks.MAINNET.jovian_time;
    try testing.expectEqual(GENESIS_PARAMS, try decodeExtraData(.mainnet, genesis_ts, &GENESIS_EXTRA_DATA));
    try testing.expectEqual(@as(u64, 8_333_333), try gasTarget(50_000_000, GENESIS_PARAMS));
    // An Isthmus-format header is rejected once Jovian is active, and the reverse.
    try testing.expectError(
        error.InvalidExtraDataLength,
        decodeExtraData(.mainnet, jovian_ts, &GENESIS_EXTRA_DATA),
    );
    try testing.expectError(
        error.InvalidExtraDataLength,
        decodeExtraData(.mainnet, jovian_ts - 1, &OBSERVED_JOVIAN_EXTRA_DATA),
    );
    try testing.expectError(
        error.PreOpStackTimestamp,
        decodeExtraData(.mainnet, genesis_ts - 1, &GENESIS_EXTRA_DATA),
    );
    try testing.expectError(error.ZeroElasticity, gasTarget(1, .{ .denominator = 1, .elasticity = 0 }));
    try testing.expectError(error.ZeroGasTarget, gasTarget(1, .{ .denominator = 1, .elasticity = 2 }));
    try testing.expectEqual(@as(u64, 1), CHAIN_CONSTANTS.elasticity);
    try testing.expectEqual(@as(u64, 100_000_000), CHAIN_CONSTANTS.denominatorFor(.ISTHMUS));
}
