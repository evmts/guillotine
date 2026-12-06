//! World Chain fee settlement: L2 execution fee, L1 data fee and operator fee into four vaults.
//!
//! World Chain keeps ETH as the gas token and the standard OP Stack fee rules. The
//! formulas are op-revm's, shared through `src/layer2/optimism/l1_block_info.zig`
//! and `src/layer2/base/fees.zig`:
//! - Up front: `gas_limit * price + l1_fee + operator_fee(gas_limit)`
//! - `gas_used * (price - base_fee)` -> `SequencerFeeVault` (the block coinbase)
//! - `gas_used * base_fee` -> `BaseFeeVault` (not burned)
//! - `l1_fee` (Ecotone blob-aware formula, FastLZ estimate from Fjord) -> `L1FeeVault`
//! - `operator_fee(gas_used)` -> `OperatorFeeVault` (Isthmus onward)
//! - `(gas_limit - gas_used) * price + operator_fee(gas_limit) - operator_fee(gas_used)` -> sender
//!
//! Exact wei conservation: the four vault credits plus the refund equal the up-front debit.
//! Deposits (type `0x7E`) pay no fee and credit no vault. PBH transactions pay the
//! same fees as any other transaction: PBH grants ordering priority, not a fee waiver.

const std = @import("std");
const op_fees = @import("../../layer2/base/fees.zig");
const op_constants = @import("../../layer2/optimism/constants.zig");
const l1_block_info = @import("../../layer2/optimism/l1_block_info.zig");
const hardforks = @import("hardforks.zig");

pub const OpSpecId = hardforks.OpSpecId;
pub const L1BlockInfo = l1_block_info.L1BlockInfo;

pub const FeeError = error{
    GasUsedExceedsGasLimit,
    GasPriceBelowBaseFee,
    FeeOverflow,
} || l1_block_info.OperatorFeeError;

/// One `L1Block` storage write.
pub const SlotWrite = struct {
    slot: u256,
    value: u256,
};

/// L1 attributes the `L1Block` predeploy holds for one World Chain block.
pub const L1Attributes = struct {
    l1_base_fee: u256,
    base_fee_scalar: u32,
    blob_base_fee: u256,
    blob_base_fee_scalar: u32,
    /// Isthmus onward.
    operator_fee_scalar: u32 = 0,
    /// Isthmus onward.
    operator_fee_constant: u64 = 0,
    /// Jovian onward. The L1 attributes transaction replaces 0 with 400.
    da_footprint_gas_scalar: u16 = op_constants.DA_FOOTPRINT_GAS_SCALAR_DEFAULT,

    /// Fee scalars `L1Block` held on World Chain Mainnet at block 38,610,628
    /// (slots 3 and 8); the L1 fees are those of the same block.
    pub const MAINNET_OBSERVED = L1Attributes{
        .l1_base_fee = 0x09ea7c16,
        .base_fee_scalar = 8_697,
        .blob_base_fee = 0x88ae63,
        .blob_base_fee_scalar = 906_223,
        .operator_fee_scalar = 0,
        .operator_fee_constant = 0,
        .da_footprint_gas_scalar = 400,
    };

    /// `L1Block` slots 1, 3, 7 and 8 as the L1 attributes deposit leaves them.
    pub fn slots(self: L1Attributes) [4]SlotWrite {
        const fee_scalars = (@as(u256, self.base_fee_scalar) << 96) | (@as(u256, self.blob_base_fee_scalar) << 64);
        const operator = (@as(u256, self.da_footprint_gas_scalar) << 96) |
            (@as(u256, self.operator_fee_scalar) << 64) | self.operator_fee_constant;
        return .{
            .{ .slot = op_constants.L1_BASE_FEE_SLOT, .value = self.l1_base_fee },
            .{ .slot = op_constants.ECOTONE_L1_FEE_SCALARS_SLOT, .value = fee_scalars },
            .{ .slot = op_constants.ECOTONE_L1_BLOB_BASE_FEE_SLOT, .value = self.blob_base_fee },
            .{ .slot = op_constants.OPERATOR_FEE_SCALARS_SLOT, .value = operator },
        };
    }

    /// The `L1BlockInfo` that `L1BlockInfo.tryFetch` reads back from `slots()` under `spec`
    /// when `L1Block` slot 5 (the Bedrock overhead) is zero.
    pub fn toL1BlockInfo(self: L1Attributes, spec: OpSpecId, l2_block: u256) L1BlockInfo {
        var info = L1BlockInfo.empty();
        info.l2_block = l2_block;
        info.l1_base_fee = self.l1_base_fee;
        info.l1_base_fee_scalar = self.base_fee_scalar;
        info.l1_blob_base_fee = self.blob_base_fee;
        info.l1_blob_base_fee_scalar = self.blob_base_fee_scalar;
        info.empty_ecotone_scalars = self.base_fee_scalar == 0 and self.blob_base_fee_scalar == 0;
        if (info.empty_ecotone_scalars) info.l1_fee_overhead = 0;
        if (spec.isAtLeast(.ISTHMUS)) {
            info.operator_fee_scalar = self.operator_fee_scalar;
            info.operator_fee_constant = self.operator_fee_constant;
        }
        if (spec.isAtLeast(.JOVIAN)) info.da_footprint_gas_scalar = self.da_footprint_gas_scalar;
        return info;
    }
};

