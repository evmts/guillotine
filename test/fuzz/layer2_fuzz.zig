//! Layer 2 (OP Stack, Base, Arbitrum Nitro) Fuzz Testing Suite.
//!
//! 1. `fuzzOpFastLzAndFjordDa`: FastLZ compression length, Fjord estimated size,
//!    rollup data gas, and L1 cost monotonicity across arbitrary byte lengths.
//! 2. `fuzzOpL1BlockInfoAndFees`: L1BlockInfo slot packing/unpacking roundtrip,
//!    txCost, operatorFee/operatorFeeRefund, and Base fee settlement conservation
//!    across all 9 OP Stack specs (BEDROCK..JOVIAN).
//! 3. `fuzzOpEip1559AndDaFootprint`: Holocene/Jovian extraData roundtrip & fail-closed
//!    decoding, nextBaseFee monotonicity/floor/+1 step, and DA footprint accounting.
//! 4. `fuzzOpDepositAndPrecompiles`: Exhaustive deposit state-machine transitions,
//!    P256VERIFY RIP-7212 (3450 gas) vs EIP-7951 (6900 gas) parity, and Granite/Isthmus/Jovian
//!    precompile input-size limit boundaries.
//! 5. `fuzzOpBaseExecutorConservation`: Random OP Stack user txs (0x00, 0x01, 0x02, 0x04)
//!    and deposits (0x7E) on `evm_host.Host`, asserting exact ETH conservation across
//!    accounts + 4 vaults, zero leaked snapshots, and bit-identical state root on errors.
//! 6. `fuzzArbAbiAndAddressTable`: Arbitrary fuzz bytes into `arbitrum.abi.readDynamicBytes`
//!    and `ArbAddressTable`, `encodeRlpU64`/`decodeRlpU64` roundtrip + non-canonical rejection,
//!    and `compress`/`decompress` roundtrip.
//! 7. `fuzzArbGasModelAndBacklog`: `estimateBrotli0Size` bounds, `gas_model.settle` exact
//!    wei conservation, `approxExpBasisPoints` monotonicity, and `updatePricingModel` floor.
//! 8. `fuzzArbOsStateAndPrecompiles`: Stateful command-sequence fuzzing of `ArbOsState`
//!    against a shadow model plus fail-closed checks across all 8 Arbitrum precompiles.
//! 9. `fuzzArbHostAndAliasConservation`: L1->L2 alias bijection plus random Arbitrum tx
//!    sequences verifying total ETH + escrow + fee-pool conservation and snapshot hygiene.

const std = @import("std");
const evm = @import("evm");
const layer2_pkg = @import("layer2");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const fuzz_alloc = @import("fuzz_alloc.zig");

const l2 = evm.layer2;
const op = l2.optimism;
const base = l2.base;
const arb = l2.arbitrum;
const executor = l2.executor;
const evm_host = layer2_pkg.evm_host;
const arb_host = evm_host.arbitrum_host;

const OpSpecId = op.OpSpecId;
const L1BlockInfo = op.L1BlockInfo;
const MockDatabase = op.MockDatabase;
const Address = primitives.Address;
const Database = evm.Database;
const Account = evm.Account;

const OP_SPECS_BEDROCK_TO_JOVIAN = [_]OpSpecId{
    .BEDROCK,
    .REGOLITH,
    .CANYON,
    .ECOTONE,
    .FJORD,
    .GRANITE,
    .HOLOCENE,
    .ISTHMUS,
    .JOVIAN,
};

const ZERO32: [32]u8 = @splat(0);

fn readIntAt(comptime T: type, input: []const u8, offset: usize) T {
    const size = @sizeOf(T);
    var buf: [size]u8 = @splat(0);
    if (offset < input.len) {
        const avail = @min(size, input.len - offset);
        @memcpy(buf[0..avail], input[offset .. offset + avail]);
    }
    return std.mem.readInt(T, &buf, .big);
}

fn modAtMost(val: u64, max: u64) u64 {
    if (max == 0) return 0;
    if (max == std.math.maxInt(u64)) return val;
    return val % (max + 1);
}

fn makeTestAddr(tag: u8, idx: u8) Address {
    var bytes: [20]u8 = @splat(0);
    bytes[0] = tag;
    bytes[19] = idx;
    return Address{ .bytes = bytes };
}

// ============================================================================
// 1. OP Stack FastLZ & Fjord DA
// ============================================================================

pub fn fuzzOpFastLzAndFjordDa(_: void, input: []const u8) anyerror!void {
    const flz = op.fast_lz;
    const l1 = op.l1_block_info;

    // Empty input invariants.
    try std.testing.expectEqual(@as(u32, 0), flz.flzCompressLen(&.{}));
    try std.testing.expectEqual(@as(u64, 100_000_000), l1.estimatedSizeFjord(&.{}));

    // Direct fuzz input invariants (determinism, bounds, Fjord floor, dataGas parity).
    const c1 = flz.flzCompressLen(input);
    const c2 = flz.flzCompressLen(input);
    try std.testing.expectEqual(c1, c2);
    if (input.len == 0) {
        try std.testing.expectEqual(@as(u32, 0), c1);
    } else {
        try std.testing.expect(c1 >= 1);
    }

    const est = l1.estimatedSizeFjord(input);
    try std.testing.expect(est >= 100_000_000);

    const dg_bedrock = l1.dataGas(input, .BEDROCK);
    const dg_regolith = l1.dataGas(input, .REGOLITH);
    const dg_fjord = l1.dataGas(input, .FJORD);
    try std.testing.expectEqual(dg_regolith + op.constants.PRE_REGOLITH_SIGNATURE_OVERHEAD_GAS, dg_bedrock);
    try std.testing.expectEqual((@as(u256, est) * op.constants.NON_ZERO_BYTE_GAS) / 1_000_000, dg_fjord);

    // Explicit boundary lengths: < 13, == 13, and long run > 262 bytes.
    const len_lt13 = @min(input.len, 12);
    const est_lt13 = l1.estimatedSizeFjord(input[0..len_lt13]);
    try std.testing.expect(est_lt13 >= 100_000_000);
    if (len_lt13 > 0) {
        try std.testing.expect(flz.flzCompressLen(input[0..len_lt13]) >= 1);
    }

    var buf13: [13]u8 = @splat(0xAB);
    if (input.len > 0) {
        const n = @min(input.len, 13);
        @memcpy(buf13[0..n], input[0..n]);
    }
    try std.testing.expect(flz.flzCompressLen(&buf13) >= 1);
    try std.testing.expect(l1.estimatedSizeFjord(&buf13) >= 100_000_000);

    // Long repeated run > 262 bytes exercises FastLZ match-length chunking (262-byte steps).
    const fill_byte: u8 = if (input.len > 0) input[0] else 0x55;
    var long_run: [300]u8 = @splat(fill_byte);
    if (input.len > 2) {
        long_run[0] = input[0];
        long_run[299] = input[input.len - 1];
    }
    const long_flz = flz.flzCompressLen(&long_run);
    try std.testing.expect(long_flz >= 1);
    try std.testing.expect(long_flz < long_run.len);
    try std.testing.expect(l1.estimatedSizeFjord(&long_run) >= 100_000_000);

    // Monotonicity of calculateTxL1Cost with respect to L1 base fee & scalars.
    if (input.len >= 1) {
        var tx_buf: [64]u8 = undefined;
        const tx_len = @max(@as(usize, 1), @min(input.len, tx_buf.len));
        @memcpy(tx_buf[0..tx_len], input[0..tx_len]);
        if (tx_buf[0] == op.constants.DEPOSIT_TRANSACTION_TYPE) tx_buf[0] = 0x02;
        const tx_slice = tx_buf[0..tx_len];

        const base1: u64 = readIntAt(u32, input, 0);
        const base2: u64 = base1 +| @as(u64, readIntAt(u32, input, 4));
        const scalar1: u64 = @max(@as(u64, 1), readIntAt(u16, input, 8));
        const scalar2: u64 = scalar1 +| @as(u64, readIntAt(u16, input, 10));
        const blob_fee1: u64 = readIntAt(u32, input, 12);
        const blob_fee2: u64 = blob_fee1 +| @as(u64, readIntAt(u32, input, 16));
        const blob_scalar1: u64 = readIntAt(u16, input, 20);
        const blob_scalar2: u64 = blob_scalar1 +| @as(u64, readIntAt(u16, input, 22));

        for (OP_SPECS_BEDROCK_TO_JOVIAN) |spec| {
            var info1 = L1BlockInfo.empty();
            info1.l1_base_fee = base1;
            info1.l1_fee_overhead = 188;
            info1.l1_base_fee_scalar = scalar1;
            info1.l1_blob_base_fee = blob_fee1;
            info1.l1_blob_base_fee_scalar = blob_scalar1;

            var info2 = info1;
            info2.l1_base_fee = base2;
            info2.l1_base_fee_scalar = scalar2;
            info2.l1_blob_base_fee = blob_fee2;
            info2.l1_blob_base_fee_scalar = blob_scalar2;

            const cost1 = info1.calculateTxL1Cost(tx_slice, spec);
            const cost2 = info2.calculateTxL1Cost(tx_slice, spec);
            try std.testing.expect(cost1 <= cost2);
        }
    }
}

