//! End-to-end tests: `InkHost` over the real Guillotine EVM with Ink consensus rules.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`), pinned from
//! `src/chains/host_root.zig`. Unit CI instantiates three `EvmProfile`s at Jovian
//! plus the Granite and Isthmus fork flips; `bench/chains/ink/bench_ink.zig`
//! sweeps all seven profiles.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const ink_host = @import("host.zig");

const ink = evm.chains.ink;
const sys = ink.system_contracts;
const InkHost = ink_host.InkHost;
const Block = ink_host.Block;
const Transaction = ink_host.Transaction;
const L1Attributes = ink_host.L1Attributes;
const EvmProfile = ink_host.EvmProfile;
const Address = primitives.Address;
const Database = evm.Database;
const testing = std.testing;

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const ETHER: u256 = 1_000_000_000_000_000_000;
const GWEI: u256 = 1_000_000_000;
const BASE_FEE: u64 = 1_000_000;
const SCHEDULE = ink.hardforks.MAINNET;

const ATTRS = L1Attributes{
    .l1_base_fee = 30 * GWEI,
    .base_fee_scalar = 1_368,
    .blob_base_fee = 2 * GWEI,
    .blob_base_fee_scalar = 810_949,
    .operator_fee_scalar = 3,
    .operator_fee_constant = 1_000,
};

const ENVELOPE = [_]u8{0x02} ++ @as([120]u8, @splat(0xAB));
const DEPOSIT_ENVELOPE = [_]u8{0x7E} ++ @as([64]u8, @splat(0x11));
/// GASPRICE PUSH1 0 SSTORE STOP.
const GASPRICE_CODE = [_]u8{ 0x3a, 0x60, 0x00, 0x55, 0x00 };

