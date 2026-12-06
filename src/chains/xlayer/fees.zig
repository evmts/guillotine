//! X Layer fee settlement in native OKB: L2 execution fee, L1 data fee, operator fee.
//!
//! Mirrors `op-revm` 20.0.0 (`handler.rs`, `l1block.rs`), which `okx/xlayer-reth`
//! runs unmodified. Every amount is wei of OKB, the native 18-decimal gas asset:
//!
//!   upfront  = gas_limit * price + L1 data fee + operator_fee(gas_limit)
//!   SequencerFeeVault += gas_used * (price - base_fee)
//!   BaseFeeVault      += gas_used * base_fee
//!   L1FeeVault        += L1 data fee
//!   OperatorFeeVault  += operator_fee(gas_used)
//!   sender refund      = upfront - the four credits
//!
//! X Layer has no token-ratio term: unlike Mantle, the protocol applies no OKB/ETH
//! price factor to the L1 data fee. The fee is the stock Fjord formula over the
//! `L1Block` scalars, which the operator sets in OKB terms. Both networks held all
//! four scalars at zero when sampled (`OBSERVED`), so the L1 data fee and operator
//! fee were zero and only the 400 gas/byte Jovian DA footprint scalar was set.

const std = @import("std");
const op_fees = @import("../../layer2/base/fees.zig");
const op_constants = @import("../../layer2/optimism/constants.zig");
const hardforks = @import("hardforks.zig");
const system_contracts = @import("system_contracts.zig");

pub const OpSpecId = hardforks.OpSpecId;
pub const L1BlockInfo = op_fees.L1BlockInfo;
pub const FeeError = op_fees.FeeError || error{FeeOverflow};

/// One `L1Block` storage write.
pub const SlotWrite = struct { slot: u256, value: u256 };

/// Fee inputs the L1 attributes deposit stores in `L1Block` each block.
pub const L1FeeParams = struct {
    /// L1 origin base fee in wei (slot 1).
    l1_base_fee: u64 = 0,
    /// L1 origin blob base fee in wei (slot 7).
    l1_blob_base_fee: u64 = 0,
    /// `baseFeeScalar` (slot 3, bytes 16..20).
    base_fee_scalar: u32 = 0,
    /// `blobBaseFeeScalar` (slot 3, bytes 20..24).
    blob_base_fee_scalar: u32 = 0,
    /// `operatorFeeScalar` (slot 8, bytes 20..24).
    operator_fee_scalar: u32 = 0,
    /// `operatorFeeConstant` in wei (slot 8, bytes 24..32).
    operator_fee_constant: u64 = 0,
    /// Jovian `daFootprintGasScalar` (slot 8, bytes 18..20).
    da_footprint_gas_scalar: u16 = op_constants.DA_FOOTPRINT_GAS_SCALAR_DEFAULT,

    /// `L1Block` storage of X Layer Mainnet at block `77_787_731`.
    pub const OBSERVED = L1FeeParams{
        .l1_base_fee = 176_631_838,
        .l1_blob_base_fee = 8_281_083,
    };

    /// The storage slots these parameters occupy, as the L1 attributes deposit writes them.
    pub fn slots(self: L1FeeParams) [4]SlotWrite {
        const scalars = (@as(u256, self.base_fee_scalar) << 96) | (@as(u256, self.blob_base_fee_scalar) << 64);
        const operator = (@as(u256, self.da_footprint_gas_scalar) << 96) |
            (@as(u256, self.operator_fee_scalar) << 64) | self.operator_fee_constant;
        return .{
            .{ .slot = op_constants.L1_BASE_FEE_SLOT, .value = self.l1_base_fee },
            .{ .slot = op_constants.ECOTONE_L1_FEE_SCALARS_SLOT, .value = scalars },
            .{ .slot = op_constants.ECOTONE_L1_BLOB_BASE_FEE_SLOT, .value = self.l1_blob_base_fee },
            .{ .slot = op_constants.OPERATOR_FEE_SCALARS_SLOT, .value = operator },
        };
    }

    /// The `L1BlockInfo` that `L1BlockInfo.tryFetch` decodes from `slots()` under `spec`.
    pub fn toL1BlockInfo(self: L1FeeParams, spec: OpSpecId, l2_block: u64) L1BlockInfo {
        var info = L1BlockInfo.empty();
        info.l2_block = l2_block;
        info.l1_base_fee = self.l1_base_fee;
        info.l1_base_fee_scalar = self.base_fee_scalar;
        info.l1_blob_base_fee = self.l1_blob_base_fee;
        info.l1_blob_base_fee_scalar = self.blob_base_fee_scalar;
        info.empty_ecotone_scalars = self.base_fee_scalar == 0 and self.blob_base_fee_scalar == 0;
        // Slots 5 and 6 are unused on X Layer, so the Bedrock overhead reads as zero.
        if (info.empty_ecotone_scalars) info.l1_fee_overhead = 0;
        info.operator_fee_scalar = self.operator_fee_scalar;
        info.operator_fee_constant = self.operator_fee_constant;
        if (spec.isAtLeast(.JOVIAN)) info.da_footprint_gas_scalar = self.da_footprint_gas_scalar;
        return info;
    }
};