// ============================================================================
// 2. OP Stack L1BlockInfo & Base Fees
// ============================================================================

pub fn fuzzOpL1BlockInfoAndFees(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const c = op.constants;

    // 1. extractScalar sanity on arbitrary 32-byte slot value.
    const raw_slot: u256 = readIntAt(u256, input, 0);
    const off: usize = if (input.len > 0) input[0] % 32 else 0;
    const max_len: usize = 32 - off;
    const slen: usize = if (input.len > 1) (input[1] % max_len) + 1 else 1;
    const extracted = L1BlockInfo.extractScalar(raw_slot, off, slen);
    if (slen < 32) {
        const shift: u8 = @intCast(slen * 8);
        try std.testing.expect(extracted < (@as(u256, 1) << shift));
    }

    // 2. Pack slots 1, 3, 5, 6, 7, 8 and verify tryFetch roundtrip across BEDROCK..JOVIAN.
    const l1_base_fee: u64 = readIntAt(u64, input, 0) & 0x0000_FFFF_FFFF_FFFF;
    const l1_overhead: u32 = readIntAt(u32, input, 8);
    const l1_scalar_pre: u32 = readIntAt(u32, input, 12);
    const base_fee_scalar: u32 = readIntAt(u32, input, 16);
    const blob_fee_scalar: u32 = readIntAt(u32, input, 20);
    const l1_blob_base_fee: u64 = readIntAt(u64, input, 24) & 0x0000_FFFF_FFFF_FFFF;
    const op_scalar: u32 = readIntAt(u32, input, 32);
    const op_constant: u64 = readIntAt(u64, input, 36);
    const da_scalar: u16 = readIntAt(u16, input, 44);

    // Slot 3: [16..20) baseFeeScalar, [20..24) blobBaseFeeScalar.
    var slot3_bytes: [32]u8 = @splat(0);
    std.mem.writeInt(u32, slot3_bytes[c.BASE_FEE_SCALAR_OFFSET..][0..4], base_fee_scalar, .big);
    std.mem.writeInt(u32, slot3_bytes[c.BLOB_BASE_FEE_SCALAR_OFFSET..][0..4], blob_fee_scalar, .big);
    const slot3 = std.mem.readInt(u256, &slot3_bytes, .big);

    // Slot 8: [18..20) daFootprintGasScalar, [20..24) operatorFeeScalar, [24..32) operatorFeeConstant.
    var slot8_bytes: [32]u8 = @splat(0);
    std.mem.writeInt(u16, slot8_bytes[c.DA_FOOTPRINT_GAS_SCALAR_OFFSET..][0..2], da_scalar, .big);
    std.mem.writeInt(u32, slot8_bytes[c.OPERATOR_FEE_SCALAR_OFFSET..][0..4], op_scalar, .big);
    std.mem.writeInt(u64, slot8_bytes[c.OPERATOR_FEE_CONSTANT_OFFSET..][0..8], op_constant, .big);
    const slot8 = std.mem.readInt(u256, &slot8_bytes, .big);

    var db = MockDatabase.init(allocator);
    defer db.deinit();
    const addr = c.L1_BLOCK_ADDRESS.bytes;
    try db.setStorage(addr, c.L1_BASE_FEE_SLOT, l1_base_fee);
    try db.setStorage(addr, c.ECOTONE_L1_FEE_SCALARS_SLOT, slot3);
    try db.setStorage(addr, c.L1_OVERHEAD_SLOT, l1_overhead);
    try db.setStorage(addr, c.L1_SCALAR_SLOT, l1_scalar_pre);
    try db.setStorage(addr, c.ECOTONE_L1_BLOB_BASE_FEE_SLOT, l1_blob_base_fee);
    try db.setStorage(addr, c.OPERATOR_FEE_SCALARS_SLOT, slot8);

    // Build non-deposit and deposit envelopes from input tail.
    var user_env_buf: [128]u8 = @splat(0x42);
    const user_env_len: usize = if (input.len > 48) @max(@as(usize, 1), @min(input.len - 48, user_env_buf.len)) else 32;
    if (input.len > 48) {
        @memcpy(user_env_buf[0..user_env_len], input[48 .. 48 + user_env_len]);
    }
    if (user_env_buf[0] == c.DEPOSIT_TRANSACTION_TYPE) user_env_buf[0] = 0x02;
    const user_env = user_env_buf[0..user_env_len];

    var dep_env_buf: [32]u8 = @splat(0xAA);
    dep_env_buf[0] = c.DEPOSIT_TRANSACTION_TYPE;
    const dep_env = dep_env_buf[0..@min(user_env_len, dep_env_buf.len)];

    // Bounded non-saturating fee parameters.
    const gas_limit: u64 = 21_000 + (readIntAt(u32, input, 46) % 30_000_000);
    const gas_used: u64 = readIntAt(u32, input, 50) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 54) & 0x0000_FFFF_FFFF_FFFF;
    const tip: u256 = readIntAt(u64, input, 62) & 0x0000_FFFF_FFFF_FFFF;
    const gas_price: u256 = base_fee + tip;
    const value: u256 = readIntAt(u64, input, 70);

    for (OP_SPECS_BEDROCK_TO_JOVIAN) |spec| {
        var info = try L1BlockInfo.tryFetch(MockDatabase, &db, 100, spec);
        try std.testing.expectEqual(@as(u256, l1_base_fee), info.l1_base_fee);
        if (spec.isBefore(.ECOTONE)) {
            try std.testing.expectEqual(@as(u256, l1_scalar_pre), info.l1_base_fee_scalar);
            try std.testing.expectEqual(@as(?u256, l1_overhead), info.l1_fee_overhead);
        } else {
            try std.testing.expectEqual(@as(u256, base_fee_scalar), info.l1_base_fee_scalar);
            try std.testing.expectEqual(@as(?u256, blob_fee_scalar), info.l1_blob_base_fee_scalar);
            try std.testing.expectEqual(@as(?u256, l1_blob_base_fee), info.l1_blob_base_fee);
            try std.testing.expectEqual(base_fee_scalar == 0 and blob_fee_scalar == 0, info.empty_ecotone_scalars);
        }
        if (spec.isAtLeast(.ISTHMUS)) {
            try std.testing.expectEqual(@as(?u256, op_scalar), info.operator_fee_scalar);
            try std.testing.expectEqual(@as(?u256, op_constant), info.operator_fee_constant);
        }
        if (spec.isAtLeast(.JOVIAN)) {
            try std.testing.expectEqual(@as(?u16, da_scalar), info.da_footprint_gas_scalar);
        }

        // Non-deposit: exact wei conservation upfrontCost == settlement.total() + value.
        info.clearTxL1Cost();
        const upfront = try base.fees.upfrontCost(&info, spec, user_env, gas_limit, gas_price, value);
        const settlement = try base.fees.settle(&info, spec, user_env, gas_limit, gas_used, base_fee, gas_price);
        try std.testing.expectEqual(upfront, settlement.total() + value);

        // Operator fee & refund conservation: operatorFee(gas_used) + operatorFeeRefund(gas_limit, gas_used) == operatorFee(gas_limit).
        const op_limit = try info.operatorFee(user_env, gas_limit, spec);
        const op_used = try info.operatorFee(user_env, gas_used, spec);
        const op_refund = try info.operatorFeeRefund(gas_limit, gas_used, spec);
        try std.testing.expectEqual(op_limit, op_used + op_refund);
        if (spec.isBefore(.ISTHMUS)) {
            try std.testing.expectEqual(@as(u256, 0), settlement.operator_fee_vault);
            try std.testing.expectEqual(@as(u256, 0), op_limit);
        }

        // 0x7E deposit exemption.
        info.clearTxL1Cost();
        try std.testing.expectEqual(@as(u256, 0), try info.txCost(dep_env, gas_limit, spec));
        try std.testing.expectEqual(@as(u256, 0), try info.operatorFee(dep_env, gas_limit, spec));
        try std.testing.expectEqual(@as(u256, 0), try base.fees.upfrontCost(&info, spec, dep_env, gas_limit, gas_price, value));
        const dep_settle = try base.fees.settle(&info, spec, dep_env, gas_limit, gas_used, base_fee, gas_price);
        try std.testing.expectEqual(@as(u256, 0), dep_settle.total());

        // Invalid settlement inputs fail closed.
        if (gas_limit < std.math.maxInt(u64)) {
            try std.testing.expectError(
                error.GasUsedExceedsGasLimit,
                base.fees.settle(&info, spec, user_env, gas_limit, gas_limit + 1, base_fee, gas_price),
            );
        }
        if (base_fee > 0) {
            try std.testing.expectError(
                error.GasPriceBelowBaseFee,
                base.fees.settle(&info, spec, user_env, gas_limit, gas_used, base_fee, base_fee - 1),
            );
        }
    }
}

