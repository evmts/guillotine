//! End-to-end tests of `OpMainnetHost` over the real Guillotine EVM.
//!
//! Owned by the `chains` package module. Covers fee-vault routing with exact wei
//! conservation, the real Jovian L1 fee through `L1Block` storage, deposit mint and
//! failure rules, fork flips, the block gas pool, and the Jovian DA footprint limit.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_mod = @import("host.zig");

const op = evm.chains.op_mainnet;
const sc = op.system_contracts;
const OpMainnetHost = host_mod.OpMainnetHost;
const Block = host_mod.Block;
const Transaction = host_mod.Transaction;
const L1BlockInfo = host_mod.L1BlockInfo;
const DepositTransactionParts = host_mod.DepositTransactionParts;
const fees = host_mod.fees;
const l1_attributes = host_mod.l1_attributes;
const Address = primitives.Address;
const Database = evm.Database;

const testing = std.testing;
const ETHER: u256 = 1_000_000_000_000_000_000;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);

/// OP Mainnet block 147,200,612.
const JOVIAN_BLOCK = Block{ .number = 147_200_612, .timestamp = 1_770_000_001, .base_fee = 20_141 };
/// A minimum-size EIP-1559 envelope (FastLZ estimate on the 100-byte floor).
const SMALL_ENVELOPE = [_]u8{0x02} ++ @as([40]u8, @splat(0x5a));
const DEPOSIT_ENVELOPE = l1_attributes.DEPOSIT_ENVELOPE;
/// `SSTORE(0, CALLDATALOAD(0)); STOP`.
const STORE_CODE = [_]u8{ 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00 };
const DYNAMIC_FEE = host_mod.Fee{ .dynamic = .{ .max_fee_per_gas = 60_000_000, .max_priority_fee_per_gas = 100_000 } };

fn seedEoa(db: *Database, address: Address, balance: u256, nonce: u64) !void {
    try db.set_account(address.bytes, .{
        .balance = balance,
        .nonce = nonce,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn seedContract(db: *Database, address: Address, code: []const u8) !void {
    try db.set_account(address.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(code),
        .storage_root = @splat(0),
    });
}

fn balanceOf(db: *Database, address: Address) !u256 {
    const account = (try db.get_account(address.bytes)) orelse return 0;
    return account.balance;
}

fn blockAt(chain: op.OpChain, timestamp: u64) !Block {
    return .{ .number = try chain.schedule().blockNumberAt(timestamp), .timestamp = timestamp, .base_fee = 1_000 };
}

test "E2E OP Mainnet: Jovian transfer routes fees to the four vaults and conserves wei" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    var host = try OpMainnetHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, JOVIAN_BLOCK);
    defer host.deinit();

    var info = fees.realJovianInfo();
    info.operator_fee_scalar = 3;
    info.operator_fee_constant = 1_000;
    const receipt = try host.execute(info, .{
        .sender = SENDER,
        .envelope = &SMALL_ENVELOPE,
        .gas_limit = 50_000,
        .fee = DYNAMIC_FEE,
        .base_fee = 20_141,
        .value = ETHER,
        .to = RECIPIENT,
    });
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    const s = receipt.settlement;
    try testing.expectEqual(@as(u256, 21_000 * 100_000), s.sequencer_fee_vault);
    try testing.expectEqual(@as(u256, 21_000 * 20_141), s.base_fee_vault);
    try testing.expectEqual(@as(u256, 1_519_968_229), s.l1_fee_vault);
    try testing.expectEqual(@as(u256, 21_000 * 3 * 100 + 1_000), s.operator_fee_vault);
    try testing.expectEqual(@as(u64, 40_000), s.da_footprint);

    try testing.expectEqual(s.sequencer_fee_vault, try balanceOf(&db, sc.SEQUENCER_FEE_VAULT));
    try testing.expectEqual(s.base_fee_vault, try balanceOf(&db, sc.BASE_FEE_VAULT));
    try testing.expectEqual(s.l1_fee_vault, try balanceOf(&db, sc.L1_FEE_VAULT));
    try testing.expectEqual(s.operator_fee_vault, try balanceOf(&db, sc.OPERATOR_FEE_VAULT));
    try testing.expectEqual(ETHER, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(10 * ETHER - ETHER - s.vaultTotal(), try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try testing.expectEqual(@as(u64, 21_000), host.usage.gas_used);
    try testing.expectEqual(@as(u64, 40_000), host.usage.gasMetered());
}

test "E2E OP Mainnet: real L1 attributes and real envelope reproduce receipt l1Fee 9359050857" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    var host = try OpMainnetHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, JOVIAN_BLOCK);
    defer host.deinit();

    var out: [l1_attributes.MAX_LEN]u8 = undefined;
    const calldata = l1_attributes.encode(.jovian, .{
        .number = 24_366_242,
        .timestamp = 0x69800e2b,
        .base_fee = 110_879_470,
        .blob_base_fee = 5_843_556,
        .base_fee_scalar = 5_227,
        .blob_base_fee_scalar = 1_014_213,
        .sequence_number = 2,
        .da_footprint_gas_scalar = 400,
    }, &out);
    try host.applyL1Attributes(calldata);
    try testing.expectEqual(@as(u256, 110_879_470), (try host.l1BlockInfo()).l1_base_fee);

    var raw: [1_183]u8 = undefined;
    const envelope = try std.fmt.hexToBytes(&raw, @embedFile("testdata/op_mainnet_tx_4d09206e.hex"));
    const receipt = try host.executeFromState(.{
        .sender = SENDER,
        .envelope = envelope,
        .gas_limit = 12_000_000,
        .fee = DYNAMIC_FEE,
        .base_fee = 20_141,
        .to = RECIPIENT,
    });
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u256, 9_359_050_857), receipt.settlement.l1_fee_vault);
    try testing.expectEqual(@as(u256, 9_359_050_857), try balanceOf(&db, sc.L1_FEE_VAULT));
    try testing.expectEqual(@as(u64, 246_000), receipt.settlement.da_footprint);
    try testing.expectEqual(@as(u64, 246_000), host.usage.da_footprint);
}

