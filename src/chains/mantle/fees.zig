//! Mantle L2 data-availability fee pricing across Limb and Arsia upgrades.
const std = @import("std");

test "Mantle rounds after conversion before Arsia, before conversion at Arsia" {
    var prices = Prices{ .base = 1, .scalar = 50_000, .ratio = 10 };
    try std.testing.expectEqual(@as(u256, 8), try prices.dataFee(.limb, &.{2}));
    try std.testing.expectEqual(@as(u256, 8), try prices.dataFee(.arsia, &.{2}));
    prices.base_scalar = 999;
    try std.testing.expectEqual(@as(u256, 10), try prices.dataFee(.arsia, &.{2}));
}

const Fork = @import("hardforks.zig").Fork;
const op = @import("../../layer2/optimism/l1_block_info.zig");
const slots = @import("../../layer2/optimism/constants.zig");
const system = @import("system_contracts.zig");

pub const Prices = struct {
    ratio: u256 = 0,
    base: u256 = 0,
    overhead: u256 = 0,
    scalar: u256 = 0,
    blob: u256 = 0,
    base_scalar: u32 = 0,
    blob_scalar: u32 = 0,
    operator_scalar: u32 = 0,
    operator_constant: u64 = 0,

    pub fn read(db: anytype, fork: Fork) !Prices {
        const addr = system.L1_BLOCK.bytes;
        var p = Prices{
            .ratio = try db.get_storage(system.ORACLE.bytes, system.TOKEN_RATIO_SLOT),
            .base = try db.get_storage(addr, slots.L1_BASE_FEE_SLOT),
        };
        if (fork == .arsia) {
            const packed_fee = try db.get_storage(addr, slots.ECOTONE_L1_FEE_SCALARS_SLOT);
            p.base_scalar = @truncate(packed_fee >> 96);
            p.blob_scalar = @truncate(packed_fee >> 64);
            p.blob = try db.get_storage(addr, slots.ECOTONE_L1_BLOB_BASE_FEE_SLOT);
            const operator = try db.get_storage(addr, slots.OPERATOR_FEE_SCALARS_SLOT);
            p.operator_scalar = @truncate(operator >> 64);
            p.operator_constant = @truncate(operator);
        }
        if (!p.fjord(fork)) {
            p.overhead = try db.get_storage(addr, slots.L1_OVERHEAD_SLOT);
            p.scalar = try db.get_storage(addr, slots.L1_SCALAR_SLOT);
        }
        return p;
    }

    pub fn fjord(p: Prices, fork: Fork) bool {
        return fork == .arsia and (p.blob != 0 or p.base_scalar != 0 or p.blob_scalar != 0);
    }

    /// Input is the signed EIP-2718 envelope, including signature and type.
    pub fn dataFee(p: Prices, fork: Fork, encoded: []const u8) !u256 {
        if (encoded.len == 0) return error.EmptyEnvelope;
        if (encoded[0] == 0x7e or p.ratio == 0) return 0;
        if (p.fjord(fork)) {
            const price = @as(u512, p.base) * p.base_scalar * 16 + @as(u512, p.blob) * p.blob_scalar;
            const eth = price * op.estimatedSizeFjord(encoded) / 1_000_000_000_000;
            const wei = std.math.cast(u256, eth) orelse return error.FeeOverflow;
            return std.math.mul(u256, wei, p.ratio) catch error.FeeOverflow;
        }
        if (p.scalar == 0 or p.base == 0) return 0;
        const gas = @as(u512, p.overhead) + op.dataGas(encoded, .REGOLITH);
        // Once a nonzero product exceeds 512 bits, dividing by 1e6 cannot fit it into u256.
        const eth = try std.math.mul(u512, gas, p.base);
        const scaled = try std.math.mul(u512, eth, p.scalar);
        const mnt = try std.math.mul(u512, scaled, p.ratio);
        return std.math.cast(u256, mnt / 1_000_000) orelse error.FeeOverflow;
    }

    pub fn operatorFee(p: Prices, gas: u64) u256 {
        return @as(u256, gas) * p.operator_scalar * 100 + p.operator_constant;
    }
};

/// Pre-Arsia gas units in the transaction differ from gas units passed to the frame.
pub const LegacyGas = struct {
    ratio: u64 = 1,
    l1: u64 = 0,

    pub fn budget(g: LegacyGas, limit: u64, intrinsic: u64, floor: u64) !u64 {
        const charge = intrinsic *% g.ratio;
        if (charge > limit or floor *% g.ratio > limit) return error.IntrinsicGasTooLow;
        if (g.l1 > limit - charge) return error.InsufficientGasForL1Cost;
        const left = limit - charge - g.l1;
        return left / @max(1, g.ratio);
    }

    pub fn used(g: LegacyGas, fork: Fork, limit: u64, left: u64, refund: u64, floor: u64) u64 {
        const divisor = if (fork == .skadi or fork == .limb) @max(1, g.ratio) else 1;
        const capped = @min(refund, (limit / divisor -% left) / 5);
        return @max(limit -% ((left +% capped) *% g.ratio), floor *% g.ratio);
    }
};

test "Mantle historical receipt includes L1 gas, rounding remainder and fork-specific refund" {
    const gas = LegacyGas{ .ratio = 10, .l1 = 3 };
    const left = try gas.budget(310_007, 21_000, 0);
    try std.testing.expectEqual(@as(u64, 10_000), left);
    try std.testing.expectEqual(@as(u64, 210_007), gas.used(.limb, 310_007, left, 0, 0));
    try std.testing.expectEqual(@as(u64, 168_007), gas.used(.limb, 310_007, left, 50_000, 0));
}
