//! OP Mainnet fee settlement: execution fee, L1 data fee, operator fee, DA footprint.
//!
//! Owned by the `chains` package module. The formulas are the op-revm ports in
//! `src/layer2/optimism/l1_block_info.zig` and `src/layer2/base/fees.zig`; this file
//! binds them to `OpFork` and to the four fee vaults.
//!
//!   upfront = gas_limit * gas_price + L1 data fee + operator_fee(gas_limit)
//!
//!   SequencerFeeVault (coinbase) += gas_used * (gas_price - base_fee)
//!   BaseFeeVault                 += gas_used * base_fee
//!   L1FeeVault                   += L1 data fee
//!   OperatorFeeVault             += operator_fee(gas_used)                    (Isthmus+)
//!   sender refund                 = (gas_limit - gas_used) * gas_price
//!                                 + operator_fee(gas_limit) - operator_fee(gas_used)
//!
//!   L1 data fee, Bedrock/Regolith: (dataGas + overhead) * l1BaseFee * scalar / 1e6
//!   L1 data fee, Ecotone:          dataGas * (16*l1BaseFee*baseFeeScalar + blobBaseFee*blobScalar) / 16e6
//!   L1 data fee, Fjord+:           max(100e6, 836_500*fastlz - 42_585_600) * (same sum) / 1e12
//!   operator fee, Isthmus:         gas * scalar / 1e6 + constant
//!   operator fee, Jovian:          gas * scalar * 100 + constant
//!   DA footprint, Jovian:          floor(fjordSize / 1e6) * daFootprintGasScalar
//!
//! Deposits (type `0x7E`) pay none of these.

const std = @import("std");
const evm = @import("evm");

const op = evm.chains.op_mainnet;
const optimism = evm.layer2.optimism;
const base_fees = evm.layer2.base.fees;
const precompiles = @import("precompiles.zig");

pub const Address = @import("voltaire").Address;
pub const OpFork = op.OpFork;
pub const L1BlockInfo = optimism.L1BlockInfo;
pub const FeeError = base_fees.FeeError;

/// Exact wei distribution of one user transaction.
pub const Settlement = struct {
    /// Debited from the sender before execution.
    upfront: u256,
    sequencer_fee_vault: u256,
    base_fee_vault: u256,
    l1_fee_vault: u256,
    operator_fee_vault: u256,
    sender_refund: u256,
    /// Jovian DA footprint of the transaction, in gas. Zero before Jovian.
    da_footprint: u64,

    pub const ZERO = Settlement{
        .upfront = 0,
        .sequencer_fee_vault = 0,
        .base_fee_vault = 0,
        .l1_fee_vault = 0,
        .operator_fee_vault = 0,
        .sender_refund = 0,
        .da_footprint = 0,
    };

    /// Wei credited to the four vaults.
    pub fn vaultTotal(self: Settlement) u256 {
        return self.sequencer_fee_vault +| self.base_fee_vault +| self.l1_fee_vault +| self.operator_fee_vault;
    }

    /// Wei the sender paid: `upfront - sender_refund`.
    pub fn senderCost(self: Settlement) u256 {
        return self.upfront -| self.sender_refund;
    }
};

/// One vault credit.
pub const Credit = struct {
    vault: Address,
    amount: u256,
};

/// The four vault credits of `settlement`, in settlement order.
pub fn credits(settlement: Settlement) [4]Credit {
    const sc = op.system_contracts;
    return .{
        .{ .vault = sc.SEQUENCER_FEE_VAULT, .amount = settlement.sequencer_fee_vault },
        .{ .vault = sc.BASE_FEE_VAULT, .amount = settlement.base_fee_vault },
        .{ .vault = sc.L1_FEE_VAULT, .amount = settlement.l1_fee_vault },
        .{ .vault = sc.OPERATOR_FEE_VAULT, .amount = settlement.operator_fee_vault },
    };
}

/// L1 data fee of an EIP-2718 encoded transaction. Zero for a deposit.
pub fn l1DataFee(info: L1BlockInfo, fork: OpFork, enveloped_tx: []const u8) u256 {
    var attributes = info;
    attributes.clearTxL1Cost();
    return attributes.calculateTxL1Cost(enveloped_tx, precompiles.opSpecId(fork));
}

/// Operator fee for `gas`. Zero before Isthmus and for a deposit.
pub fn operatorFee(info: L1BlockInfo, fork: OpFork, enveloped_tx: []const u8, gas: u64) FeeError!u256 {
    return info.operatorFee(enveloped_tx, gas, precompiles.opSpecId(fork));
}

