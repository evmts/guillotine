//! HyperEVM dual-block architecture: small (fast) blocks and big (slow) blocks.
//!
//! Hyperliquid docs, "Dual-block architecture": "Fast block duration is set to 1 seconds with
//! a 3M gas limit. Slow block duration is set to 1 minute with a 30M gas limit." and "The two
//! block types are interleaved with a unique increasing sequence of EVM block numbers."
//!
//! Small blocks carried a 2,000,000 gas limit until block 18,024,706 on mainnet and
//! 36,182,865 on testnet (bisected from live headers); they carry 3,000,000 from then on.

const std = @import("std");
const hardforks = @import("hardforks.zig");

pub const HyperEvmChain = hardforks.HyperEvmChain;

pub const SMALL_BLOCK_GAS_LIMIT_INITIAL: u64 = 2_000_000;
pub const SMALL_BLOCK_GAS_LIMIT: u64 = 3_000_000;
pub const BIG_BLOCK_GAS_LIMIT: u64 = 30_000_000;
pub const SMALL_BLOCK_TIME_MS: u64 = 1_000;
pub const BIG_BLOCK_TIME_MS: u64 = 60_000;

/// The two HyperEVM block types. A user targets big blocks with the HyperCore action
/// `{"type": "evmUserModify", "usingBigBlocks": true}`.
pub const DualBlockKind = enum {
    small,
    big,

    pub const ALL = [_]DualBlockKind{ .small, .big };

    pub fn slug(self: DualBlockKind) []const u8 {
        return switch (self) {
            .small => "small",
            .big => "big",
        };
    }

    /// Block gas limit of this kind at `block_number` on `chain`.
    pub fn gasLimit(self: DualBlockKind, chain: HyperEvmChain, block_number: u64) u64 {
        return switch (self) {
            .big => BIG_BLOCK_GAS_LIMIT,
            .small => if (block_number >= chain.schedule().small_block_3m)
                SMALL_BLOCK_GAS_LIMIT
            else
                SMALL_BLOCK_GAS_LIMIT_INITIAL,
        };
    }

    /// Current (tip) block gas limit of this kind.
    pub fn tipGasLimit(self: DualBlockKind) u64 {
        return switch (self) {
            .small => SMALL_BLOCK_GAS_LIMIT,
            .big => BIG_BLOCK_GAS_LIMIT,
        };
    }

    pub fn blockTimeMs(self: DualBlockKind) u64 {
        return switch (self) {
            .small => SMALL_BLOCK_TIME_MS,
            .big => BIG_BLOCK_TIME_MS,
        };
    }

    /// Classify a header by its gas limit. Returns null for a limit no HyperEVM block uses.
    pub fn fromGasLimit(gas_limit: u64) ?DualBlockKind {
        return switch (gas_limit) {
            SMALL_BLOCK_GAS_LIMIT_INITIAL, SMALL_BLOCK_GAS_LIMIT => .small,
            BIG_BLOCK_GAS_LIMIT => .big,
            else => null,
        };
    }
};

pub const HeaderError = error{ UnknownBlockKind, GasLimitMismatch, GasUsedExceedsLimit };

/// Check a header's gas limit and gas used against the dual-block rules at its height.
pub fn verifyHeaderGas(
    chain: HyperEvmChain,
    block_number: u64,
    gas_limit: u64,
    gas_used: u64,
) HeaderError!DualBlockKind {
    const kind = DualBlockKind.fromGasLimit(gas_limit) orelse return error.UnknownBlockKind;
    if (kind.gasLimit(chain, block_number) != gas_limit) return error.GasLimitMismatch;
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    return kind;
}

const testing = std.testing;

test "HyperEvm DualBlockKind gas limits: small 2M then 3M, big 30M" {
    try testing.expectEqual(@typeInfo(DualBlockKind).@"enum".field_names.len, DualBlockKind.ALL.len);
    try testing.expectEqual(@as(u64, 2_000_000), DualBlockKind.small.gasLimit(.mainnet, 18_024_705));
    try testing.expectEqual(@as(u64, 3_000_000), DualBlockKind.small.gasLimit(.mainnet, 18_024_706));
    try testing.expectEqual(@as(u64, 2_000_000), DualBlockKind.small.gasLimit(.testnet, 36_182_864));
    try testing.expectEqual(@as(u64, 3_000_000), DualBlockKind.small.gasLimit(.testnet, 36_182_865));
    try testing.expectEqual(@as(u64, 30_000_000), DualBlockKind.big.gasLimit(.mainnet, 0));
    try testing.expectEqual(@as(u64, 30_000_000), DualBlockKind.big.gasLimit(.mainnet, 60_000_000));
    try testing.expectEqual(@as(u64, 3_000_000), DualBlockKind.small.tipGasLimit());
    try testing.expectEqual(@as(u64, 1_000), DualBlockKind.small.blockTimeMs());
    try testing.expectEqual(@as(u64, 60_000), DualBlockKind.big.blockTimeMs());
}

test "HyperEvm verifyHeaderGas classifies live header shapes and rejects foreign limits" {
    try testing.expectEqual(DualBlockKind.small, try verifyHeaderGas(.mainnet, 53_151_056, 3_000_000, 1_687_989));
    try testing.expectEqual(DualBlockKind.big, try verifyHeaderGas(.mainnet, 53_151_066, 30_000_000, 3_137_602));
    try testing.expectEqual(DualBlockKind.small, try verifyHeaderGas(.mainnet, 1_048_576, 2_000_000, 633_121));
    try testing.expectError(error.GasLimitMismatch, verifyHeaderGas(.mainnet, 1_048_576, 3_000_000, 0));
    try testing.expectError(error.GasLimitMismatch, verifyHeaderGas(.mainnet, 53_151_056, 2_000_000, 0));
    try testing.expectError(error.UnknownBlockKind, verifyHeaderGas(.mainnet, 1, 36_000_000, 0));
    try testing.expectError(error.GasUsedExceedsLimit, verifyHeaderGas(.mainnet, 53_151_056, 3_000_000, 3_000_001));
}