fn seedEoa(db: *Database, addr: Address, balance: u256, nonce: u64) !void {
    try db.set_account(addr.bytes, .{
        .balance = balance,
        .nonce = nonce,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn seedContract(db: *Database, addr: Address, code: []const u8) !void {
    try db.set_account(addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(code),
        .storage_root = @splat(0),
    });
}

fn blockAt(timestamp: u64) Block {
    return .{
        .chain_id = 57_073,
        .number = timestamp - SCHEDULE.genesis_time,
        .timestamp = timestamp,
        .gas_limit = 30_000_000,
        .coinbase = sys.SEQUENCER_FEE_VAULT,
        .base_fee = BASE_FEE,
    };
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

fn vaultTotal(db: *Database) !u256 {
    var total: u256 = 0;
    for (sys.FEE_VAULTS) |vault| total += try balanceOf(db, vault);
    return total;
}

fn userTx(to: ?Address, nonce: u64, gas_limit: u64, value: u256, input: []const u8) Transaction {
    return .{
        .sender = SENDER,
        .envelope = &ENVELOPE,
        .gas_limit = gas_limit,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000, .max_priority_fee_per_gas = 500_000 } },
        .base_fee = BASE_FEE,
        .value = value,
        .nonce = nonce,
        .to = to,
        .input = input,
        .is_call = to != null,
    };
}

test "E2E Ink: ETH transfer routes four fees to their vaults and conserves wei" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    const block = blockAt(SCHEDULE.jovian + 3_600);
    var host = try InkHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, block);
    defer host.deinit();
    try host.applyL1Attributes(ATTRS);

    var receipt = try host.execute(userTx(RECIPIENT, 0, 50_000, ETHER, &.{}));
    defer receipt.deinit(testing.allocator);

    var info = ATTRS.toL1BlockInfo(.JOVIAN, host.block.number);
    const l1_fee = info.calculateTxL1Cost(&ENVELOPE, .JOVIAN);
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 1_500_000), receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 21_000 * 1_000_000), receipt.base_fee_paid);
    try testing.expectEqual(@as(u256, 21_000 * 500_000), receipt.priority_fee_paid);
    try testing.expect(l1_fee > 0);
    try testing.expectEqual(l1_fee, receipt.l1_fee_paid);
    // Jovian operator fee: gas_used * scalar * 100 + constant.
    try testing.expectEqual(@as(u256, 21_000 * 3 * 100 + 1_000), receipt.operator_fee_paid);

    try testing.expectEqual(receipt.priority_fee_paid, try balanceOf(&db, sys.SEQUENCER_FEE_VAULT));
    try testing.expectEqual(receipt.base_fee_paid, try balanceOf(&db, sys.BASE_FEE_VAULT));
    try testing.expectEqual(receipt.l1_fee_paid, try balanceOf(&db, sys.L1_FEE_VAULT));
    try testing.expectEqual(receipt.operator_fee_paid, try balanceOf(&db, sys.OPERATOR_FEE_VAULT));
    try testing.expectEqual(ETHER, try balanceOf(&db, RECIPIENT));
    const fees = receipt.base_fee_paid + receipt.priority_fee_paid + receipt.l1_fee_paid + receipt.operator_fee_paid;
    try testing.expectEqual(9 * ETHER - fees, try balanceOf(&db, SENDER));
    try testing.expectEqual(10 * ETHER, try balanceOf(&db, SENDER) + ETHER + try vaultTotal(&db));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "E2E Ink: operator fee is absent at Granite, per-million at Isthmus and x100 at Jovian" {
    const cases = .{
        .{ .spec = ink.OpSpecId.GRANITE, .timestamp = SCHEDULE.genesis_time + 10, .operator = 0 },
        .{ .spec = ink.OpSpecId.ISTHMUS, .timestamp = SCHEDULE.isthmus, .operator = 43_105 * 3 / 1_000_000 + 1_000 },
        .{ .spec = ink.OpSpecId.JOVIAN, .timestamp = SCHEDULE.jovian, .operator = 43_105 * 3 * 100 + 1_000 },
    };
    inline for (cases) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, ETHER, 0);
        try seedContract(&db, CONTRACT, &GASPRICE_CODE);
        var host = try InkHost(.mainnet, case.spec, .optimized).init(testing.allocator, &db, blockAt(case.timestamp));
        defer host.deinit();
        try host.applyL1Attributes(ATTRS);

        var receipt = try host.execute(userTx(CONTRACT, 0, 60_000, 777, &.{}));
        defer receipt.deinit(testing.allocator);
        try testing.expect(receipt.success);
        // 21000 + GASPRICE 2 + PUSH1 3 + SSTORE 22100.
        try testing.expectEqual(@as(u64, 43_105), receipt.gas_used);
        try testing.expectEqual(@as(u256, 1_500_000), try db.get_storage(CONTRACT.bytes, 0));
        try testing.expectEqual(@as(u256, case.operator), receipt.operator_fee_paid);
        try testing.expectEqual(@as(u256, case.operator), try balanceOf(&db, sys.OPERATOR_FEE_VAULT));
        try testing.expectEqual(case.operator != 0, db.account_exists(sys.OPERATOR_FEE_VAULT.bytes));
        var info = ATTRS.toL1BlockInfo(case.spec, host.block.number);
        try testing.expectEqual(info.calculateTxL1Cost(&ENVELOPE, case.spec), try balanceOf(&db, sys.L1_FEE_VAULT));
        try testing.expectEqual(ETHER, try balanceOf(&db, SENDER) + 777 + try vaultTotal(&db));
    }
}