/// Jovian DA footprint of one transaction. Zero before Jovian and for a deposit.
pub fn daFootprint(info: L1BlockInfo, fork: OpFork, enveloped_tx: []const u8) u64 {
    if (fork.isBefore(.JOVIAN)) return 0;
    const scalar = info.da_footprint_gas_scalar orelse optimism.constants.DA_FOOTPRINT_GAS_SCALAR_DEFAULT;
    return optimism.da_footprint.txDaFootprint(enveloped_tx, scalar);
}

/// Wei debited from the sender before execution, excluding the transferred value.
pub fn upfrontCost(
    info: L1BlockInfo,
    fork: OpFork,
    enveloped_tx: []const u8,
    gas_limit: u64,
    gas_price: u256,
) FeeError!u256 {
    var attributes = info;
    attributes.clearTxL1Cost();
    return base_fees.upfrontCost(&attributes, precompiles.opSpecId(fork), enveloped_tx, gas_limit, gas_price, 0);
}

/// Fee distribution of a transaction that used `gas_used` gas.
pub fn settle(
    info: L1BlockInfo,
    fork: OpFork,
    enveloped_tx: []const u8,
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    gas_price: u256,
) FeeError!Settlement {
    var attributes = info;
    attributes.clearTxL1Cost();
    const spec = precompiles.opSpecId(fork);
    const upfront = try base_fees.upfrontCost(&attributes, spec, enveloped_tx, gas_limit, gas_price, 0);
    const settled = try base_fees.settle(&attributes, spec, enveloped_tx, gas_limit, gas_used, base_fee, gas_price);
    return .{
        .upfront = upfront,
        .sequencer_fee_vault = settled.sequencer_fee_vault,
        .base_fee_vault = settled.base_fee_vault,
        .l1_fee_vault = settled.l1_fee_vault,
        .operator_fee_vault = settled.operator_fee_vault,
        .sender_refund = settled.caller_refund,
        .da_footprint = daFootprint(info, fork, enveloped_tx),
    };
}

const testing = std.testing;

/// L1 attributes of OP Mainnet block 147,200,612 (L1 origin 24,366,242).
pub fn realJovianInfo() L1BlockInfo {
    var info = L1BlockInfo.empty();
    info.l2_block = 147_200_612;
    info.l1_base_fee = 110_879_470;
    info.l1_base_fee_scalar = 5_227;
    info.l1_blob_base_fee = 5_843_556;
    info.l1_blob_base_fee_scalar = 1_014_213;
    info.operator_fee_scalar = 0;
    info.operator_fee_constant = 0;
    info.da_footprint_gas_scalar = 400;
    return info;
}

/// Transaction 0x4d09206e...f87d06 of OP Mainnet block 147,200,612, EIP-2718 encoded.
const REAL_TX_HEX = @embedFile("testdata/op_mainnet_tx_4d09206e.hex");

test "real OP Mainnet transaction: hash, Fjord L1 fee, and Jovian DA footprint" {
    var raw: [REAL_TX_HEX.len / 2]u8 = undefined;
    const tx = try std.fmt.hexToBytes(&raw, REAL_TX_HEX);
    try testing.expectEqual(@as(usize, 1_183), tx.len);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(tx, &hash, .{});
    var expected_hash: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_hash, "4d09206ee6ed74bbf9d11f5af767fe668421f629bd5244b3469be825f3f87d06");
    try testing.expectEqualSlices(u8, &expected_hash, &hash);

    const info = realJovianInfo();
    try testing.expectEqual(@as(u32, 787), optimism.fast_lz.flzCompressLen(tx));
    // Receipt: l1Fee 0x22dd7c869, blobGasUsed 0x3c0f0, gasUsed 0x31b87, effectiveGasPrice 0x1d54d.
    try testing.expectEqual(@as(u256, 9_359_050_857), l1DataFee(info, .JOVIAN, tx));
    try testing.expectEqual(@as(u64, 246_000), daFootprint(info, .JOVIAN, tx));
    const s = try settle(info, .JOVIAN, tx, 12_000_000, 203_655, 20_141, 120_141);
    try testing.expectEqual(@as(u256, 9_359_050_857), s.l1_fee_vault);
    try testing.expectEqual(@as(u256, 203_655 * 20_141), s.base_fee_vault);
    try testing.expectEqual(@as(u256, 203_655 * 100_000), s.sequencer_fee_vault);
    try testing.expectEqual(@as(u256, 0), s.operator_fee_vault);
    try testing.expectEqual(s.upfront, s.vaultTotal() + s.sender_refund);
}