test "E2E OP Mainnet: deposit mints, transfers, bumps the nonce, and pays no fee" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var host = try OpMainnetHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, JOVIAN_BLOCK);
    defer host.deinit();

    const receipt = try host.executeFromState(.{
        .sender = SENDER,
        .envelope = &DEPOSIT_ENVELOPE,
        .gas_limit = 50_000,
        .base_fee = 20_141,
        .value = ETHER / 2,
        .to = RECIPIENT,
        .deposit = DepositTransactionParts.deposit(@splat(0x11), ETHER, false),
    });
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(fees.Settlement.ZERO, receipt.settlement);
    try testing.expectEqual(ETHER / 2, try balanceOf(&db, SENDER));
    try testing.expectEqual(ETHER / 2, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
    for (sc.FEE_VAULTS) |vault| try testing.expectEqual(@as(u256, 0), try balanceOf(&db, vault));
    try testing.expectEqual(@as(u64, 0), host.usage.da_footprint);
}

test "E2E OP Mainnet: halted and system deposits fail, keep the mint, and use the gas limit" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedContract(&db, CONTRACT, &.{0xfe});
    var host = try OpMainnetHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, JOVIAN_BLOCK);
    defer host.deinit();

    const halted = try host.executeFromState(.{
        .sender = SENDER,
        .envelope = &DEPOSIT_ENVELOPE,
        .gas_limit = 100_000,
        .base_fee = 20_141,
        .value = 7,
        .to = CONTRACT,
        .deposit = DepositTransactionParts.deposit(@splat(0x22), 1_000, false),
    });
    try testing.expectEqual(host_mod.Outcome.halt, halted.outcome);
    try testing.expectEqual(@as(u64, 100_000), halted.gas_used);
    try testing.expectEqual(@as(u256, 1_000), try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, CONTRACT));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);

    // Regolith removed system transactions: the deposit is included as failed.
    const system = try host.executeFromState(.{
        .sender = SENDER,
        .envelope = &DEPOSIT_ENVELOPE,
        .gas_limit = 80_000,
        .base_fee = 20_141,
        .to = RECIPIENT,
        .deposit = DepositTransactionParts.deposit(@splat(0x33), 5, true),
    });
    try testing.expect(!system.success);
    try testing.expectEqual(@as(u64, 80_000), system.gas_used);
    try testing.expectEqual(@as(u256, 1_005), try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u64, 2), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "E2E OP Mainnet: L1 attributes deposit runs code at L1Block from the depositor account" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    // `sstore(basefee.slot, calldataload(36)); stop`, the L1Block.sol write for slot 1.
    try seedContract(&db, sc.L1_BLOCK, &.{ 0x60, 0x24, 0x35, 0x60, 0x01, 0x55, 0x00 });
    var host = try OpMainnetHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, JOVIAN_BLOCK);
    defer host.deinit();

    var out: [l1_attributes.MAX_LEN]u8 = undefined;
    const calldata = l1_attributes.encode(.jovian, .{ .base_fee = 110_879_470 }, &out);
    const receipt = try host.executeFromState(l1_attributes.depositTransaction(.JOVIAN, calldata, @splat(0x44), 20_141));
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u256, 110_879_470), try db.get_storage(sc.L1_BLOCK.bytes, 1));
    try testing.expectEqual(@as(u256, 110_879_470), (try host.l1BlockInfo()).l1_base_fee);
    try testing.expectEqual(@as(u64, 1), (try db.get_account(sc.DEPOSITOR_ACCOUNT.bytes)).?.nonce);
}

