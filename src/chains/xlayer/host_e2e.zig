//! End-to-end tests for `XLayerHost`: real Guillotine EVM + X Layer consensus rules.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`).

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_mod = @import("host.zig");

const xl = evm.chains.xlayer;
const sc = xl.system_contracts;
const XLayerHost = host_mod.XLayerHost;
const Transaction = host_mod.Transaction;
const DepositParts = host_mod.DepositParts;
const Block = host_mod.Block;
const Address = primitives.Address;
const Database = evm.Database;

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const OKB = sc.OKB;
/// Mainnet block 77,787,731: Jovian, 210M gas, base fee at the 20,000,000 wei minimum.
const BASE_FEE: u64 = 20_000_000;
/// Type-2 envelope whose FastLZ estimate is the 100-byte minimum.
const ENVELOPE = [_]u8{0x02} ++ @as([150]u8, @splat(0x11));
const DEPOSIT_ENVELOPE = [_]u8{ 0x7e, 0x01, 0x02 };

fn seedEoa(db: *Database, addr: Address, balance: u256) !void {
    try db.set_account(addr.bytes, .{
        .balance = balance,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn seedContract(db: *Database, addr: Address, code: []const u8) !void {
    const hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
}

fn jovianBlock() Block {
    return .{
        .chain_id = 196,
        .number = 77_787_731,
        .timestamp = 1_796_556_767,
        .gas_limit = 210_000_000,
        .coinbase = sc.SEQUENCER_FEE_VAULT,
        .base_fee = BASE_FEE,
    };
}

fn isthmusBlock() Block {
    var block = jovianBlock();
    block.number = xl.hardforks.MAINNET.genesis_block + 1;
    block.timestamp = xl.hardforks.MAINNET.genesis_timestamp + 1;
    block.gas_limit = 50_000_000;
    return block;
}

fn userTx(to: ?Address, nonce: u64, gas_limit: u64, value: u256, input: []const u8) Transaction {
    return .{
        .sender = SENDER,
        .envelope = &ENVELOPE,
        .gas_limit = gas_limit,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 30_000_000, .max_priority_fee_per_gas = 5_000_000 } },
        .base_fee = BASE_FEE,
        .value = value,
        .nonce = nonce,
        .to = to,
        .input = input,
        .is_call = to != null,
    };
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

test "E2E XLayer: OKB transfer pays BaseFeeVault and SequencerFeeVault, zero L1 fee under observed L1Block" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * OKB);
    var host = try XLayerHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, jovianBlock());
    defer host.deinit();
    try host.applyL1Attributes(xl.L1FeeParams.OBSERVED);

    const tx = userTx(RECIPIENT, 0, 50_000, OKB, &.{});
    var receipt = try host.execute(tx);
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 25_000_000), receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 21_000 * 20_000_000), receipt.base_fee_paid);
    try testing.expectEqual(@as(u256, 21_000 * 5_000_000), receipt.priority_fee_paid);
    try testing.expectEqual(@as(u256, 0), receipt.l1_fee_paid);
    try testing.expectEqual(@as(u256, 0), receipt.operator_fee_paid);
    // 100-byte minimum estimate at the observed 400 gas/byte DA footprint scalar.
    try testing.expectEqual(@as(u64, 40_000), try host.daFootprint(tx));

    try testing.expectEqual(OKB, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(receipt.base_fee_paid, try balanceOf(&db, sc.BASE_FEE_VAULT));
    try testing.expectEqual(receipt.priority_fee_paid, try balanceOf(&db, sc.SEQUENCER_FEE_VAULT));
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, sc.L1_FEE_VAULT));
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, sc.OPERATOR_FEE_VAULT));
    const sender = try balanceOf(&db, SENDER);
    try testing.expectEqual(10 * OKB - OKB - 21_000 * 25_000_000, sender);
}