// ============================================================================
// 3. OP Stack EIP-1559 & DA Footprint
// ============================================================================

pub fn fuzzOpEip1559AndDaFootprint(_: void, input: []const u8) anyerror!void {
    const e1559 = op.eip1559;
    const daf = op.da_footprint;

    // 1. Fail-closed decoding of arbitrary bytes across all 9 OP specs.
    for (OP_SPECS_BEDROCK_TO_JOVIAN) |spec| {
        const res = e1559.decodeExtraData(spec, input) catch |err| switch (err) {
            error.InvalidExtraDataLength,
            error.InvalidExtraDataVersion,
            error.ZeroDenominator,
            error.ZeroElasticity,
            error.UnexpectedExtraData,
            error.ZeroGasTarget,
            error.MissingBlobGasUsed,
            error.BaseFeeOverflow,
            => continue,
        };
        if (spec.isBefore(.HOLOCENE)) {
            try std.testing.expect(res == null);
            try std.testing.expectEqual(@as(usize, 0), input.len);
        } else {
            const params = res.?;
            try std.testing.expect(params.denominator > 0);
            try std.testing.expect(params.elasticity > 0);
            var reencoded: [e1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
            const out = e1559.encodeExtraData(&reencoded, params);
            try std.testing.expectEqualSlices(u8, input, out);
        }
    }

    // 2. Structured encode/decode roundtrip + nextBaseFee invariants.
    const denom: u32 = @max(@as(u32, 1), readIntAt(u32, input, 0));
    const elast: u32 = @max(@as(u32, 1), readIntAt(u16, input, 4) % 64 + 1);
    const min_base_fee: u64 = readIntAt(u64, input, 6);

    var holo_buf: [e1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const holo_extra = e1559.encodeExtraData(&holo_buf, .{ .denominator = denom, .elasticity = elast });
    try std.testing.expectEqual(e1559.HOLOCENE_EXTRA_DATA_LEN, holo_extra.len);
    const holo_dec = (try e1559.decodeExtraData(.HOLOCENE, holo_extra)).?;
    try std.testing.expectEqual(denom, holo_dec.denominator);
    try std.testing.expectEqual(elast, holo_dec.elasticity);
    try std.testing.expect(holo_dec.min_base_fee == null);

    var jov_buf: [e1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const jov_extra = e1559.encodeExtraData(&jov_buf, .{
        .denominator = denom,
        .elasticity = elast,
        .min_base_fee = min_base_fee,
    });
    try std.testing.expectEqual(e1559.JOVIAN_EXTRA_DATA_LEN, jov_extra.len);
    const jov_dec = (try e1559.decodeExtraData(.JOVIAN, jov_extra)).?;
    try std.testing.expectEqual(denom, jov_dec.denominator);
    try std.testing.expectEqual(elast, jov_dec.elasticity);
    try std.testing.expectEqual(@as(?u64, min_base_fee), jov_dec.min_base_fee);

    // nextBaseFee invariants: floor, monotonicity, +1 step when metered > target.
    const target: u64 = @max(@as(u64, 1), readIntAt(u32, input, 14) % 30_000_000 + 1);
    const gas_limit: u64 = target * elast;
    const base_fee: u256 = readIntAt(u64, input, 18);
    const used_a: u64 = readIntAt(u32, input, 26) % (gas_limit + 1);
    const used_b: u64 = used_a + (readIntAt(u32, input, 30) % (gas_limit - used_a + 1));
    const blob_used: u64 = readIntAt(u32, input, 34) % (gas_limit + 1);
    const constants = e1559.Constants{ .elasticity = elast, .denominator = denom, .denominator_canyon = denom };

    const p_a = e1559.Parent{
        .gas_limit = gas_limit,
        .gas_used = used_a,
        .blob_gas_used = blob_used,
        .base_fee = base_fee,
        .extra_data = jov_extra,
    };
    const p_b = e1559.Parent{
        .gas_limit = gas_limit,
        .gas_used = used_b,
        .blob_gas_used = blob_used,
        .base_fee = base_fee,
        .extra_data = jov_extra,
    };

    const next_a = try e1559.nextBaseFee(constants, .JOVIAN, .JOVIAN, p_a);
    const next_b = try e1559.nextBaseFee(constants, .JOVIAN, .JOVIAN, p_b);
    // Floor at min_base_fee and monotonicity in gas_used.
    try std.testing.expect(next_a >= min_base_fee);
    try std.testing.expect(next_b >= min_base_fee);
    try std.testing.expect(next_a <= next_b);

    // Strictly +1 above parent.base_fee when metered > target (Holocene has no floor).
    const holo_above = e1559.Parent{
        .gas_limit = gas_limit,
        .gas_used = @min(gas_limit, target + 1),
        .base_fee = base_fee,
        .extra_data = holo_extra,
    };
    if (holo_above.gas_used > target) {
        const next_up = try e1559.nextBaseFee(constants, .HOLOCENE, .HOLOCENE, holo_above);
        try std.testing.expect(next_up >= base_fee + 1);
    }

    // 3. DA footprint invariants.
    const da_scalar: u16 = readIntAt(u16, input, 38);
    var dep_tx: [24]u8 = @splat(0x77);
    dep_tx[0] = op.constants.DEPOSIT_TRANSACTION_TYPE;
    try std.testing.expectEqual(@as(u64, 0), daf.txDaFootprint(&dep_tx, da_scalar));

    const slice_a = if (input.len > 0) input[0..@min(input.len, 64)] else &[_]u8{0x02};
    const slice_b = if (input.len > 64) input[64..@min(input.len, 128)] else &[_]u8{ 0x02, 0x01 };
    const fp_a = daf.txDaFootprint(slice_a, da_scalar);
    const fp_b = daf.txDaFootprint(slice_b, da_scalar);
    const block_txs = [_][]const u8{ &dep_tx, slice_a, &dep_tx, slice_b };
    const block_fp = daf.blockDaFootprint(&block_txs, da_scalar);
    try std.testing.expectEqual(fp_a +| fp_b, block_fp);

    try daf.validateBlockDaFootprint(block_fp, block_fp);
    if (block_fp > 0) {
        try std.testing.expectError(error.DaFootprintExceedsGasLimit, daf.validateBlockDaFootprint(block_fp, block_fp - 1));
    }
}

// ============================================================================
// 4. OP Stack Deposit State Machine & Precompiles
// ============================================================================

pub fn fuzzOpDepositAndPrecompiles(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const dep = op.deposit;
    const op_pre = op.precompiles;

    // 1. Deposit state-machine transitions across BEDROCK..JOVIAN.
    const mint_present = (readIntAt(u8, input, 0) & 1) != 0;
    const mint_val: ?u128 = if (mint_present) readIntAt(u128, input, 1) else null;
    const is_sys = (readIntAt(u8, input, 0) & 2) != 0;
    const is_call = (readIntAt(u8, input, 0) & 4) != 0;
    const source_hash: [32]u8 = @splat(if (input.len > 0) input[0] | 1 else 1);
    const parts = op.DepositTransactionParts.deposit(source_hash, mint_val, is_sys);

    const caller = dep.CallerState{
        .balance = readIntAt(u128, input, 17),
        .nonce = readIntAt(u64, input, 33),
    };
    const gas_limit = readIntAt(u64, input, 41);
    const gas_used = modAtMost(readIntAt(u64, input, 49), gas_limit);

    const pre = dep.preExecution(caller, parts, is_call);
    try std.testing.expectEqual(caller.balance +| (mint_val orelse 0), pre.balance);
    try std.testing.expectEqual(if (is_call) caller.nonce +| 1 else caller.nonce, pre.nonce);

    const failed_state = dep.failedDeposit(caller, parts);
    try std.testing.expectEqual(caller.balance +| (mint_val orelse 0), failed_state.balance);
    try std.testing.expectEqual(caller.nonce +| 1, failed_state.nonce);

    const outcomes = [_]dep.Outcome{ .success, .revert, .halt };
    for (OP_SPECS_BEDROCK_TO_JOVIAN) |spec| {
        if (is_sys and spec.isAtLeast(.REGOLITH)) {
            try std.testing.expectError(error.DepositSystemTxPostRegolith, dep.validate(spec, parts));
        } else {
            try dep.validate(spec, parts);
        }
        try std.testing.expectEqual(spec.isAtLeast(.REGOLITH), dep.refundsEnabled(spec));

        for (outcomes) |outcome| {
            const fin = dep.finalize(spec, parts, outcome, gas_limit, gas_used);
            if (spec.isAtLeast(.REGOLITH)) {
                if (outcome == .halt) {
                    try std.testing.expect(fin.failed);
                    try std.testing.expectEqual(gas_limit, fin.gas_used);
                } else {
                    try std.testing.expect(!fin.failed);
                    try std.testing.expectEqual(gas_used, fin.gas_used);
                }
            } else {
                try std.testing.expect(!fin.failed);
                if (is_sys and outcome == .success) {
                    try std.testing.expectEqual(@as(u64, 0), fin.gas_used);
                } else {
                    try std.testing.expectEqual(gas_limit, fin.gas_used);
                }
            }
        }
    }

    // 2. P256VERIFY RIP-7212 (3450 gas) vs 3449 (OutOfGas) vs EIP-7951 (6900 gas) parity.
    const p256_slice = input[0..@min(input.len, 192)];
    try std.testing.expectError(error.OutOfGas, op_pre.p256Verify(allocator, p256_slice, 3449));
    const rip_res = try op_pre.p256Verify(allocator, p256_slice, 3450);
    defer rip_res.deinit(allocator);
    const eip_res = try precompiles.p256verify.execute(allocator, p256_slice, 6900, 6900);
    defer eip_res.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 3450), rip_res.gas_used);
    try std.testing.expectEqual(@as(u64, 6900), eip_res.gas_used);
    try std.testing.expectEqualSlices(u8, eip_res.output, rip_res.output);

    // 3. Granite/Isthmus/Jovian limited(max_input, ...) boundary check: max_valid vs max_input + 1.
    // With gas_limit = 0, a valid-multiple input <= max_input reaches the inner precompile and
    // fails with OutOfGas, while max_input + 1 is rejected immediately by `limited` with InvalidInput.
    const LimitCase = struct {
        max_input: usize,
        max_valid_multiple: usize,
        func: *const op_pre.RawFn,
    };
    const cases = [_]LimitCase{
        .{ .max_input = op_pre.BN254_PAIRING_MAX_INPUT_GRANITE, .max_valid_multiple = (op_pre.BN254_PAIRING_MAX_INPUT_GRANITE / 192) * 192, .func = &op_pre.bn254PairingGranite },
        .{ .max_input = op_pre.BN254_PAIRING_MAX_INPUT_JOVIAN, .max_valid_multiple = op_pre.BN254_PAIRING_MAX_INPUT_JOVIAN, .func = &op_pre.bn254PairingJovian },
        .{ .max_input = op_pre.BLS12_G1_MSM_MAX_INPUT_ISTHMUS, .max_valid_multiple = op_pre.BLS12_G1_MSM_MAX_INPUT_ISTHMUS, .func = &op_pre.bls12G1MsmIsthmus },
        .{ .max_input = op_pre.BLS12_G1_MSM_MAX_INPUT_JOVIAN, .max_valid_multiple = op_pre.BLS12_G1_MSM_MAX_INPUT_JOVIAN, .func = &op_pre.bls12G1MsmJovian },
        .{ .max_input = op_pre.BLS12_G2_MSM_MAX_INPUT_ISTHMUS, .max_valid_multiple = op_pre.BLS12_G2_MSM_MAX_INPUT_ISTHMUS, .func = &op_pre.bls12G2MsmIsthmus },
        .{ .max_input = op_pre.BLS12_G2_MSM_MAX_INPUT_JOVIAN, .max_valid_multiple = op_pre.BLS12_G2_MSM_MAX_INPUT_JOVIAN, .func = &op_pre.bls12G2MsmJovian },
        .{ .max_input = op_pre.BLS12_PAIRING_MAX_INPUT_ISTHMUS, .max_valid_multiple = op_pre.BLS12_PAIRING_MAX_INPUT_ISTHMUS, .func = &op_pre.bls12PairingIsthmus },
        .{ .max_input = op_pre.BLS12_PAIRING_MAX_INPUT_JOVIAN, .max_valid_multiple = op_pre.BLS12_PAIRING_MAX_INPUT_JOVIAN, .func = &op_pre.bls12PairingJovian },
    };
    const chosen = cases[if (input.len > 0) input[0] % cases.len else 0];
    const buf = try allocator.alloc(u8, chosen.max_input + 1);
    defer allocator.free(buf);
    @memset(buf, 0);
    if (input.len > 0) {
        const copy_len = @min(input.len, 64);
        @memcpy(buf[0..copy_len], input[0..copy_len]);
    }
    try std.testing.expectError(error.InvalidInput, chosen.func(allocator, buf, 0));
    try std.testing.expectError(error.OutOfGas, chosen.func(allocator, buf[0..chosen.max_valid_multiple], 0));
}

// ============================================================================
// 5. OP Stack / Base Executor ETH Conservation & Rollback Atomicity
// ============================================================================

fn sumOpBalances(db: *Database, accounts: []const Address) !u256 {
    var total: u256 = 0;
    for (accounts) |addr| {
        total += try db.get_balance(addr.bytes);
    }
    total += try db.get_balance(op.constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes);
    total += try db.get_balance(op.constants.BASE_FEE_VAULT_ADDRESS.bytes);
    total += try db.get_balance(op.constants.L1_FEE_VAULT_ADDRESS.bytes);
    total += try db.get_balance(op.constants.OPERATOR_FEE_VAULT_ADDRESS.bytes);
    return total;
}

pub fn fuzzOpBaseExecutorConservation(_: void, input: []const u8) anyerror!void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();

    const spec = OP_SPECS_BEDROCK_TO_JOVIAN[input[0] % OP_SPECS_BEDROCK_TO_JOVIAN.len];
    const base_fee: u64 = @as(u64, input[1] % 200) + 1;

    var db = Database.init(allocator);
    defer db.deinit();

    const sender0 = makeTestAddr(0xA1, 1);
    const sender1 = makeTestAddr(0xA1, 2);
    const recv0 = makeTestAddr(0xB2, 1);
    const contract_ok = makeTestAddr(0xC3, 1);
    const contract_rev = makeTestAddr(0xC3, 2);
    const contract_halt = makeTestAddr(0xC3, 3);
    const tracked = [_]Address{ sender0, sender1, recv0, contract_ok, contract_rev, contract_halt };

    const initial_fund: u256 = 10_000_000_000_000_000_000;
    try db.set_account(sender0.bytes, .{ .balance = initial_fund, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
    try db.set_account(sender1.bytes, .{ .balance = initial_fund, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });

    // Contract 1: SSTORE(0, CALLVALUE); STOP
    const code_ok = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x00 };
    // Contract 2: REVERT(0, 0)
    const code_rev = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xfd };
    // Contract 3: INVALID
    const code_halt = [_]u8{0xfe};
    try db.set_account(contract_ok.bytes, .{ .balance = 0, .code_hash = try db.set_code(&code_ok), .storage_root = ZERO32, .nonce = 1 });
    try db.set_account(contract_rev.bytes, .{ .balance = 0, .code_hash = try db.set_code(&code_rev), .storage_root = ZERO32, .nonce = 1 });
    try db.set_account(contract_halt.bytes, .{ .balance = 0, .code_hash = try db.set_code(&code_halt), .storage_root = ZERO32, .nonce = 1 });

    var host = evm_host.Host.init(allocator, &db, .{
        .chain_id = 8453,
        .number = 100,
        .timestamp = 1_750_000_000,
        .gas_limit = 30_000_000,
        .coinbase = op.constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = base_fee,
    });
    defer host.deinit();

    var info = L1BlockInfo.empty();
    info.l1_base_fee = 1_000;
    info.l1_fee_overhead = 188;
    info.l1_base_fee_scalar = 2_000;
    info.l1_blob_base_fee = 100;
    info.l1_blob_base_fee_scalar = 1_000;
    info.operator_fee_scalar = 5;
    info.operator_fee_constant = 100;
    info.da_footprint_gas_scalar = 400;

    // Pre-sign one valid EIP-7702 authorization for type 0x04 testing.
    const crypto_mod = primitives.crypto.Crypto;
    const auth_key: crypto_mod.PrivateKey = @splat(0x37);
    const auth_addr = (try crypto_mod.unaudited_getPublicKey(auth_key)).toAddress();
    try db.set_account(auth_addr.bytes, .{ .balance = 0, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
    var auth_tuple = try primitives.Authorization.createAuthorization(allocator, 8453, contract_ok, 0, auth_key);
    auth_tuple.v -= 27;
    const auth_list = [_]executor.Authorization{auth_tuple};

    const all_tracked = tracked ++ [_]Address{auth_addr};
    var expected_total: u256 = try sumOpBalances(&db, &all_tracked);

    const targets = [_]Address{ recv0, contract_ok, contract_rev, contract_halt };
    var idx: usize = 2;
    var step: usize = 0;
    while (idx + 6 <= input.len and step < 12) : ({
        idx += 6;
        step += 1;
    }) {
        const kind = input[idx] % 5; // 0: legacy, 1: 2930, 2: 1559, 3: 7702, 4: deposit
        const sender = if ((input[idx + 1] & 1) == 0) sender0 else sender1;
        const target = targets[input[idx + 2] % targets.len];
        const value: u256 = @as(u256, input[idx + 3]) * 100;
        const force_bad = (input[idx + 1] & 0x80) != 0;
        const gas_limit: u64 = if (force_bad and kind != 4)
            10_000 // below intrinsic gas -> invalid user tx
        else
            150_000 + @as(u64, input[idx + 4]) * 500;
        const sender_nonce = try db.get_nonce(sender.bytes);
        const tx_nonce: u64 = if (force_bad and (input[idx + 1] & 0x40) != 0) sender_nonce + 5 else sender_nonce;

        const root_before = try db.get_state_root();
        var env_buf: [8]u8 = .{ 0, input[idx], input[idx + 1], input[idx + 2], input[idx + 3], input[idx + 4], input[idx + 5], 0xaa };
        var mint_this: u128 = 0;

        var tx = executor.Transaction{
            .sender = sender,
            .envelope = &env_buf,
            .gas_limit = gas_limit,
            .base_fee = base_fee,
            .value = value,
            .nonce = tx_nonce,
            .to = target,
            .is_call = true,
        };

        switch (kind) {
            0 => {
                env_buf[0] = 0x00;
                tx.fee = .{ .legacy = if (force_bad and (input[idx + 1] & 0x20) != 0) base_fee - 1 else base_fee + 10 };
            },
            1 => {
                env_buf[0] = 0x01;
                tx.fee = .{ .legacy = base_fee + 5 };
            },
            2 => {
                env_buf[0] = 0x02;
                tx.fee = .{ .dynamic = .{ .max_fee_per_gas = base_fee + 20, .max_priority_fee_per_gas = 5 } };
            },
            3 => {
                env_buf[0] = 0x04;
                tx.fee = .{ .dynamic = .{ .max_fee_per_gas = base_fee + 20, .max_priority_fee_per_gas = 5 } };
                tx.authorization_list = &auth_list;
            },
            else => {
                env_buf[0] = op.constants.DEPOSIT_TRANSACTION_TYPE;
                tx.fee = .{ .legacy = 0 };
                mint_this = @as(u128, input[idx + 5]) * 1_000;
                const is_sys = (input[idx + 1] & 0x10) != 0;
                tx.deposit = op.DepositTransactionParts.deposit(@splat(@as(u8, @truncate(step + 1))), mint_this, is_sys);
            },
        }

        const exec_res = executor.execute(&host, info, spec, tx, op.constants.SEQUENCER_FEE_VAULT_ADDRESS);
        if (exec_res) |_| {
            expected_total += mint_this;
            const total_after = try sumOpBalances(&db, &all_tracked);
            try std.testing.expectEqual(expected_total, total_after);
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                // Invalid tx error must leave state root bit-identical.
                const root_after = try db.get_state_root();
                try std.testing.expectEqualSlices(u8, &root_before, &root_after);
                const total_after = try sumOpBalances(&db, &all_tracked);
                try std.testing.expectEqual(expected_total, total_after);
            },
        }
        try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

// ============================================================================
// 6. Arbitrum ABI & ArbAddressTable
// ============================================================================

fn noopArbBalance(_: ?*anyopaque, _: Address) anyerror!u256 {
    return 0;
}
fn noopArbCode(_: ?*anyopaque, _: std.mem.Allocator, _: Address) anyerror![]u8 {
    return &.{};
}
fn noopArbLog(_: ?*anyopaque, _: Address, _: []const u256, _: []const u8) anyerror!void {}
fn noopArbAmt(_: ?*anyopaque, _: Address, _: u256) anyerror!void {}

const NOOP_ARB_HOST = arb.precompiles.HostCallbacks{
    .get_balance = noopArbBalance,
    .get_code = noopArbCode,
    .emit_log = noopArbLog,
    .burn_balance = noopArbAmt,
    .credit_balance = noopArbAmt,
};

pub fn fuzzArbAbiAndAddressTable(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const abi = arb.abi;
    const tbl = arb.precompiles_table;

    // 1. Arbitrary bytes into abi.readDynamicBytes + explicit huge offset/len overflow guards.
    for (0..4) |w| {
        if (abi.readDynamicBytes(input, w)) |slice| {
            try std.testing.expect(slice.len <= input.len);
        }
    }
    var overflow_buf: [96]u8 = @splat(0xFF);
    try std.testing.expect(abi.readDynamicBytes(&overflow_buf, 0) == null);
    abi.writeWord(overflow_buf[0..32], 32); // valid offset, huge len = maxInt(u256)
    try std.testing.expect(abi.readDynamicBytes(&overflow_buf, 0) == null);
    abi.writeWord(overflow_buf[32..64], std.math.maxInt(usize));
    try std.testing.expect(abi.readDynamicBytes(&overflow_buf, 0) == null);
    abi.writeWord(overflow_buf[0..32], std.math.maxInt(usize) - 16);
    try std.testing.expect(abi.readDynamicBytes(&overflow_buf, 0) == null);

    // 2. encodeRlpU64 / decodeRlpU64 roundtrip + non-canonical RLP rejection.
    const test_vals = [_]u64{
        0,
        1,
        0x7f,
        0x80,
        0xff,
        0x100,
        std.math.maxInt(u64),
        readIntAt(u64, input, 0),
        readIntAt(u32, input, 8),
    };
    for (test_vals) |val| {
        var enc: [21]u8 = undefined;
        const n = tbl.encodeRlpU64(&enc, val);
        try std.testing.expect(n >= 1 and n <= 9);
        const dec = tbl.decodeRlpU64(enc[0..n], 0) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(val, dec.value);
        try std.testing.expectEqual(n, dec.next_offset);
    }
    // Non-canonical RLP rejection.
    try std.testing.expect(tbl.decodeRlpU64(&.{0x00}, 0) == null);
    try std.testing.expect(tbl.decodeRlpU64(&.{ 0x81, 0x00 }, 0) == null);
    try std.testing.expect(tbl.decodeRlpU64(&.{ 0x81, 0x7f }, 0) == null);
    try std.testing.expect(tbl.decodeRlpU64(&.{ 0x82, 0x00, 0x80 }, 0) == null);
    try std.testing.expect(tbl.decodeRlpU64(&.{ 0x89, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, 0) == null);
    try std.testing.expect(tbl.decodeRlpU64(&.{ 0x82, 0x01 }, 0) == null); // truncated
    if (input.len > 0) {
        if (tbl.decodeRlpU64(input, 0)) |dec| {
            var reenc: [21]u8 = undefined;
            const n = tbl.encodeRlpU64(&reenc, dec.value);
            try std.testing.expectEqual(n, dec.next_offset);
            try std.testing.expectEqualSlices(u8, reenc[0..n], input[0..n]);
        }
    }

    // 3. Arbitrary fuzz bytes into executeArbAddressTable + compress/decompress roundtrip.
    var arbos = arb.ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    var ctx = arb.PrecompileContext{ .arbos = &arbos, .host = NOOP_ARB_HOST };

    const raw_res = try tbl.executeArbAddressTable(&ctx, allocator, input, 100_000);
    defer if (raw_res.output.len > 0) allocator.free(raw_res.output);

    var addr_bytes: [20]u8 = @splat(0);
    if (input.len > 0) {
        const n = @min(input.len, 20);
        @memcpy(addr_bytes[0..n], input[0..n]);
    }
    const target_addr = Address{ .bytes = addr_bytes };

    // Compress unregistered -> decompress -> matches target_addr.
    for ([_]bool{ false, true }) |register_first| {
        if (register_first) {
            const reg_in = try abi.encodeCall(allocator, tbl.SEL_REGISTER, &.{target_addr.toU256()});
            defer allocator.free(reg_in);
            const reg_out = try tbl.executeArbAddressTable(&ctx, allocator, reg_in, 100_000);
            defer if (reg_out.output.len > 0) allocator.free(reg_out.output);
            try std.testing.expect(reg_out.success);
        }
        const comp_in = try abi.encodeCall(allocator, tbl.SEL_COMPRESS, &.{target_addr.toU256()});
        defer allocator.free(comp_in);
        const comp_out = try tbl.executeArbAddressTable(&ctx, allocator, comp_in, 100_000);
        defer if (comp_out.output.len > 0) allocator.free(comp_out.output);
        try std.testing.expect(comp_out.success);
        const compressed = abi.readDynamicBytes(comp_out.output, 0) orelse return error.TestUnexpectedResult;

        // Build decompress(bytes, uint256) calldata: head = [offset=64, start=0], tail = len || compressed.
        const padded = try abi.pad32(compressed.len);
        const dec_in = try allocator.alloc(u8, 4 + 64 + 32 + padded);
        defer allocator.free(dec_in);
        @memset(dec_in, 0);
        @memcpy(dec_in[0..4], &tbl.SEL_DECOMPRESS);
        abi.writeWord(dec_in[4..36], 64);
        abi.writeWord(dec_in[36..68], 0);
        abi.writeWord(dec_in[68..100], compressed.len);
        @memcpy(dec_in[100 .. 100 + compressed.len], compressed);

        const dec_out = try tbl.executeArbAddressTable(&ctx, allocator, dec_in, 100_000);
        defer if (dec_out.output.len > 0) allocator.free(dec_out.output);
        try std.testing.expect(dec_out.success);
        try std.testing.expectEqual(target_addr.toU256(), abi.readWord(dec_out.output, 0).?);
        try std.testing.expectEqual(@as(u256, compressed.len), abi.readWord(dec_out.output, 1).?);
    }
}

// ============================================================================
// 7. Arbitrum 2D Gas Model & Backlog Pricing
// ============================================================================

pub fn fuzzArbGasModelAndBacklog(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const gm = arb.gas_model;

    // 1. estimateBrotli0Size bounds.
    try std.testing.expectEqual(@as(u64, 0), gm.estimateBrotli0Size(&.{}));
    const est = gm.estimateBrotli0Size(input);
    if (input.len == 0) {
        try std.testing.expectEqual(@as(u64, 0), est);
    } else {
        try std.testing.expect(est >= 1);
        try std.testing.expect(est <= @as(u64, @intCast(input.len)) + 16);
    }

    // 2. gas_model.settle exact wei conservation.
    const gas_limit: u64 = readIntAt(u64, input, 0);
    const l1_poster_gas: u64 = modAtMost(readIntAt(u64, input, 8), gas_limit);
    const rem_gas: u64 = gas_limit - l1_poster_gas;
    const l2_before: u64 = modAtMost(readIntAt(u64, input, 16), rem_gas);
    const refund_counter: u64 = readIntAt(u64, input, 24);
    const l2_base_fee: u256 = readIntAt(u64, input, 32);
    const eff_price: u256 = readIntAt(u64, input, 40);

    if (gm.settle(gas_limit, l1_poster_gas, l2_before, refund_counter, eff_price, l2_base_fee)) |s| {
        const lhs: u512 = @as(u512, s.caller_refund) + @as(u512, s.l1_poster_fee) +
            @as(u512, s.l2_base_fee_paid) + @as(u512, s.l2_surplus_fee_paid);
        const rhs: u512 = @as(u512, gas_limit) * eff_price;
        try std.testing.expectEqual(rhs, lhs);
        try std.testing.expect(s.total_gas_used <= gas_limit);
    } else |err| switch (err) {
        error.GasUsedExceedsGasLimit, error.FeeOverflow => {},
        else => return err,
    }

    // 3. approxExpBasisPoints monotonicity & >= 10_000 floor.
    const v1: u64 = readIntAt(u32, input, 48);
    const v2: u64 = v1 +| @as(u64, readIntAt(u32, input, 52));
    const acc: u64 = @as(u64, readIntAt(u8, input, 56) % 8);
    const exp1 = gm.approxExpBasisPoints(v1, acc);
    const exp2 = gm.approxExpBasisPoints(v2, acc);
    try std.testing.expect(exp1 >= 10_000);
    try std.testing.expect(exp2 >= 10_000);
    try std.testing.expect(exp1 <= exp2);

    // 4. updatePricingModel floor: l2_base_fee >= min_l2_base_fee across arbitrary steps.
    var arbos = arb.ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    var idx: usize = 0;
    while (idx + 8 <= input.len and idx < 64) : (idx += 8) {
        const gas_add: u64 = readIntAt(u32, input, idx) * @as(u64, 1_000);
        const dt: u64 = readIntAt(u32, input, idx + 4) % 100;
        gm.addGasUsed(&arbos, gas_add);
        gm.updatePricingModel(&arbos, dt);
        try std.testing.expect(arbos.l2_base_fee >= arbos.min_l2_base_fee);
    }
}

// ============================================================================
// 8. ArbOsState Stateful Model Checker & All 8 Arbitrum Precompiles
// ============================================================================

const ShadowState = struct {
    addr_count: u64 = 0,
    send_count: usize = 0,
    redeem_count: usize = 0,
    ticket_active: [4]bool = @splat(false),
    ticket_timeout: [4]u64 = @splat(0),
};

pub fn fuzzArbOsStateAndPrecompiles(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const pre = arb.precompiles;

    // Part A: Stateful command-sequence fuzzing of ArbOsState vs ShadowState.
    var arbos = arb.ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();

    var shadow = ShadowState{};
    var snap_stack = std.ArrayList(struct { id: usize, shadow: ShadowState }).empty;
    defer snap_stack.deinit(allocator);

    const addrs = [_]Address{
        makeTestAddr(0x11, 1),
        makeTestAddr(0x11, 2),
        makeTestAddr(0x11, 3),
        makeTestAddr(0x11, 4),
    };
    const tickets = [_][32]u8{
        @splat(0xA1),
        @splat(0xA2),
        @splat(0xA3),
        @splat(0xA4),
    };
    const beneficiary = makeTestAddr(0xBE, 1);

    var i: usize = 0;
    while (i + 2 <= input.len and i < 128) : (i += 2) {
        const op_code = input[i] % 9;
        const arg = input[i + 1];
        const slot = arg % 4;
        switch (op_code) {
            0 => { // snapshot
                if (snap_stack.items.len < 6) {
                    const id = try arbos.snapshot();
                    try snap_stack.append(allocator, .{ .id = id, .shadow = shadow });
                }
            },
            1 => { // commit
                if (snap_stack.pop()) |top| {
                    arbos.commit(top.id);
                }
            },
            2 => { // rollback
                if (snap_stack.pop()) |top| {
                    arbos.rollback(top.id);
                    shadow = top.shadow;
                }
            },
            3 => { // registerAddress
                const existed = arbos.addressExists(addrs[slot]);
                const idx = try arbos.registerAddress(addrs[slot]);
                if (!existed) {
                    try std.testing.expectEqual(shadow.addr_count, idx);
                    shadow.addr_count += 1;
                }
            },
            4 => { // recordL2ToL1Send
                const entry = try arbos.recordL2ToL1Send(addrs[slot], beneficiary, arg, input[i .. i + 2]);
                try std.testing.expectEqual(@as(u64, @intCast(shadow.send_count)), entry.position);
                shadow.send_count += 1;
            },
            5 => { // submitRetryable
                if (arbos.submitRetryable(tickets[slot], addrs[slot], beneficiary, 100, input[i .. i + 2], beneficiary)) |t| {
                    shadow.ticket_active[slot] = true;
                    shadow.ticket_timeout[slot] = t.timeout;
                } else |err| switch (err) {
                    error.TicketAlreadyExists => {},
                    else => return err,
                }
            },
            6 => { // redeemRetryable
                if (arbos.redeemRetryable(tickets[slot], 50_000, beneficiary)) |_| {
                    try std.testing.expect(shadow.ticket_active[slot]);
                    shadow.redeem_count += 1;
                } else |err| switch (err) {
                    error.NoTicketWithID => {},
                    else => return err,
                }
            },
            7 => { // completeRetryable
                if (arbos.completeRetryable(tickets[slot])) {
                    shadow.ticket_active[slot] = false;
                } else |err| switch (err) {
                    error.NoTicketWithID => {},
                    else => return err,
                }
            },
            else => { // cancelRetryable
                const caller = if ((arg & 0x80) != 0) beneficiary else addrs[slot];
                if (arbos.cancelRetryable(tickets[slot], caller)) |_| {
                    try std.testing.expect(caller.equals(beneficiary));
                    shadow.ticket_active[slot] = false;
                } else |err| switch (err) {
                    error.NoTicketWithID, error.UnauthorizedCancel => {},
                    else => return err,
                }
            },
        }

        // Verify shadow parity after every command.
        try std.testing.expectEqual(shadow.addr_count, arbos.addressTableSize());
        try std.testing.expectEqual(shadow.send_count, arbos.l2_to_l1_sends.items.len);
        try std.testing.expectEqual(shadow.redeem_count, arbos.scheduled_redeems.items.len);
        for (0..4) |t_idx| {
            const active = arbos.getActiveTicket(tickets[t_idx]);
            if (shadow.ticket_active[t_idx] and arbos.timestamp < shadow.ticket_timeout[t_idx]) {
                try std.testing.expect(active != null);
            } else {
                try std.testing.expect(active == null);
            }
        }
    }
    while (snap_stack.pop()) |top| {
        arbos.commit(top.id);
    }

    // Part B: Arbitrary calldata across all 8 Arbitrum precompiles with fail-closed guards.
    // Check value > 0 (for non-ArbSys), is_static == true, and caller_known == false never mutate state.
    const addr_before = arbos.addressTableSize();
    const sends_before = arbos.l2_to_l1_sends.items.len;
    const redeems_before = arbos.scheduled_redeems.items.len;

    const guards = [_]pre.CallFrameInfo{
        .{ .caller = addrs[0], .value = 1, .is_static = false, .caller_known = true },
        .{ .caller = addrs[0], .value = 0, .is_static = true, .caller_known = true },
        .{ .caller = addrs[0], .value = 0, .is_static = false, .caller_known = false },
    };
    for (pre.PRECOMPILE_ADDRESSES) |p_addr| {
        for (guards) |frame| {
            // ArbSys allows payable sendTxToL1/withdrawEth when non-static & caller_known; skip value>0 mutation check on ArbSys.
            if (p_addr.equals(arb.chain_config.ARBSYS_ADDRESS) and frame.value > 0 and !frame.is_static and frame.caller_known) {
                continue;
            }
            var ctx = pre.PrecompileContext{
                .arbos = &arbos,
                .host = NOOP_ARB_HOST,
                .direct_frame = frame,
            };
            const res = try pre.execute(p_addr, &ctx, allocator, input, 100_000);
            defer if (res.output.len > 0) allocator.free(res.output);
            if (!p_addr.equals(arb.chain_config.ARBSYS_ADDRESS) and frame.value > 0) {
                try std.testing.expect(!res.success);
            }
            try std.testing.expectEqual(addr_before, arbos.addressTableSize());
            try std.testing.expectEqual(sends_before, arbos.l2_to_l1_sends.items.len);
            try std.testing.expectEqual(redeems_before, arbos.scheduled_redeems.items.len);
        }
    }
}

// ============================================================================
// 9. Arbitrum Host & L1->L2 Alias Conservation
// ============================================================================

fn sumArbBalances(db: *Database, accounts: []const Address, escrows: []const [32]u8, network_fee: Address) !u256 {
    var total: u256 = 0;
    for (accounts) |addr| {
        total += try db.get_balance(addr.bytes);
    }
    for (escrows) |tid| {
        total += try db.get_balance(arb.chain_config.retryableEscrowAddress(tid).bytes);
    }
    total += try db.get_balance(network_fee.bytes);
    total += try db.get_balance(arb.chain_config.L1_PRICER_FUNDS_POOL_ADDRESS.bytes);
    return total;
}

pub fn fuzzArbHostAndAliasConservation(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const cc = arb.chain_config;

    // 1. L1->L2 alias bijection on arbitrary 20-byte address.
    var raw_addr: [20]u8 = @splat(0);
    if (input.len > 0) {
        const n = @min(input.len, 20);
        @memcpy(raw_addr[0..n], input[0..n]);
    }
    const addr = Address{ .bytes = raw_addr };
    try std.testing.expect(cc.undoL1ToL2Alias(cc.applyL1ToL2Alias(addr)).equals(addr));
    try std.testing.expect(cc.applyL1ToL2Alias(cc.undoL1ToL2Alias(addr)).equals(addr));

    if (input.len < 8) return;

    // 2. Random sequence of Arbitrum tx types with total ETH + escrow + fee-pool conservation.
    var db = Database.init(allocator);
    defer db.deinit();
    var arbos = arb.ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    const network_fee = makeTestAddr(0xFE, 1);
    arbos.network_fee_account = network_fee;
    arbos.l1_base_fee_estimate = 1_000;
    arbos.l2_base_fee = 10_000_000;

    var host = arb_host.Host.init(allocator, &db, &arbos);
    defer host.deinit();

    const user0 = makeTestAddr(0xA0, 1);
    const user1 = cc.applyL1ToL2Alias(makeTestAddr(0xA0, 2));
    const recv0 = makeTestAddr(0xB0, 1);
    const contract_ok = makeTestAddr(0xC0, 1);
    const contract_halt = makeTestAddr(0xC0, 2);

    const fund: u256 = 10_000_000_000_000_000_000;
    try db.set_account(user0.bytes, .{ .balance = fund, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
    try db.set_account(user1.bytes, .{ .balance = fund, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });

    const code_ok = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x00 };
    const code_halt = [_]u8{0xfe};
    try db.set_account(contract_ok.bytes, .{ .balance = 0, .code_hash = try db.set_code(&code_ok), .storage_root = ZERO32, .nonce = 1 });
    try db.set_account(contract_halt.bytes, .{ .balance = 0, .code_hash = try db.set_code(&code_halt), .storage_root = ZERO32, .nonce = 1 });

    const accounts = [_]Address{ user0, user1, recv0, contract_ok, contract_halt };
    const ticket_ids = [_][32]u8{
        @splat(0x31),
        @splat(0x32),
        @splat(0x33),
        @splat(0x34),
    };
    const targets = [_]Address{ recv0, contract_ok, contract_halt };
    var expected_total: u256 = try sumArbBalances(&db, &accounts, &ticket_ids, network_fee);

    var idx: usize = 0;
    var step: usize = 0;
    while (idx + 5 <= input.len and step < 12) : ({
        idx += 5;
        step += 1;
    }) {
        const tx_kind = input[idx] % 7;
        const sender = if ((input[idx + 1] & 1) == 0) user0 else user1;
        const target = targets[input[idx + 2] % targets.len];
        const value: u256 = @as(u256, input[idx + 3]) * 100;
        const tid = ticket_ids[input[idx + 4] % ticket_ids.len];
        const price = @max(arbos.l2_base_fee, arbos.min_l2_base_fee);
        const nonce = try db.get_nonce(sender.bytes);

        var minted: u256 = 0;
        var start_call: ?[]u8 = null;
        defer if (start_call) |buf| allocator.free(buf);

        const tx: arb_host.Transaction = switch (tx_kind) {
            0 => .{ // signed user tx
                .arb_type = null,
                .sender = sender,
                .to = target,
                .value = value,
                .gas_limit = 200_000,
                .max_fee_per_gas = price + 1_000,
                .nonce = nonce,
                .envelope = input[idx .. idx + 5],
            },
            1 => blk: { // deposit (0x64)
                minted = value;
                break :blk .{
                    .arb_type = .deposit,
                    .sender = sender,
                    .to = target,
                    .value = value,
                };
            },
            2 => .{ // unsigned (0x65)
                .arb_type = .unsigned,
                .sender = sender,
                .to = target,
                .value = value,
                .gas_limit = 150_000,
                .max_fee_per_gas = price,
                .nonce = nonce,
            },
            3 => .{ // contract (0x66)
                .arb_type = .contract,
                .sender = sender,
                .to = target,
                .value = value,
                .gas_limit = 150_000,
                .max_fee_per_gas = price,
            },
            4 => blk: { // submit_retryable (0x69)
                const dep_val: u256 = 1_000_000_000_000_000;
                minted = dep_val;
                break :blk .{
                    .arb_type = .submit_retryable,
                    .sender = sender,
                    .to = target,
                    .value = value,
                    .gas_limit = if ((input[idx + 1] & 2) != 0) 120_000 else 0,
                    .max_fee_per_gas = price,
                    .ticket_id = tid,
                    .deposit_value = dep_val,
                    .max_submission_fee = 5_000_000,
                    .beneficiary = sender,
                    .refund_to = sender,
                };
            },
            5 => .{ // retry (0x68)
                .arb_type = .retry,
                .sender = sender,
                .ticket_id = tid,
                .gas_limit = 120_000,
                .refund_to = sender,
            },
            else => blk: { // internal startBlock (0x6a)
                start_call = try arb.abi.encodeCall(
                    allocator,
                    arb.abi.selector("startBlock(uint256,uint64,uint64,uint64)"),
                    &.{ 1_000 + @as(u256, input[idx + 3]), arbos.l1_block_number + 1, arbos.l2_block_number + 1, @as(u256, input[idx + 4] % 20) },
                );
                break :blk .{
                    .arb_type = .internal,
                    .sender = cc.ARBOS_ADDRESS,
                    .input = start_call.?,
                };
            },
        };

        if (host.execute(tx)) |_| {
            expected_total += minted;
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }

        const total_after = try sumArbBalances(&db, &accounts, &ticket_ids, network_fee);
        try std.testing.expectEqual(expected_total, total_after);
        try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

// ============================================================================
// std.testing.fuzz Corpus Targets
// ============================================================================

fn repeat(comptime s: []const u8, comptime n: usize) [s.len * n]u8 {
    var out: [s.len * n]u8 = undefined;
    for (0..n) |i| {
        @memcpy(out[i * s.len .. (i + 1) * s.len], s);
    }
    return out;
}

test "fuzz OP FastLZ and Fjord DA" {
    const a12 = [_]u8{0x02} ++ @as([12]u8, @splat('A'));
    const b13 = [_]u8{0x02} ++ @as([13]u8, @splat('B'));
    const z300 = [_]u8{0x02} ++ @as([300]u8, @splat(0));
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpFastLzAndFjordDa), .{
        .corpus = &.{
            "",
            "\x02\xfa\xca\xde",
            &a12,
            &b13,
            &z300,
            "\x7e\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d",
        },
    });
}

test "fuzz OP L1BlockInfo and Base fees" {
    const z80: [80]u8 = @splat(0);
    const pat96 = comptime repeat("\x01\x02\x03\x04\x05\x06\x07\x08", 12);
    const ff96: [96]u8 = @splat(0xff);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpL1BlockInfoAndFees), .{
        .corpus = &.{
            "",
            &z80,
            &pat96,
            &ff96,
        },
    });
}

test "fuzz OP EIP-1559 extraData and DA footprint" {
    const b128: [128]u8 = @splat(0x02);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpEip1559AndDaFootprint), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\xfa\x00\x00\x00\x06",
            "\x01\x00\x00\x00\xfa\x00\x00\x00\x06\x00\x00\x00\x00\x00\x0f\x42\x40",
            "\x01\x00\x00\x00\x00\x00\x00\x00\x06\x00\x00\x00\x00\x00\x0f\x42\x40",
            &b128,
        },
    });
}