/// `genesis.system_config.scalar` of both networks: version 0, base fee scalar 684,000.
pub const GENESIS_SYSTEM_CONFIG_SCALAR: u256 = 0x0a6fe0;
/// `genesis.system_config.overhead` of both networks (ignored from Ecotone).
pub const GENESIS_SYSTEM_CONFIG_OVERHEAD: u256 = 0xbc;

/// Fee scalars of a `SystemConfig.scalar`.
pub const FeeScalars = struct {
    base_fee_scalar: u32,
    blob_base_fee_scalar: u32,
};

/// Decode `SystemConfig.scalar` as the Ecotone L1 attributes derivation does
/// (OP Stack specs, `ecotone/system_config.md`): byte 0 is the version.
/// Version 0 carries the Bedrock scalar in the low 4 bytes with bytes `[1..28)` zero and
/// a zero blob scalar; version 1 carries the blob scalar in `[24..28)` and the base
/// fee scalar in `[28..32)`.
pub fn decodeSystemConfigScalar(scalar: u256) error{ UnsupportedScalarVersion, InvalidScalarPadding }!FeeScalars {
    const version: u8 = @truncate(scalar >> 248);
    switch (version) {
        0 => {
            if ((scalar >> 32) != 0) return error.InvalidScalarPadding;
            return .{ .base_fee_scalar = @truncate(scalar), .blob_base_fee_scalar = 0 };
        },
        1 => {
            const padding = (scalar << 8) >> (8 + 64);
            if (padding != 0) return error.InvalidScalarPadding;
            return .{ .base_fee_scalar = @truncate(scalar), .blob_base_fee_scalar = @truncate(scalar >> 32) };
        },
        else => return error.UnsupportedScalarVersion,
    }
}

/// Exact wei distribution of one World Chain user transaction's fees.
pub const Settlement = struct {
    /// Debited from the sender before execution (the transaction value is separate).
    upfront_fee: u256,
    sequencer_fee_vault: u256,
    base_fee_vault: u256,
    l1_fee_vault: u256,
    operator_fee_vault: u256,
    sender_refund: u256,

    pub const ZERO = Settlement{
        .upfront_fee = 0,
        .sequencer_fee_vault = 0,
        .base_fee_vault = 0,
        .l1_fee_vault = 0,
        .operator_fee_vault = 0,
        .sender_refund = 0,
    };

    /// Vault credits plus the sender refund. Equals `upfront_fee`.
    pub fn total(self: Settlement) u256 {
        return self.sequencer_fee_vault + self.base_fee_vault + self.l1_fee_vault +
            self.operator_fee_vault + self.sender_refund;
    }
};

fn isDeposit(enveloped_tx: []const u8) bool {
    return enveloped_tx.len > 0 and enveloped_tx[0] == op_constants.DEPOSIT_TRANSACTION_TYPE;
}

/// Settle the fees of the transaction `enveloped_tx` under `spec`.
/// `gas_price` is the effective gas price. Returns `Settlement.ZERO` for a deposit.
pub fn settle(
    info: L1BlockInfo,
    spec: OpSpecId,
    enveloped_tx: []const u8,
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    gas_price: u256,
) FeeError!Settlement {
    if (isDeposit(enveloped_tx)) return Settlement.ZERO;
    if (gas_used > gas_limit) return error.GasUsedExceedsGasLimit;
    if (gas_price < base_fee) return error.GasPriceBelowBaseFee;
    const gas_cost = std.math.mul(u256, gas_limit, gas_price) catch return error.FeeOverflow;

    var l1 = info;
    l1.clearTxL1Cost();
    const extra = try l1.txCost(enveloped_tx, gas_limit, spec);
    const upfront = std.math.add(u256, gas_cost, extra) catch return error.FeeOverflow;
    const paid = try op_fees.settle(&l1, spec, enveloped_tx, gas_limit, gas_used, base_fee, gas_price);
    return .{
        .upfront_fee = upfront,
        .sequencer_fee_vault = paid.sequencer_fee_vault,
        .base_fee_vault = paid.base_fee_vault,
        .l1_fee_vault = paid.l1_fee_vault,
        .operator_fee_vault = paid.operator_fee_vault,
        .sender_refund = paid.caller_refund,
    };
}

const testing = std.testing;

const ENVELOPE = [_]u8{0x02} ++ @as([120]u8, @splat(0xAB));

fn attributes() L1Attributes {
    return .{
        .l1_base_fee = 30_000_000_000,
        .base_fee_scalar = 8_697,
        .blob_base_fee = 2_000_000_000,
        .blob_base_fee_scalar = 906_223,
        .operator_fee_scalar = 3,
        .operator_fee_constant = 1_000,
    };
}