test "E2E XLayer: L1 data fee and operator fee reach their vaults on Isthmus and Jovian" {
    // SSTORE(0, 0x2a); STOP.
    const store = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x55, 0x00 };
    const params = xl.L1FeeParams{
        .l1_base_fee = 1_000_000_000,
        .l1_blob_base_fee = 3,
        .base_fee_scalar = 5_000,
        .blob_base_fee_scalar = 700_000,
        .operator_fee_scalar = 2_000,
        .operator_fee_constant = 11,
    };
    // Fjord: estimatedSize(100e6) * (l1BaseFee*16*baseFeeScalar + blobBaseFee*blobScalar) / 1e12.
    const l1_fee: u256 = 100_000_000 * (1_000_000_000 * 16 * 5_000 + 3 * 700_000) / 1_000_000_000_000;

    inline for (.{ xl.OpSpecId.ISTHMUS, xl.OpSpecId.JOVIAN }) |spec| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * OKB);
        try seedContract(&db, CONTRACT, &store);
        const block = if (spec == .JOVIAN) jovianBlock() else isthmusBlock();
        var host = try XLayerHost(.mainnet, spec, .optimized).init(testing.allocator, &db, block);
        defer host.deinit();
        try host.applyL1Attributes(params);

        var receipt = try host.execute(userTx(CONTRACT, 0, 100_000, 0, &.{}));
        defer receipt.deinit(testing.allocator);
        try testing.expect(receipt.success);
        try testing.expectEqual(@as(u256, 0x2a), try db.get_storage(CONTRACT.bytes, 0));
        const used: u256 = receipt.gas_used;
        // 21000 + 2 PUSH1 + cold SSTORE of a zero slot to non-zero.
        try testing.expectEqual(@as(u256, 21_000 + 6 + 22_100), used);
        const operator: u256 = if (spec == .JOVIAN) used * 2_000 * 100 + 11 else used * 2_000 / 1_000_000 + 11;
        try testing.expectEqual(l1_fee, receipt.l1_fee_paid);
        try testing.expectEqual(operator, receipt.operator_fee_paid);
        try testing.expectEqual(l1_fee, try balanceOf(&db, sc.L1_FEE_VAULT));
        try testing.expectEqual(operator, try balanceOf(&db, sc.OPERATOR_FEE_VAULT));
        try testing.expectEqual(used * 20_000_000, try balanceOf(&db, sc.BASE_FEE_VAULT));
        try testing.expectEqual(used * 5_000_000, try balanceOf(&db, sc.SEQUENCER_FEE_VAULT));
        // Exact OKB conservation: the sender paid the four vaults and nothing else.
        try testing.expectEqual(
            10 * OKB,
            (try balanceOf(&db, SENDER)) + used * 25_000_000 + l1_fee + operator,
        );
    }
}

test "E2E XLayer: deposits mint OKB, pay no fee, and a halting deposit keeps mint and nonce" {
    // slot0 = CALLVALUE; then INVALID when calldata is non-empty.
    const code = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x36, 0x60, 0x09, 0x57, 0x00, 0x5b, 0xfe };
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedContract(&db, CONTRACT, &code);
    var host = try XLayerHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, jovianBlock());
    defer host.deinit();

    var tx = Transaction{
        .sender = SENDER,
        .envelope = &DEPOSIT_ENVELOPE,
        .gas_limit = 200_000,
        .base_fee = BASE_FEE,
        .value = 2 * OKB,
        .to = CONTRACT,
        .deposit = DepositParts.deposit(@splat(0xd1), 5 * OKB, false),
    };
    var ok = try host.execute(tx);
    defer ok.deinit(testing.allocator);
    try testing.expect(ok.success);
    try testing.expectEqual(@as(u256, 0), ok.effective_gas_price);
    try testing.expectEqual(@as(u256, 0), ok.base_fee_paid + ok.priority_fee_paid + ok.l1_fee_paid);
    try testing.expectEqual(@as(u64, 0), try host.daFootprint(tx));
    try testing.expectEqual(3 * OKB, try balanceOf(&db, SENDER));
    try testing.expectEqual(2 * OKB, try balanceOf(&db, CONTRACT));
    try testing.expectEqual(2 * OKB, try db.get_storage(CONTRACT.bytes, 0));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, sc.BASE_FEE_VAULT));

    // Halt: frame effects and the value transfer are discarded; mint and nonce stay.
    tx.input = &.{0x01};
    tx.value = OKB;
    tx.deposit = DepositParts.deposit(@splat(0xd2), 7 * OKB, false);
    var halted = try host.execute(tx);
    defer halted.deinit(testing.allocator);
    try testing.expect(!halted.success);
    try testing.expectEqual(host_mod.Outcome.halt, halted.outcome);
    try testing.expectEqual(@as(u64, 200_000), halted.gas_used);
    try testing.expectEqual(10 * OKB, try balanceOf(&db, SENDER));
    try testing.expectEqual(2 * OKB, try balanceOf(&db, CONTRACT));
    try testing.expectEqual(2 * OKB, try db.get_storage(CONTRACT.bytes, 0));
    try testing.expectEqual(@as(u64, 2), (try db.get_account(SENDER.bytes)).?.nonce);
}