test "fuzz OP deposit state machine and precompiles" {
    const z64: [64]u8 = @splat(0);
    const s160: [160]u8 = @splat(0x07);
    const pat96 = comptime repeat("\x03\xff\xff\xff\xff\xff\xff\xff", 12);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpDepositAndPrecompiles), .{
        .corpus = &.{
            "",
            &z64,
            &s160,
            &pat96,
        },
    });
}

test "fuzz OP/Base executor ETH conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpBaseExecutorConservation), .{
        .corpus = &.{
            "\x08\x0a\x00\x00\x00\x01\x02\x03\x04\x01\x01\x02\x03\x04",
            "\x00\x01\x04\x10\x02\x05\x01\x09\x03\x00\x01\x01\x01\x01",
            "\x07\x05\x02\x80\x03\x01\x00\x00\x01\xc0\x00\x02\x05\x02",
        },
    });
}

test "fuzz Arbitrum ABI and ArbAddressTable" {
    const rlp21 = [_]u8{0x94} ++ @as([20]u8, @splat(0xab));
    const ff96: [96]u8 = @splat(0xff);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArbAbiAndAddressTable), .{
        .corpus = &.{
            "",
            "\x80",
            "\x00",
            "\x81\x7f",
            "\x82\x00\x80",
            &rlp21,
            &ff96,
        },
    });
}

