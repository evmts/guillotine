//! OP Mainnet EIP-1559 base fee for the next block.
//!
//! Owned by the `chains` package module. Binds the chain constants of `config.zig`
//! and the timestamp schedule of `hardforks.zig` to the op-geth port in
//! `src/layer2/optimism/eip1559.zig`:
//!
//! | Parent spec | denominator, elasticity          | gas metered                 | floor      |
//! |-------------|----------------------------------|-----------------------------|------------|
//! | < Canyon    | 50, 6                            | gasUsed                     | none       |
//! | < Holocene  | 250, 6 (by the child timestamp)  | gasUsed                     | none       |
//! | Holocene+   | parent `extraData` v0            | gasUsed                     | none       |
//! | Jovian+     | parent `extraData` v1            | max(gasUsed, blobGasUsed)   | minBaseFee |

const std = @import("std");
const evm = @import("evm");

const op = evm.chains.op_mainnet;
const optimism = evm.layer2.optimism;
const precompiles = @import("precompiles.zig");

pub const OpChain = op.OpChain;
pub const OpFork = op.OpFork;
pub const Constants = optimism.eip1559.Constants;
pub const Params = optimism.eip1559.Params;
pub const ParentHeader = optimism.eip1559.Parent;
pub const Error = optimism.eip1559.Error || op.hardforks.ScheduleError;

pub const decodeExtraData = optimism.eip1559.decodeExtraData;
pub const encodeExtraData = optimism.eip1559.encodeExtraData;
pub const JOVIAN_EXTRA_DATA_LEN = optimism.eip1559.JOVIAN_EXTRA_DATA_LEN;

/// Chain constants of `chain` in the shape `src/layer2/optimism/eip1559.zig` takes.
pub fn constants(chain: OpChain) Constants {
    const c = op.config.eip1559Constants(chain);
    return .{ .elasticity = c.elasticity, .denominator = c.denominator, .denominator_canyon = c.denominator_canyon };
}

/// Base fee of the block following `parent`, given both forks.
pub fn nextBaseFee(chain: OpChain, parent_fork: OpFork, child_fork: OpFork, parent: ParentHeader) Error!u256 {
    return optimism.eip1559.nextBaseFee(
        constants(chain),
        precompiles.opSpecId(parent_fork),
        precompiles.opSpecId(child_fork),
        parent,
    );
}

/// Base fee of the block at `child_timestamp` following `parent` at `parent_timestamp`.
/// Fails closed before genesis and from Karst on.
pub fn nextBaseFeeAt(chain: OpChain, parent_timestamp: u64, child_timestamp: u64, parent: ParentHeader) Error!u256 {
    const schedule = chain.schedule();
    const parent_fork = try schedule.specAt(parent_timestamp);
    const child_fork = try schedule.specAt(child_timestamp);
    return nextBaseFee(chain, parent_fork, child_fork, parent);
}

/// Gas target of a block: `gas_limit / elasticity`.
pub fn gasTarget(gas_limit: u64, elasticity: u64) error{ZeroElasticity}!u64 {
    if (elasticity == 0) return error.ZeroElasticity;
    return gas_limit / elasticity;
}

const testing = std.testing;

/// OP Mainnet header 147,200,612 (timestamp 1,770,000,001), from https://mainnet.optimism.io.
const REAL_PARENT_EXTRA = [_]u8{ 0x01, 0, 0, 0, 0xfa, 0, 0, 0, 0x02, 0, 0, 0, 0, 0, 0, 0, 0 };
const REAL_PARENT = ParentHeader{
    .gas_limit = 40_000_000,
    .gas_used = 13_431_042,
    .blob_gas_used = 1_909_200,
    .base_fee = 20_141,
    .extra_data = &REAL_PARENT_EXTRA,
};

test "OP Mainnet block 147200613 base fee follows from header 147200612" {
    const params = (try decodeExtraData(.JOVIAN, &REAL_PARENT_EXTRA)).?;
    try testing.expectEqual(@as(u32, 250), params.denominator);
    try testing.expectEqual(@as(u32, 2), params.elasticity);
    try testing.expectEqual(@as(u64, 0), params.min_base_fee.?);
    try testing.expectEqual(@as(u64, 20_000_000), try gasTarget(REAL_PARENT.gas_limit, params.elasticity));
    // Header 147,200,613: baseFeePerGas 0x4e93.
    try testing.expectEqual(@as(u256, 20_115), try nextBaseFeeAt(.mainnet, 1_770_000_001, 1_770_000_003, REAL_PARENT));
    try testing.expectEqual(@as(u256, 20_115), try nextBaseFee(.mainnet, .JOVIAN, .JOVIAN, REAL_PARENT));
}

test "pre-Holocene blocks use the chain constants and the Canyon denominator of the child" {
    const parent = ParentHeader{ .gas_limit = 30_000_000, .gas_used = 10_000_000, .base_fee = 1_000_000_000 };
    for (OpChain.ALL) |chain| {
        const s = chain.schedule();
        // Target 5,000,000 (elasticity 6): +100% of target over denominator 50, then 250.
        try testing.expectEqual(@as(u256, 1_020_000_000), try nextBaseFeeAt(chain, s.regolith, s.regolith + 2, parent));
        try testing.expectEqual(@as(u256, 1_004_000_000), try nextBaseFeeAt(chain, s.canyon - 1, s.canyon + 1, parent));
        try testing.expectEqual(@as(u256, 1_004_000_000), try nextBaseFeeAt(chain, s.fjord, s.fjord + 2, parent));
    }
    try testing.expectEqual(@as(u64, 250), constants(.mainnet).denominatorFor(.CANYON));
    try testing.expectEqual(@as(u64, 50), constants(.sepolia).denominatorFor(.REGOLITH));
}

test "Jovian floors the base fee at the parent minBaseFee and meters the DA footprint" {
    var extra = REAL_PARENT_EXTRA;
    std.mem.writeInt(u64, extra[9..17], 25_000, .big);
    var parent = REAL_PARENT;
    parent.extra_data = &extra;
    try testing.expectEqual(@as(u256, 25_000), try nextBaseFee(.mainnet, .JOVIAN, .JOVIAN, parent));
    // A DA footprint above gasUsed is the metered gas: 30,000,000 is 150% of the target.
    parent.extra_data = &REAL_PARENT_EXTRA;
    parent.blob_gas_used = 30_000_000;
    try testing.expectEqual(@as(u256, 20_141 + 40), try nextBaseFee(.mainnet, .JOVIAN, .JOVIAN, parent));
    parent.blob_gas_used = null;
    try testing.expectError(error.MissingBlobGasUsed, nextBaseFee(.mainnet, .JOVIAN, .JOVIAN, parent));
}

test "nextBaseFeeAt fails closed outside the modeled schedule" {
    const s = OpChain.mainnet.schedule();
    try testing.expectError(
        error.BeforeGenesis,
        nextBaseFeeAt(.mainnet, s.genesis_time - 2, s.genesis_time, REAL_PARENT),
    );
    try testing.expectError(
        error.UnmodeledOpUpgrade,
        nextBaseFeeAt(.mainnet, s.karst.? - 1, s.karst.? + 1, REAL_PARENT),
    );
    try testing.expectError(error.ZeroElasticity, gasTarget(40_000_000, 0));
    try testing.expectError(error.InvalidExtraDataLength, nextBaseFee(.mainnet, .HOLOCENE, .HOLOCENE, REAL_PARENT));
}