test "E2E XLayer: Jovian runs Prague: P256VERIFY at 3450 gas, CLZ invalid, no EIP-7825 gas cap" {
    // CALLDATACOPY(0,0,160); slot0 = STATICCALL(calldata[160], 0x100, 0, 160, 160, 32); slot1 = mem[160].
    const p256_caller = [_]u8{
        0x60, 0xa0, 0x60, 0x00, 0x60, 0x00, 0x37, 0x60, 0x20, 0x60, 0xa0, 0x60, 0xa0, 0x60, 0x00,
        0x61, 0x01, 0x00, 0x60, 0xa0, 0x35, 0xfa, 0x60, 0x00, 0x55, 0x60, 0xa0, 0x51, 0x60, 0x01,
        0x55, 0x00,
    };
    const clz = [_]u8{ 0x60, 0x01, 0x1e, 0x60, 0x00, 0x55, 0x00 };
    var input: [192]u8 = @splat(0);
    _ = try std.fmt.hexToBytes(input[0..160], "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * OKB);
    try seedContract(&db, CONTRACT, &p256_caller);
    try seedContract(&db, RECIPIENT, &clz);
    var host = try XLayerHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, jovianBlock());
    defer host.deinit();

    // 3449 gas forwarded: the precompile runs out of gas and the STATICCALL fails.
    std.mem.writeInt(u64, input[184..192], 3_449, .big);
    var short = try host.execute(userTx(CONTRACT, 0, 300_000, 0, &input));
    defer short.deinit(testing.allocator);
    try testing.expect(short.success);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(CONTRACT.bytes, 0));

    std.mem.writeInt(u64, input[184..192], 3_450, .big);
    var exact = try host.execute(userTx(CONTRACT, 1, 300_000, 0, &input));
    defer exact.deinit(testing.allocator);
    try testing.expect(exact.success);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(CONTRACT.bytes, 0));
    try testing.expectEqual(@as(u256, 1), try db.get_storage(CONTRACT.bytes, 1));

    // CLZ (EIP-7939) is Osaka: on Jovian it is an invalid opcode that burns all gas.
    var invalid = try host.execute(userTx(RECIPIENT, 2, 60_000, 0, &.{}));
    defer invalid.deinit(testing.allocator);
    try testing.expectEqual(host_mod.Outcome.halt, invalid.outcome);
    try testing.expectEqual(@as(u64, 60_000), invalid.gas_used);

    // A 20M gas limit exceeds the Osaka 16,777,216 cap that X Layer does not have.
    var big = try host.execute(userTx(Address.fromU256(0xD00D), 3, 20_000_000, 1, &.{}));
    defer big.deinit(testing.allocator);
    try testing.expect(big.success);
    try testing.expectEqual(@as(u64, 21_000), big.gas_used);
}