test "real OP Mainnet block 147200612: L1FeeVault balance delta" {
    // 19 transactions at the 100-byte minimum size and three larger ones (FastLZ
    // sizes 787, 1047, 1755). eth_getBalance(L1FeeVault) grew by 72,569,996,969 wei.
    const info = realJovianInfo();
    const scaled = info.l1FeeScaled();
    try testing.expectEqual(@as(u256, 15_199_682_296_468), scaled);
    const min_fee = 100_000_000 * scaled / 1_000_000_000_000;
    try testing.expectEqual(@as(u256, 1_519_968_229), min_fee);
    var total: u256 = 19 * min_fee;
    for ([_]u256{ 787, 1_047, 1_755 }) |fastlz| {
        total += (fastlz * 836_500 - 42_585_600) * scaled / 1_000_000_000_000;
    }
    try testing.expectEqual(@as(u256, 72_569_996_969), total);
    const small = [_]u8{0x02} ++ @as([40]u8, @splat(0x5a));
    try testing.expectEqual(min_fee, l1DataFee(info, .JOVIAN, &small));
    try testing.expectEqual(@as(u64, 40_000), daFootprint(info, .JOVIAN, &small));
}

test "settlement conserves wei on every fork" {
    var info = realJovianInfo();
    info.l1_fee_overhead = 188;
    info.operator_fee_scalar = 1_500;
    info.operator_fee_constant = 7;
    const tx = [_]u8{0x02} ++ @as([150]u8, @splat(0xab));
    for (OpFork.ALL) |fork| {
        const s = try settle(info, fork, &tx, 100_000, 63_421, 5_000_000, 6_000_000);
        try testing.expectEqual(try upfrontCost(info, fork, &tx, 100_000, 6_000_000), s.upfront);
        try testing.expectEqual(s.upfront, s.vaultTotal() + s.sender_refund);
        try testing.expectEqual(s.vaultTotal(), s.senderCost());
        try testing.expectEqual(l1DataFee(info, fork, &tx), s.l1_fee_vault);
        try testing.expectEqual(try operatorFee(info, fork, &tx, 63_421), s.operator_fee_vault);
        if (fork.isBefore(.ISTHMUS)) try testing.expectEqual(@as(u256, 0), s.operator_fee_vault);
        if (fork.isBefore(.JOVIAN)) try testing.expectEqual(@as(u64, 0), s.da_footprint);
        var sum: u256 = 0;
        for (credits(s)) |credit| sum += credit.amount;
        try testing.expectEqual(s.vaultTotal(), sum);
    }
}

test "operator fee: Isthmus divides by 1e6, Jovian multiplies by 100" {
    var info = realJovianInfo();
    info.operator_fee_scalar = 2_000_000;
    info.operator_fee_constant = 1_000;
    const tx = [_]u8{ 0x02, 0x01 };
    try testing.expectEqual(@as(u256, 0), try operatorFee(info, .HOLOCENE, &tx, 21_000));
    try testing.expectEqual(@as(u256, 21_000 * 2 + 1_000), try operatorFee(info, .ISTHMUS, &tx, 21_000));
    try testing.expectEqual(@as(u256, 21_000 * 2_000_000 * 100 + 1_000), try operatorFee(info, .JOVIAN, &tx, 21_000));
    const s = try settle(info, .ISTHMUS, &tx, 50_000, 21_000, 100, 100);
    try testing.expectEqual(@as(u256, 29_000 * 100 + 29_000 * 2), s.sender_refund);
    info.operator_fee_scalar = null;
    try testing.expectError(error.MissingOperatorFeeParams, operatorFee(info, .ISTHMUS, &tx, 1));
}

test "deposits pay no fee and settle rejects inconsistent gas" {
    const info = realJovianInfo();
    const deposit = [_]u8{ 0x7e, 0x01, 0x02 };
    const s = try settle(info, .JOVIAN, &deposit, 1_000_000, 50_000, 100, 0);
    try testing.expectEqual(Settlement.ZERO, s);
    try testing.expectEqual(@as(u256, 0), l1DataFee(info, .JOVIAN, &deposit));
    try testing.expectEqual(@as(u64, 0), daFootprint(info, .JOVIAN, &deposit));
    const tx = [_]u8{ 0x02, 0x01 };
    try testing.expectError(error.GasUsedExceedsGasLimit, settle(info, .JOVIAN, &tx, 100, 101, 1, 1));
    try testing.expectError(error.GasPriceBelowBaseFee, settle(info, .JOVIAN, &tx, 100, 50, 2, 1));
}