test "fuzz Arbitrum 2D gas model and backlog pricing" {
    const z64: [64]u8 = @splat(0);
    const pat64 = comptime repeat("\x01\x02\x03\x04\x05\x06\x07\x08", 8);
    const ff64: [64]u8 = @splat(0xff);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArbGasModelAndBacklog), .{
        .corpus = &.{
            "",
            &z64,
            &pat64,
            &ff64,
        },
    });
}

test "fuzz ArbOsState model and all 8 Arbitrum precompiles" {
    const send_call = [_]u8{ 0x92, 0x8c, 0x16, 0x9a } ++ @as([64]u8, @splat(0));
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArbOsStateAndPrecompiles), .{
        .corpus = &.{
            "",
            "\x00\x00\x03\x00\x04\x01\x05\x02\x06\x02\x02\x00",
            "\x00\x00\x05\x00\x07\x00\x08\x80\x01\x00",
            &send_call,
        },
    });
}

test "fuzz Arbitrum host and alias ETH conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArbHostAndAliasConservation), .{
        .corpus = &.{
            "\x01\x00\x00\x05\x00\x00\x00\x01\x02\x00\x04\x03\x01\x01\x00\x06\x00\x00\x02\x03",
            "\x02\x01\x02\x0a\x01\x03\x00\x01\x04\x02\x04\x00\x00\x01\x01\x05\x01\x00\x01\x01",
        },
    });
}