test "E2E XLayer: block and transaction rejections leave state untouched" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, OKB);
    const Host = XLayerHost(.mainnet, .JOVIAN, .optimized);

    var bad = jovianBlock();
    bad.chain_id = 1_952;
    try testing.expectError(error.ChainIdMismatch, Host.init(testing.allocator, &db, bad));
    bad = jovianBlock();
    bad.number = xl.hardforks.MAINNET.genesis_block - 1;
    try testing.expectError(error.LegacyBlock, Host.init(testing.allocator, &db, bad));
    try testing.expectError(error.SpecMismatch, Host.init(testing.allocator, &db, isthmusBlock()));
    bad = jovianBlock();
    bad.timestamp = xl.hardforks.MAINNET.genesis_timestamp - 1;
    try testing.expectError(error.PreOpStackTimestamp, Host.init(testing.allocator, &db, bad));
    bad = jovianBlock();
    bad.coinbase = RECIPIENT;
    try testing.expectError(error.InvalidCoinbase, Host.init(testing.allocator, &db, bad));
    bad = jovianBlock();
    bad.gas_limit = 210_000_001;
    try testing.expectError(error.BlockGasLimitExceedsConfig, Host.init(testing.allocator, &db, bad));

    var host = try Host.init(testing.allocator, &db, jovianBlock());
    defer host.deinit();
    // The L1 data fee is part of the balance check: 1 OKB covers gas but not the L1 fee.
    try host.applyL1Attributes(.{ .l1_base_fee = 1_000_000_000_000_000, .base_fee_scalar = 1_000_000 });
    try testing.expectError(error.InsufficientBalance, host.execute(userTx(RECIPIENT, 0, 21_000, 0, &.{})));
    try host.applyL1Attributes(xl.L1FeeParams.OBSERVED);
    try testing.expectError(error.NonceTooHigh, host.execute(userTx(RECIPIENT, 1, 21_000, 0, &.{})));
    try testing.expectError(error.IntrinsicGasTooLow, host.execute(userTx(RECIPIENT, 0, 20_999, 0, &.{})));
    try testing.expectError(error.InsufficientBalance, host.execute(userTx(RECIPIENT, 0, 21_000, OKB, &.{})));
    var tx = userTx(RECIPIENT, 0, 21_000, 0, &.{});
    tx.base_fee = BASE_FEE + 1;
    try testing.expectError(error.BaseFeeMismatch, host.execute(tx));
    tx = userTx(RECIPIENT, 0, 21_000, 0, &.{});
    tx.fee = .{ .dynamic = .{ .max_fee_per_gas = BASE_FEE - 1, .max_priority_fee_per_gas = 0 } };
    try testing.expectError(error.GasPriceBelowBaseFee, host.execute(tx));
    tx = userTx(RECIPIENT, 0, 21_000, 0, &.{});
    tx.envelope = &.{ 0x03, 0x01 };
    try testing.expectError(error.TxTypeNotSupported, host.execute(tx));

    try testing.expectEqual(OKB, try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u64, 0), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try testing.expect((try db.get_account(RECIPIENT.bytes)) == null);
}

test "E2E XLayer: portable, optimized, and JIT EvmProfiles produce bit-identical parity" {
    // Compute loop summing 1..50 and storing checksum into slot 0.
    const loop_code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01,
        0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
        0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
    };
    const params = xl.L1FeeParams{
        .l1_base_fee = 176_631_838,
        .l1_blob_base_fee = 8_281_083,
        .base_fee_scalar = 2_269,
        .blob_base_fee_scalar = 1_055_762,
        .operator_fee_scalar = 3,
        .operator_fee_constant = 5,
    };
    var baseline: ?[5]u256 = null;

    // All 7 profiles are also parity-checked in bench_xlayer.zig.
    const ci_profiles = [_]host_mod.EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * OKB);
        try seedContract(&db, CONTRACT, &loop_code);
        var host = try XLayerHost(.mainnet, .JOVIAN, profile).init(testing.allocator, &db, jovianBlock());
        defer host.deinit();
        try host.applyL1Attributes(params);

        // Run 4 sequential txs to also exercise Tier 1 promotion and JIT admission (thr=2).
        var gas_sum: u256 = 0;
        var nonce: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var res = try host.execute(userTx(CONTRACT, nonce, 500_000, 0, &.{}));
            defer res.deinit(testing.allocator);
            try testing.expect(res.success);
            try testing.expectEqual(@as(u256, 1275), try db.get_storage(CONTRACT.bytes, 0));
            gas_sum += res.gas_used;
        }
        const digest = [5]u256{
            gas_sum,
            try balanceOf(&db, SENDER),
            try balanceOf(&db, sc.BASE_FEE_VAULT),
            try balanceOf(&db, sc.L1_FEE_VAULT),
            try balanceOf(&db, sc.OPERATOR_FEE_VAULT),
        };
        try testing.expect(digest[3] > 0 and digest[4] > 0);
        if (baseline) |expected| try testing.expectEqual(expected, digest) else baseline = digest;
    }
}