/// Exact OKB distribution of one user transaction.
pub const Settlement = struct {
    /// Debited from the sender before execution.
    upfront: u256,
    sequencer_fee_vault: u256,
    base_fee_vault: u256,
    l1_fee_vault: u256,
    operator_fee_vault: u256,
    sender_refund: u256,

    /// Sum of the four vault credits: the fee the sender finally pays. Cannot overflow
    /// for a value returned by `settle`, which bounds it by `upfront`.
    pub fn totalFee(self: Settlement) u256 {
        return self.sequencer_fee_vault + self.base_fee_vault + self.l1_fee_vault + self.operator_fee_vault;
    }
};

/// Settle a non-deposit transaction. Deposits (`0x7e`) pay nothing and settle to zero.
pub fn settle(
    info: L1BlockInfo,
    spec: OpSpecId,
    envelope: []const u8,
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    effective_gas_price: u256,
) FeeError!Settlement {
    var attributes = info;
    attributes.clearTxL1Cost();
    const credits = try op_fees.settle(
        &attributes,
        spec,
        envelope,
        gas_limit,
        gas_used,
        base_fee,
        effective_gas_price,
    );
    const total = try sum(&.{
        credits.sequencer_fee_vault,
        credits.base_fee_vault,
        credits.l1_fee_vault,
        credits.operator_fee_vault,
    });
    return .{
        .upfront = try sum(&.{ total, credits.caller_refund }),
        .sequencer_fee_vault = credits.sequencer_fee_vault,
        .base_fee_vault = credits.base_fee_vault,
        .l1_fee_vault = credits.l1_fee_vault,
        .operator_fee_vault = credits.operator_fee_vault,
        .sender_refund = credits.caller_refund,
    };
}

fn sum(values: []const u256) error{FeeOverflow}!u256 {
    var total: u256 = 0;
    for (values) |value| {
        total = std.math.add(u256, total, value) catch return error.FeeOverflow;
    }
    return total;
}

/// Jovian DA footprint of one EIP-2718 transaction: `estimatedSize * daFootprintGasScalar`.
/// Summed per block into the header's `blobGasUsed`; zero for deposits and before Jovian.
pub fn daFootprint(info: L1BlockInfo, spec: OpSpecId, envelope: []const u8) u64 {
    if (spec.isBefore(.JOVIAN)) return 0;
    return op_fees.txDaFootprint(envelope, info.da_footprint_gas_scalar orelse 0);
}

/// Vault that receives each component, in `Settlement` field order.
pub const VAULTS = system_contracts.FEE_VAULTS;

const testing = std.testing;

const TX = [_]u8{0x02} ++ @as([199]u8, @splat(0x5a));

test "X Layer observed L1Block parameters charge no L1 data fee or operator fee" {
    for (hardforks.SUPPORTED) |spec| {
        const info = L1FeeParams.OBSERVED.toL1BlockInfo(spec, 77_787_731);
        const s = try settle(info, spec, &TX, 100_000, 21_000, 20_000_000, 25_000_000);
        try testing.expectEqual(@as(u256, 0), s.l1_fee_vault);
        try testing.expectEqual(@as(u256, 0), s.operator_fee_vault);
        try testing.expectEqual(@as(u256, 21_000 * 20_000_000), s.base_fee_vault);
        try testing.expectEqual(@as(u256, 21_000 * 5_000_000), s.sequencer_fee_vault);
        try testing.expectEqual(@as(u256, 79_000 * 25_000_000), s.sender_refund);
        try testing.expectEqual(@as(u256, 100_000 * 25_000_000), s.upfront);
        try testing.expectEqual(s.upfront, s.totalFee() + s.sender_refund);
    }
    const jovian = L1FeeParams.OBSERVED.toL1BlockInfo(.JOVIAN, 1);
    // 200 repeated bytes compress below the 100-byte minimum estimate: 100 * 400 gas.
    try testing.expectEqual(@as(u64, 40_000), daFootprint(jovian, .JOVIAN, &TX));
    try testing.expectEqual(@as(u64, 0), daFootprint(jovian, .ISTHMUS, &TX));
    try testing.expectEqual(@as(u64, 0), daFootprint(jovian, .JOVIAN, &[_]u8{ 0x7e, 1, 2, 3 }));
}

