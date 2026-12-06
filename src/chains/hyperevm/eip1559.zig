//! HyperEVM EIP-1559 base fee: one fee track per `DualBlockKind`, floored at 0.1 gwei.
//!
//! Verified against live headers (`eth_getBlockByNumber` on `rpc.hyperliquid.xyz/evm`, 148/148
//! blocks in each of three windows at heights 1,000,000, 20,000,000 and 53,151,056):
//!
//!   child.base_fee == max(MIN_BASE_FEE, eip1559(parent of the SAME block kind))
//!
//! with the Ethereum parameters (elasticity 2, change denominator 8). Idle blocks sit at
//! exactly `0x5f5e100` = 100,000,000 wei, and `eth_bigBlockGasPrice` reports the big-block
//! track independently of `eth_gasPrice`.

const std = @import("std");
const dual_block = @import("dual_block.zig");

pub const DualBlockKind = dual_block.DualBlockKind;

/// Base fee floor and genesis base fee of both tracks (0.1 gwei).
pub const MIN_BASE_FEE: u256 = 100_000_000;
pub const INITIAL_BASE_FEE: u256 = MIN_BASE_FEE;
pub const ELASTICITY_MULTIPLIER: u64 = 2;
pub const BASE_FEE_CHANGE_DENOMINATOR: u64 = 8;

/// Header fields of the most recent block of one kind.
pub const ParentHeader = struct {
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
};

pub const BaseFeeError = error{
    ZeroGasTarget,
    BaseFeeOverflow,
    BaseFeeMismatch,
};

fn mulDivU256(a: u256, b: u64, div1: u64, div2: u64) BaseFeeError!u256 {
    const wide: u512 = @as(u512, a) * @as(u512, b);
    const quotient = wide / @as(u512, div1) / @as(u512, div2);
    return std.math.cast(u256, quotient) orelse error.BaseFeeOverflow;
}

/// Unfloored EIP-1559 successor of `parent` (elasticity 2, denominator 8).
pub fn calcUnflooredBaseFee(parent: ParentHeader) BaseFeeError!u256 {
    const target = parent.gas_limit / ELASTICITY_MULTIPLIER;
    if (target == 0) return error.ZeroGasTarget;
    if (parent.gas_used == target) return parent.base_fee;
    if (parent.gas_used > target) {
        const raw = try mulDivU256(parent.base_fee, parent.gas_used - target, target, BASE_FEE_CHANGE_DENOMINATOR);
        const delta: u256 = if (raw == 0) 1 else raw;
        return std.math.add(u256, parent.base_fee, delta) catch error.BaseFeeOverflow;
    }
    const delta = try mulDivU256(parent.base_fee, target - parent.gas_used, target, BASE_FEE_CHANGE_DENOMINATOR);
    return parent.base_fee -| delta;
}

/// Base fee of the next block of the same kind as `parent`.
pub fn calcBaseFee(parent: ParentHeader) BaseFeeError!u256 {
    return @max(MIN_BASE_FEE, try calcUnflooredBaseFee(parent));
}

/// Verify `child_base_fee` against the same-kind `parent`.
pub fn verifyBaseFee(parent: ParentHeader, child_base_fee: u256) BaseFeeError!void {
    if (child_base_fee != try calcBaseFee(parent)) return error.BaseFeeMismatch;
}

/// The two independent base fee tracks of the interleaved block sequence.
pub const BaseFeeTracks = struct {
    small: ?ParentHeader = null,
    big: ?ParentHeader = null,

    fn parentOf(self: BaseFeeTracks, kind: DualBlockKind) ?ParentHeader {
        return switch (kind) {
            .small => self.small,
            .big => self.big,
        };
    }

    /// Base fee the next block of `kind` must carry.
    pub fn next(self: BaseFeeTracks, kind: DualBlockKind) BaseFeeError!u256 {
        const parent = self.parentOf(kind) orelse return INITIAL_BASE_FEE;
        return calcBaseFee(parent);
    }

    /// Verify and append a sealed block of `kind` to its track.
    pub fn accept(self: *BaseFeeTracks, kind: DualBlockKind, header: ParentHeader) BaseFeeError!void {
        if (header.base_fee != try self.next(kind)) return error.BaseFeeMismatch;
        switch (kind) {
            .small => self.small = header,
            .big => self.big = header,
        }
    }
};

const testing = std.testing;

test "HyperEvm base fee matches live mainnet small-block headers" {
    // Blocks 53,151,015 -> 53,151,018 (eth_feeHistory, gasUsedRatio 0.67283 then 0.2520506..).
    const first = ParentHeader{ .gas_limit = 3_000_000, .gas_used = 2_018_490, .base_fee = 0xb1f3dc5 };
    try testing.expectEqual(@as(u256, 0xb9a4372), try calcBaseFee(first));
    const second = ParentHeader{ .gas_limit = 3_000_000, .gas_used = 756_152, .base_fee = 0xb9a4372 };
    try testing.expectEqual(@as(u256, 0xae2250f), try calcBaseFee(second));
    try verifyBaseFee(second, 0xae2250f);
    try testing.expectError(error.BaseFeeMismatch, verifyBaseFee(second, 0xae2250f + 1));
}

test "HyperEvm base fee floors at 0.1 gwei and rises by at least 1 wei" {
    const idle = ParentHeader{ .gas_limit = 2_000_000, .gas_used = 0, .base_fee = MIN_BASE_FEE };
    try testing.expectEqual(@as(u256, 87_500_000), try calcUnflooredBaseFee(idle));
    try testing.expectEqual(MIN_BASE_FEE, try calcBaseFee(idle));

    const full = ParentHeader{ .gas_limit = 30_000_000, .gas_used = 30_000_000, .base_fee = MIN_BASE_FEE };
    try testing.expectEqual(@as(u256, 112_500_000), try calcBaseFee(full));

    const tiny = ParentHeader{ .gas_limit = 3_000_000, .gas_used = 1_500_001, .base_fee = 3 };
    try testing.expectEqual(@as(u256, 4), try calcUnflooredBaseFee(tiny));
    try testing.expectError(error.ZeroGasTarget, calcBaseFee(.{ .gas_limit = 1, .gas_used = 0, .base_fee = 1 }));
}

test "HyperEvm BaseFeeTracks keeps small and big block fees independent" {
    var tracks = BaseFeeTracks{};
    try testing.expectEqual(INITIAL_BASE_FEE, try tracks.next(.small));
    try testing.expectEqual(INITIAL_BASE_FEE, try tracks.next(.big));

    try tracks.accept(.small, .{ .gas_limit = 3_000_000, .gas_used = 3_000_000, .base_fee = MIN_BASE_FEE });
    try testing.expectEqual(@as(u256, 112_500_000), try tracks.next(.small));
    try testing.expectEqual(INITIAL_BASE_FEE, try tracks.next(.big));

    try tracks.accept(.big, .{ .gas_limit = 30_000_000, .gas_used = 26_420, .base_fee = MIN_BASE_FEE });
    try testing.expectEqual(MIN_BASE_FEE, try tracks.next(.big));
    try testing.expectError(error.BaseFeeMismatch, tracks.accept(.small, .{
        .gas_limit = 3_000_000,
        .gas_used = 0,
        .base_fee = MIN_BASE_FEE,
    }));
}