test "E2E Ink: deposit mints ETH, pays no fee, and keeps the mint when it reverts" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    // CALLVALUE PUSH1 0 SSTORE STOP.
    try seedContract(&db, CONTRACT, &.{ 0x34, 0x60, 0x00, 0x55, 0x00 });
    // PUSH1 0 PUSH1 0 REVERT.
    try seedContract(&db, RECIPIENT, &.{ 0x60, 0x00, 0x60, 0x00, 0xfd });
    var host = try InkHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, blockAt(SCHEDULE.jovian + 1));
    defer host.deinit();
    try host.applyL1Attributes(ATTRS);

    const source: [32]u8 = @splat(0x11);
    var minted = try host.execute(.{
        .sender = SENDER,
        .envelope = &DEPOSIT_ENVELOPE,
        .gas_limit = 100_000,
        .base_fee = BASE_FEE,
        .value = ETHER,
        .to = CONTRACT,
        .deposit = ink_host.DepositParts.deposit(source, 5 * ETHER, false),
    });
    defer minted.deinit(testing.allocator);
    try testing.expect(minted.success);
    try testing.expectEqual(@as(u256, 0), minted.effective_gas_price);
    try testing.expectEqual(@as(u256, 0), minted.l1_fee_paid + minted.operator_fee_paid + minted.base_fee_paid);
    try testing.expectEqual(4 * ETHER, try balanceOf(&db, SENDER));
    try testing.expectEqual(ETHER, try balanceOf(&db, CONTRACT));
    try testing.expectEqual(ETHER, try db.get_storage(CONTRACT.bytes, 0));
    try testing.expectEqual(@as(u64, 1), try db.get_nonce(SENDER.bytes));
    try testing.expectEqual(@as(u256, 0), try vaultTotal(&db));

    var failed = try host.execute(.{
        .sender = SENDER,
        .envelope = &DEPOSIT_ENVELOPE,
        .gas_limit = 100_000,
        .base_fee = BASE_FEE,
        .value = ETHER,
        .to = RECIPIENT,
        .deposit = ink_host.DepositParts.deposit(source, 2 * ETHER, false),
    });
    defer failed.deinit(testing.allocator);
    try testing.expect(!failed.success);
    try testing.expectEqual(ink_host.Outcome.revert, failed.outcome);
    // The mint and the nonce increment stay; the value transfer is undone.
    try testing.expectEqual(6 * ETHER, try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(@as(u64, 2), try db.get_nonce(SENDER.bytes));
    try testing.expectEqual(@as(u256, 0), try vaultTotal(&db));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "E2E Ink: P256VERIFY at 0x100 costs 3450 gas; Isthmus adds the EIP-7623 floor" {
    var vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    var zeros: u64 = 0;
    for (vec) |byte| zeros += @intFromBool(byte == 0);
    const nonzeros: u64 = vec.len - zeros;
    const standard = 21_000 + 4 * zeros + 16 * nonzeros + ink.precompiles.P256_VERIFY_GAS;
    const floor = 21_000 + 10 * (zeros + 4 * nonzeros);

    inline for (.{ ink.OpSpecId.GRANITE, ink.OpSpecId.JOVIAN }) |spec| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, ETHER, 0);
        const at = comptime SCHEDULE.activation(spec).?;
        var host = try InkHost(.mainnet, spec, .optimized).init(testing.allocator, &db, blockAt(at));
        defer host.deinit();
        try host.applyL1Attributes(ATTRS);
        var receipt = try host.execute(userTx(ink.precompiles.P256_VERIFY_ADDRESS, 0, 100_000, 0, &vec));
        defer receipt.deinit(testing.allocator);
        try testing.expect(receipt.success);
        try testing.expectEqual(@as(usize, 32), receipt.output.len);
        try testing.expectEqual(@as(u8, 1), receipt.output[31]);
        // Granite is Cancun: no calldata floor.
        const gas = if (spec == .GRANITE) standard else @max(standard, floor);
        try testing.expectEqual(gas, receipt.gas_used);
    }
}