test "E2E OP Mainnet: PUSH0 halts on Regolith and runs on Canyon" {
    const push0_store = [_]u8{ 0x5f, 0x5f, 0x55, 0x00 };
    const s = op.hardforks.MAINNET;
    inline for (.{ op.OpFork.REGOLITH, op.OpFork.CANYON }) |fork| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, ETHER, 0);
        try seedContract(&db, CONTRACT, &push0_store);
        const block = try blockAt(.mainnet, s.activation(fork));
        var host = try OpMainnetHost(.mainnet, fork, .optimized).init(testing.allocator, &db, block);
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.l1_base_fee = 30_000_000_000;
        info.l1_fee_overhead = 188;
        info.l1_base_fee_scalar = 684_000;
        const receipt = try host.execute(info, .{
            .sender = SENDER,
            .envelope = &SMALL_ENVELOPE,
            .gas_limit = 100_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000, .max_priority_fee_per_gas = 1 } },
            .base_fee = 1_000,
            .to = CONTRACT,
        });
        try testing.expectEqual(fork == .CANYON, receipt.success);
        // Bedrock formula: (41 * 16 + 188) * 30e9 * 684_000 / 1e6.
        try testing.expectEqual(
            @as(u256, (41 * 16 + 188) * 30_000_000_000 * 684_000 / 1_000_000),
            receipt.settlement.l1_fee_vault,
        );
        try testing.expectEqual(@as(u256, 0), receipt.settlement.operator_fee_vault);
    }
}

test "E2E OP Mainnet: P256VERIFY at 0x100 exists from Fjord, not on Ecotone" {
    var input: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&input, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    var gas: [2]u64 = undefined;
    inline for (.{ op.OpFork.ECOTONE, op.OpFork.FJORD }, 0..) |fork, index| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, ETHER, 0);
        const block = try blockAt(.sepolia, op.hardforks.SEPOLIA.activation(fork));
        var host = try OpMainnetHost(.sepolia, fork, .optimized).init(testing.allocator, &db, block);
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.l1_blob_base_fee = 1;
        info.l1_blob_base_fee_scalar = 1;
        const receipt = try host.execute(info, .{
            .sender = SENDER,
            .envelope = &SMALL_ENVELOPE,
            .gas_limit = 100_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 1_000, .max_priority_fee_per_gas = 0 } },
            .base_fee = 1_000,
            .to = host_mod.precompiles.P256_VERIFY_ADDRESS,
            .input = &input,
        });
        try testing.expect(receipt.success);
        gas[index] = receipt.gas_used;
    }
    try testing.expectEqual(@as(u64, 3_450), gas[1] - gas[0]);
}

test "E2E OP Mainnet: host refuses a block of another fork and every Karst block" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const s = op.hardforks.MAINNET;
    const Jovian = OpMainnetHost(.mainnet, .JOVIAN, .optimized);
    try testing.expectError(error.ForkMismatch, Jovian.init(testing.allocator, &db, try blockAt(.mainnet, s.isthmus)));
    const karst = Block{ .number = 1, .timestamp = s.karst.?, .base_fee = 1 };
    try testing.expectError(error.UnmodeledOpUpgrade, Jovian.init(testing.allocator, &db, karst));
    const early = Block{ .number = 1, .timestamp = s.genesis_time - 1, .base_fee = 1 };
    try testing.expectError(error.BeforeGenesis, Jovian.init(testing.allocator, &db, early));
    // Regolith is active from the Bedrock block, so no block runs the Bedrock spec.
    const Bedrock = OpMainnetHost(.mainnet, .BEDROCK, .optimized);
    try testing.expectError(
        error.ForkMismatch,
        Bedrock.init(testing.allocator, &db, try blockAt(.mainnet, s.genesis_time)),
    );

    var host = try Jovian.init(testing.allocator, &db, JOVIAN_BLOCK);
    defer host.deinit();
    try testing.expectError(error.UnmodeledOpUpgrade, host.setBlock(karst));
    try testing.expectEqual(@as(u64, 147_200_612), host.block.number);
}