test "World Chain genesis SystemConfig scalar is version 0 with base fee scalar 684000" {
    const genesis = try decodeSystemConfigScalar(GENESIS_SYSTEM_CONFIG_SCALAR);
    try testing.expectEqual(@as(u32, 684_000), genesis.base_fee_scalar);
    try testing.expectEqual(@as(u32, 0), genesis.blob_base_fee_scalar);
    try testing.expectEqual(@as(u256, 188), GENESIS_SYSTEM_CONFIG_OVERHEAD);
    // Version 1 packs the blob scalar above the base fee scalar.
    const v1 = try decodeSystemConfigScalar((@as(u256, 1) << 248) | (@as(u256, 906_223) << 32) | 8_697);
    try testing.expectEqual(@as(u32, 8_697), v1.base_fee_scalar);
    try testing.expectEqual(@as(u32, 906_223), v1.blob_base_fee_scalar);
    try testing.expectError(error.InvalidScalarPadding, decodeSystemConfigScalar(@as(u256, 1) << 32));
    try testing.expectError(
        error.InvalidScalarPadding,
        decodeSystemConfigScalar((@as(u256, 1) << 248) | (@as(u256, 1) << 64)),
    );
    try testing.expectError(error.UnsupportedScalarVersion, decodeSystemConfigScalar(@as(u256, 2) << 248));
}

test "World Chain L1Attributes slots roundtrip through L1BlockInfo.tryFetch on every supported spec" {
    for ([_]L1Attributes{ attributes(), L1Attributes.MAINNET_OBSERVED }) |attrs| {
        for (hardforks.SUPPORTED_SPECS) |spec| {
            var db = l1_block_info.MockDatabase.init(testing.allocator);
            defer db.deinit();
            for (attrs.slots()) |write| {
                try db.setStorage(op_constants.L1_BLOCK_ADDRESS.bytes, write.slot, write.value);
            }
            const fetched = try L1BlockInfo.tryFetch(l1_block_info.MockDatabase, &db, 77, spec);
            try testing.expectEqual(attrs.toL1BlockInfo(spec, 77), fetched);
            try testing.expectEqual(spec.isAtLeast(.ISTHMUS), fetched.operator_fee_scalar != null);
            try testing.expectEqual(spec.isAtLeast(.JOVIAN), fetched.da_footprint_gas_scalar != null);
        }
    }
    // The observed mainnet slots are the raw words read from `L1Block`.
    const observed = L1Attributes.MAINNET_OBSERVED.slots();
    try testing.expectEqual(@as(u256, 0x21f9000dd3ef0000000000000000), observed[1].value);
    try testing.expectEqual(@as(u256, 0x0190000000000000000000000000), observed[3].value);
    const empty = L1Attributes{ .l1_base_fee = 7, .base_fee_scalar = 0, .blob_base_fee = 1, .blob_base_fee_scalar = 0 };
    try testing.expect(empty.toL1BlockInfo(.GRANITE, 1).empty_ecotone_scalars);
}

test "World Chain settlement conserves wei and routes each fee to its vault" {
    const gas_limit: u64 = 100_000;
    const gas_used: u64 = 43_105;
    const base_fee: u256 = 500_000;
    const price: u256 = 750_000;
    for (hardforks.SUPPORTED_SPECS) |spec| {
        const info = attributes().toL1BlockInfo(spec, 1);
        const s = try settle(info, spec, &ENVELOPE, gas_limit, gas_used, base_fee, price);
        try testing.expectEqual(s.upfront_fee, s.total());
        try testing.expectEqual(@as(u256, gas_used) * 250_000, s.sequencer_fee_vault);
        try testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_vault);
        var cost_info = info;
        try testing.expectEqual(cost_info.calculateTxL1Cost(&ENVELOPE, spec), s.l1_fee_vault);
        try testing.expect(s.l1_fee_vault > 0);
        const operator: u256 = switch (spec) {
            // Isthmus: gas_used * scalar / 1e6 + constant.
            .ISTHMUS => 43_105 * 3 / 1_000_000 + 1_000,
            // Jovian: gas_used * scalar * 100 + constant.
            .JOVIAN => 43_105 * 3 * 100 + 1_000,
            else => 0,
        };
        try testing.expectEqual(operator, s.operator_fee_vault);
    }
}

test "World Chain settlement rejects bad inputs and exempts deposits" {
    const info = attributes().toL1BlockInfo(.JOVIAN, 1);
    try testing.expectError(error.GasUsedExceedsGasLimit, settle(info, .JOVIAN, &ENVELOPE, 21_000, 21_001, 1, 2));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(info, .JOVIAN, &ENVELOPE, 21_000, 21_000, 3, 2));
    const max = std.math.maxInt(u256);
    try testing.expectError(error.FeeOverflow, settle(info, .JOVIAN, &ENVELOPE, 21_000, 21_000, 1, max));
    const deposit = [_]u8{0x7E} ++ @as([64]u8, @splat(0x11));
    try testing.expectEqual(Settlement.ZERO, try settle(info, .JOVIAN, &deposit, 21_000, 21_000, 1, 2));
}