test "E2E Ink: invalid blocks and transactions are rejected without touching state" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, ETHER, 0);
    const Host = InkHost(.mainnet, .JOVIAN, .optimized);
    const good = blockAt(SCHEDULE.jovian + 5);

    var wrong_chain = good;
    wrong_chain.chain_id = 10;
    try testing.expectError(error.ChainIdMismatch, Host.init(testing.allocator, &db, wrong_chain));
    try testing.expectError(error.SpecMismatch, Host.init(testing.allocator, &db, blockAt(SCHEDULE.isthmus)));
    try testing.expectError(error.UnmodeledInkUpgrade, Host.init(testing.allocator, &db, blockAt(SCHEDULE.karst)));
    var wrong_coinbase = good;
    wrong_coinbase.coinbase = RECIPIENT;
    try testing.expectError(error.InvalidCoinbase, Host.init(testing.allocator, &db, wrong_coinbase));

    var host = try Host.init(testing.allocator, &db, good);
    defer host.deinit();
    try host.applyL1Attributes(ATTRS);
    try testing.expectError(error.UnmodeledInkUpgrade, host.setBlock(blockAt(SCHEDULE.lagoon)));

    try testing.expectError(error.NonceTooHigh, host.execute(userTx(RECIPIENT, 5, 50_000, 0, &.{})));
    try testing.expectError(error.IntrinsicGasTooLow, host.execute(userTx(RECIPIENT, 0, 20_999, 0, &.{})));
    try testing.expectError(error.InsufficientBalance, host.execute(userTx(RECIPIENT, 0, 50_000, ETHER, &.{})));
    try testing.expectError(error.GasLimitExceedsBlockLimit, host.execute(userTx(RECIPIENT, 0, 30_000_001, 0, &.{})));
    var stale_fee = userTx(RECIPIENT, 0, 50_000, 0, &.{});
    stale_fee.base_fee = BASE_FEE - 1;
    try testing.expectError(error.BaseFeeMismatch, host.execute(stale_fee));
    var blob = userTx(RECIPIENT, 0, 50_000, 0, &.{});
    blob.envelope = &.{ 0x03, 0x01 };
    try testing.expectError(error.TxTypeNotSupported, host.execute(blob));
    var underpriced = userTx(RECIPIENT, 0, 50_000, 0, &.{});
    underpriced.fee = .{ .dynamic = .{ .max_fee_per_gas = BASE_FEE - 1, .max_priority_fee_per_gas = 0 } };
    try testing.expectError(error.GasPriceBelowBaseFee, host.execute(underpriced));

    const sender = (try db.get_account(SENDER.bytes)).?;
    try testing.expectEqual(ETHER, sender.balance);
    try testing.expectEqual(@as(u64, 0), sender.nonce);
    try testing.expectEqual(@as(u256, 0), try vaultTotal(&db));
    try testing.expect(!db.account_exists(RECIPIENT.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "E2E Ink: a new block's L1 attributes reprice the L1 fee; CREATE deploys code" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    var host = try InkHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, blockAt(SCHEDULE.jovian + 10));
    defer host.deinit();
    try host.applyL1Attributes(ATTRS);
    var first = try host.execute(userTx(RECIPIENT, 0, 50_000, 0, &.{}));
    defer first.deinit(testing.allocator);

    // One second later the L1 base fee doubles.
    try host.setBlock(blockAt(SCHEDULE.jovian + 11));
    var doubled = ATTRS;
    doubled.l1_base_fee = 60 * GWEI;
    try host.applyL1Attributes(doubled);
    var second = try host.execute(userTx(RECIPIENT, 1, 50_000, 0, &.{}));
    defer second.deinit(testing.allocator);
    var info = doubled.toL1BlockInfo(.JOVIAN, host.block.number);
    try testing.expectEqual(info.calculateTxL1Cost(&ENVELOPE, .JOVIAN), second.l1_fee_paid);
    try testing.expect(second.l1_fee_paid > first.l1_fee_paid);
    try testing.expectEqual(first.operator_fee_paid, second.operator_fee_paid);

    // PUSH1 3 PUSH1 0 RETURN deploys three zero bytes.
    var created = try host.execute(userTx(null, 2, 200_000, 0, &.{ 0x60, 0x03, 0x60, 0x00, 0xf3 }));
    defer created.deinit(testing.allocator);
    try testing.expect(created.success);
    const deployed = created.created_address orelse return error.MissingCreatedAddress;
    const code = try db.get_code((try db.get_account(deployed.bytes)).?.code_hash);
    try testing.expectEqual(@as(usize, 3), code.len);
    try testing.expectEqual(@as(u64, 3), try db.get_nonce(SENDER.bytes));
}