test "E2E OP Mainnet: block gas pool and Jovian DA footprint limit reject without changing state" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    var block = JOVIAN_BLOCK;
    block.gas_limit = 100_000;
    var host = try OpMainnetHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, block);
    defer host.deinit();
    const info = fees.realJovianInfo();
    var tx = Transaction{
        .sender = SENDER,
        .envelope = &SMALL_ENVELOPE,
        .gas_limit = 90_000,
        .fee = DYNAMIC_FEE,
        .base_fee = 20_141,
        .to = RECIPIENT,
    };
    _ = try host.execute(info, tx);
    // 79,000 gas remain in the pool.
    tx.nonce = 1;
    try testing.expectError(error.BlockGasLimitReached, host.execute(info, tx));
    tx.gas_limit = 30_000;
    _ = try host.execute(info, tx);
    try testing.expectEqual(@as(u64, 80_000), host.usage.da_footprint);
    // A third 40,000-gas footprint would put the block at 120,000 over a 100,000 limit.
    tx.nonce = 2;
    const before = try balanceOf(&db, SENDER);
    try testing.expectError(error.DaFootprintExceedsGasLimit, host.execute(info, tx));
    try testing.expectEqual(before, try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u64, 2), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(@as(u64, 42_000), host.usage.gas_used);

    try host.setBlock(block);
    try testing.expectEqual(host_mod.BlockUsage{}, host.usage);
    _ = try host.execute(info, tx);
}

test "E2E OP Mainnet: invalid user transactions are rejected and leave no snapshot open" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 2_000_000_000, 5);
    var host = try OpMainnetHost(.mainnet, .HOLOCENE, .optimized).init(
        testing.allocator,
        &db,
        try blockAt(.mainnet, op.hardforks.MAINNET.holocene),
    );
    defer host.deinit();
    var info = fees.realJovianInfo();
    const tx = Transaction{
        .sender = SENDER,
        .envelope = &SMALL_ENVELOPE,
        .gas_limit = 21_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 1_000, .max_priority_fee_per_gas = 0 } },
        .base_fee = 1_000,
        .nonce = 5,
        .to = RECIPIENT,
    };
    var bad = tx;
    bad.nonce = 4;
    try testing.expectError(error.NonceTooLow, host.execute(info, bad));
    bad.nonce = 6;
    try testing.expectError(error.NonceTooHigh, host.execute(info, bad));
    bad = tx;
    bad.gas_limit = 20_999;
    try testing.expectError(error.IntrinsicGasTooLow, host.execute(info, bad));
    bad = tx;
    bad.fee = .{ .dynamic = .{ .max_fee_per_gas = 999, .max_priority_fee_per_gas = 0 } };
    try testing.expectError(error.GasPriceBelowBaseFee, host.execute(info, bad));
    bad = tx;
    bad.base_fee = 999;
    try testing.expectError(error.BaseFeeMismatch, host.execute(info, bad));
    // Blob transactions never exist on the OP Stack; set-code transactions start at Isthmus.
    bad = tx;
    bad.envelope = &.{ 0x03, 0x01 };
    try testing.expectError(error.TxTypeNotSupported, host.execute(info, bad));
    bad.envelope = &.{ 0x04, 0x01 };
    try testing.expectError(error.TxTypeNotSupported, host.execute(info, bad));
    // 21,000 gas at 1,000 wei is covered; the 1,519,968,229 wei L1 fee on top is not.
    info.l1_base_fee *= 2;
    try testing.expectError(error.InsufficientBalance, host.execute(info, tx));
    try testing.expectEqual(@as(u256, 2_000_000_000), try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u64, 5), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try testing.expectEqual(host_mod.BlockUsage{}, host.usage);
}

fn runStore(comptime profile: host_mod.EvmProfile) !host_mod.Receipt {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    try seedContract(&db, CONTRACT, &STORE_CODE);
    var host = try OpMainnetHost(.mainnet, .JOVIAN, profile).init(testing.allocator, &db, JOVIAN_BLOCK);
    defer host.deinit();
    var word: [32]u8 = @splat(0);
    word[31] = 0x2a;
    var last: host_mod.Receipt = undefined;
    for (0..4) |nonce| {
        last = try host.execute(fees.realJovianInfo(), .{
            .sender = SENDER,
            .envelope = &SMALL_ENVELOPE,
            .gas_limit = 100_000,
            .fee = DYNAMIC_FEE,
            .base_fee = 20_141,
            .nonce = nonce,
            .to = CONTRACT,
            .input = &word,
        });
    }
    try testing.expectEqual(@as(u256, 0x2a), try db.get_storage(CONTRACT.bytes, 0));
    return last;
}

test "E2E OP Mainnet: portable, optimized, and jit_aggressive profiles agree" {
    const baseline = try runStore(.portable);
    try testing.expect(baseline.success);
    inline for (.{ host_mod.EvmProfile.optimized, host_mod.EvmProfile.jit_aggressive }) |profile| {
        try testing.expectEqual(baseline, try runStore(profile));
    }
}