test "X Layer L1 data fee and operator fee follow the Fjord and Isthmus/Jovian formulas" {
    const params = L1FeeParams{
        .l1_base_fee = 1_000_000_000,
        .l1_blob_base_fee = 3,
        .base_fee_scalar = 5_000,
        .blob_base_fee_scalar = 700_000,
        .operator_fee_scalar = 2_000,
        .operator_fee_constant = 11,
    };
    // estimatedSize is the 100e6 minimum; l1FeeScaled = 1e9*16*5000 + 3*700000.
    const scaled: u256 = 1_000_000_000 * 16 * 5_000 + 3 * 700_000;
    const l1_fee = 100_000_000 * scaled / 1_000_000_000_000;

    const isthmus = try settle(params.toL1BlockInfo(.ISTHMUS, 1), .ISTHMUS, &TX, 90_000, 60_000, 100, 130);
    try testing.expectEqual(l1_fee, isthmus.l1_fee_vault);
    try testing.expectEqual(@as(u256, 60_000 * 2_000 / 1_000_000 + 11), isthmus.operator_fee_vault);
    try testing.expectEqual(@as(u256, 90_000 * 130) + l1_fee + (90_000 * 2_000 / 1_000_000 + 11), isthmus.upfront);
    try testing.expectEqual(isthmus.upfront, isthmus.totalFee() + isthmus.sender_refund);

    const jovian = try settle(params.toL1BlockInfo(.JOVIAN, 1), .JOVIAN, &TX, 90_000, 60_000, 100, 130);
    try testing.expectEqual(l1_fee, jovian.l1_fee_vault);
    try testing.expectEqual(@as(u256, 60_000 * 2_000 * 100 + 11), jovian.operator_fee_vault);
    try testing.expectEqual(@as(u256, 30_000 * 130 + 30_000 * 2_000 * 100), jovian.sender_refund);
    try testing.expectEqual(jovian.upfront, jovian.totalFee() + jovian.sender_refund);

    try testing.expectError(error.GasUsedExceedsGasLimit, settle(
        params.toL1BlockInfo(.JOVIAN, 1),
        .JOVIAN,
        &TX,
        10,
        11,
        100,
        130,
    ));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(
        params.toL1BlockInfo(.JOVIAN, 1),
        .JOVIAN,
        &TX,
        10,
        5,
        100,
        99,
    ));
}

test "X Layer L1FeeParams slots decode back through L1BlockInfo.tryFetch" {
    const l1_block_info = @import("../../layer2/optimism/l1_block_info.zig");
    const params = L1FeeParams{
        .l1_base_fee = 176_631_838,
        .l1_blob_base_fee = 8_281_083,
        .base_fee_scalar = 0xdead_beef,
        .blob_base_fee_scalar = 0x0102_0304,
        .operator_fee_scalar = 0x0a0b_0c0d,
        .operator_fee_constant = 0x1122_3344_5566_7788,
        .da_footprint_gas_scalar = 400,
    };
    var db = l1_block_info.MockDatabase.init(testing.allocator);
    defer db.deinit();
    for (params.slots()) |write| {
        try db.setStorage(system_contracts.L1_BLOCK.bytes, write.slot, write.value);
    }
    for (hardforks.SUPPORTED) |spec| {
        const fetched = try L1BlockInfo.tryFetch(l1_block_info.MockDatabase, &db, 9, spec);
        try testing.expectEqual(params.toL1BlockInfo(spec, 9), fetched);
    }
    // The observed Mainnet slot 8 is the DA footprint scalar alone: 0x0190 << 96.
    const observed = L1FeeParams.OBSERVED.slots();
    try testing.expectEqual(@as(u256, 0), observed[1].value);
    try testing.expectEqual(@as(u256, 0x0190) << 96, observed[3].value);
    try testing.expectEqual(system_contracts.FEE_VAULTS.len, VAULTS.len);
}