test "E2E Ink: EIP-7702 delegation runs on Jovian and type 4 is rejected at Granite" {
    const crypto = primitives.crypto.Crypto;
    const key: crypto.PrivateKey = @as([32]u8, @splat(0x42));
    const authority = (try crypto.unaudited_getPublicKey(key)).toAddress();
    var auth = try primitives.Authorization.createAuthorization(testing.allocator, 57_073, CONTRACT, 0, key);
    auth.v -= 27; // voltaire signs with v = 27 + y_parity; the tuple carries y_parity
    const auths = [_]evm.layer2.executor.Authorization{auth};
    var tx = userTx(authority, 0, 200_000, 0, &.{});
    tx.envelope = &.{ 0x04, 0x09 };
    tx.authorization_list = &auths;

    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, ETHER, 0);
        // PUSH1 1 PUSH1 0 SSTORE STOP.
        try seedContract(&db, CONTRACT, &.{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 });
        var host = try InkHost(.mainnet, .JOVIAN, .optimized).init(testing.allocator, &db, blockAt(SCHEDULE.jovian));
        defer host.deinit();
        try host.applyL1Attributes(ATTRS);
        var receipt = try host.execute(tx);
        defer receipt.deinit(testing.allocator);
        try testing.expect(receipt.success);
        // 21,000 + 25,000 + PUSH1 3 + PUSH1 3 + SSTORE 22,100; the authority is new, so no refund.
        try testing.expectEqual(@as(u64, 68_106), receipt.gas_used);
        const account = (try db.get_account(authority.bytes)).?;
        try testing.expectEqual(@as(u64, 1), account.nonce);
        try testing.expectEqual(CONTRACT, account.delegated_address.?);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(authority.bytes, 0));
    }
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, ETHER, 0);
        var host = try InkHost(.mainnet, .GRANITE, .optimized).init(
            testing.allocator,
            &db,
            blockAt(SCHEDULE.genesis_time + 10),
        );
        defer host.deinit();
        try host.applyL1Attributes(ATTRS);
        try testing.expectError(error.TxTypeNotSupported, host.execute(tx));
        try testing.expectEqual(ETHER, try balanceOf(&db, SENDER));
    }
}

test "E2E Ink: portable, optimized, and JIT EvmProfiles produce bit-identical parity" {
    // Loop summing 1..50 and storing the checksum into slot 0.
    const loop_code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01,
        0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
        0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
    };
    const Digest = struct { gas: u64, l1_fee: u256, operator_fee: u256, base_fee: u256, sender: u256 };
    var baseline: ?Digest = null;

    // All seven profiles are parity-checked in bench_ink.zig.
    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER, 0);
        try seedContract(&db, CONTRACT, &loop_code);
        var host = try InkHost(.mainnet, .JOVIAN, profile).init(testing.allocator, &db, blockAt(SCHEDULE.jovian + 60));
        defer host.deinit();
        try host.applyL1Attributes(ATTRS);

        // Four sequential transactions exercise Tier 1 promotion and JIT admission (threshold 2).
        var nonce: u64 = 0;
        var digest = Digest{ .gas = 0, .l1_fee = 0, .operator_fee = 0, .base_fee = 0, .sender = 0 };
        while (nonce < 4) : (nonce += 1) {
            var receipt = try host.execute(userTx(CONTRACT, nonce, 500_000, 0, &.{}));
            defer receipt.deinit(testing.allocator);
            try testing.expect(receipt.success);
            try testing.expectEqual(@as(u256, 1_275), try db.get_storage(CONTRACT.bytes, 0));
            digest.gas += receipt.gas_used;
            digest.l1_fee += receipt.l1_fee_paid;
            digest.operator_fee += receipt.operator_fee_paid;
            digest.base_fee += receipt.base_fee_paid;
        }
        digest.sender = try balanceOf(&db, SENDER);
        try testing.expectEqual(10 * ETHER, digest.sender + try vaultTotal(&db));
        if (baseline) |expected| {
            try testing.expectEqual(expected, digest);
        } else {
            baseline = digest;
        }
    }
}
