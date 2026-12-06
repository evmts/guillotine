//! Unit tests of the type `0x76` transaction rules.

const std = @import("std");
const primitives = @import("voltaire");
const system_contracts = @import("system_contracts.zig");
const tx_mod = @import("tx.zig");
const signers = @import("signature_test.zig");

const testing = std.testing;
const Address = primitives.Address;
const TempoTx = tx_mod.TempoTx;
const Call = tx_mod.Call;

const DUMMY_SIG = tx_mod.Signature{ .secp256k1 = .{ .r = 1, .s = 1, .y_parity = 0 } };
const TOKEN = system_contracts.PATH_USD;
const TRANSFER = blk: {
    var data: [68]u8 = @splat(0);
    data[0..4].* = .{ 0xa9, 0x05, 0x9c, 0xbb };
    data[35] = 0xB0;
    data[67] = 1;
    break :blk data;
};

fn base(calls: []const Call) TempoTx {
    return .{
        .chain_id = 4_217,
        .max_fee_per_gas = 10_000_000_000,
        .gas_limit = 100_000,
        .calls = calls,
        .signature = DUMMY_SIG,
    };
}

test "validate enforces calls, value, nonce key prefix and the validity window" {
    const one = [_]Call{.{ .to = TOKEN, .input = &TRANSFER }};
    var tx = base(&one);
    try tx_mod.validate(tx, 4_217, 1_000);
    try testing.expectError(error.ChainIdMismatch, tx_mod.validate(tx, 42_431, 1_000));
    try testing.expectError(error.NoCalls, tx_mod.validate(base(&.{}), 4_217, 1_000));

    const create_second = [_]Call{ .{ .to = TOKEN }, .{ .to = null } };
    try testing.expectError(error.CreateNotFirstCall, tx_mod.validate(base(&create_second), 4_217, 1_000));
    const create_first = [_]Call{ .{ .to = null }, .{ .to = TOKEN } };
    try tx_mod.validate(base(&create_first), 4_217, 1_000);
    const with_value = [_]Call{.{ .to = TOKEN, .value = 1 }};
    try testing.expectError(error.ValueTransferNotAllowed, tx_mod.validate(base(&with_value), 4_217, 1_000));

    tx.nonce_key = @as(u256, 0x5b) << 248;
    try testing.expectError(error.SubblockNonceKey, tx_mod.validate(tx, 4_217, 1_000));
    tx.nonce_key = std.math.maxInt(u256);
    try tx_mod.validate(tx, 4_217, 1_000);

    // valid_after is inclusive, valid_before exclusive.
    tx.valid_after = 1_000;
    tx.valid_before = 1_001;
    try tx_mod.validate(tx, 4_217, 1_000);
    try testing.expectError(error.TxNotYetValid, tx_mod.validate(tx, 4_217, 999));
    try testing.expectError(error.TxExpired, tx_mod.validate(tx, 4_217, 1_001));
    tx.valid_before = 1_000;
    try testing.expectError(error.InvalidValidityWindow, tx_mod.validate(tx, 4_217, 1_000));
    tx.valid_before = null;
    tx.max_priority_fee_per_gas = tx.max_fee_per_gas + 1;
    try testing.expectError(error.PriorityFeeGreaterThanMaxFee, tx_mod.validate(tx, 4_217, 1_000));
}

test "intrinsic gas: base, per-call, calldata, create, access list, signature and nonce key" {
    const one = [_]Call{.{ .to = TOKEN, .input = &TRANSFER }};
    // 68 bytes of calldata: 6 non-zero (24 tokens) + 62 zero (62 tokens) = 86 tokens.
    try testing.expectEqual(@as(u64, 86), tx_mod.calldataTokens(&TRANSFER));
    var tx = base(&one);
    var gas = tx_mod.intrinsicGas(tx, .T0, false);
    try testing.expectEqual(@as(u64, 21_000 + 86 * 4), gas.gas);
    try testing.expectEqual(@as(u64, 21_000 + 86 * 10), gas.floor);

    const three = [_]Call{ one[0], one[0], one[0] };
    gas = tx_mod.intrinsicGas(base(&three), .T0, false);
    try testing.expectEqual(@as(u64, 21_000 + 2 * 2_600 + 3 * 86 * 4), gas.gas);

    const keys = [_]u256{ 1, 2 };
    tx.access_list = &.{.{ .address = TOKEN, .storage_keys = &keys }};
    gas = tx_mod.intrinsicGas(tx, .T0, false);
    try testing.expectEqual(@as(u64, 21_000 + 344 + 2_400 + 2 * 1_900), gas.gas);
    tx.access_list = &.{};

    // 2D nonce: 22,100 for a new key (nonce 0), 5,000 for an existing one; +200 from T2.
    tx.nonce_key = 5;
    try testing.expectEqual(@as(u64, 21_344 + 22_100), tx_mod.intrinsicGas(tx, .T0, false).gas);
    try testing.expectEqual(@as(u64, 21_344 + 22_300), tx_mod.intrinsicGas(tx, .T2, false).gas);
    tx.nonce = 3;
    try testing.expectEqual(@as(u64, 21_344 + 5_000), tx_mod.intrinsicGas(tx, .T0, true).gas);

    // CREATE: 32,000 + 2 per initcode word; a 2D-nonce create from a new account adds 25,000.
    const initcode = @as([33]u8, @splat(0x00));
    const create = [_]Call{.{ .to = null, .input = &initcode }};
    var create_tx = base(&create);
    try testing.expectEqual(@as(u64, 21_000 + 32_000 + 4 + 33 * 4), tx_mod.intrinsicGas(create_tx, .T0, true).gas);
    create_tx.nonce_key = 1;
    try testing.expectEqual(
        @as(u64, 21_000 + 32_000 + 4 + 132 + 22_100 + 25_000),
        tx_mod.intrinsicGas(create_tx, .T0, true).gas,
    );

    const p256 = try (try signers.P256Signer.init(3)).sign(@splat(1));
    tx.nonce_key = 0;
    tx.signature = .{ .p256 = p256 };
    try testing.expectEqual(@as(u64, 21_344 + 5_000), tx_mod.intrinsicGas(tx, .T0, false).gas);
}

test "payment classification follows the TIP-20 prefix" {
    const pay = [_]Call{ .{ .to = TOKEN }, .{ .to = system_contracts.tip20Address(9) } };
    try testing.expect(tx_mod.isPayment(base(&pay)));
    const mixed = [_]Call{ .{ .to = TOKEN }, .{ .to = Address.fromU256(0xC0DE) } };
    try testing.expect(!tx_mod.isPayment(base(&mixed)));
    const create = [_]Call{.{ .to = null }};
    try testing.expect(!tx_mod.isPayment(base(&create)));
    try testing.expect(!tx_mod.isPayment(base(&.{})));
    try testing.expect(tx_mod.isPaymentTarget(TOKEN));
    try testing.expect(!tx_mod.isPaymentTarget(null));
    try testing.expect(!tx_mod.isPaymentTarget(system_contracts.TIP_FEE_MANAGER));
}

test "signing hashes commit to every field and recover sender and sponsor" {
    const sender = try signers.Secp256k1Signer.init(21);
    const sponsor = try signers.Secp256k1Signer.init(22);
    const keys = [_]u256{7};
    const calls = [_]Call{ .{ .to = TOKEN, .input = &TRANSFER }, .{ .to = Address.fromU256(0xC0DE) } };
    var tx = base(&calls);
    tx.access_list = &.{.{ .address = TOKEN, .storage_keys = &keys }};
    tx.nonce_key = 9;
    tx.valid_before = 2_000;
    tx.fee_token = TOKEN;

    const plain = tx_mod.signingHash(tx);
    tx.signature = .{ .secp256k1 = try sender.sign(plain) };
    var got = try tx_mod.recoverSigners(tx);
    try testing.expect(got.sender.equals(sender.address));
    try testing.expect(got.fee_payer.equals(sender.address));

    // Every field changes the hash.
    var changed = tx;
    changed.nonce = 1;
    try testing.expect(!std.mem.eql(u8, &plain, &tx_mod.signingHash(changed)));
    changed = tx;
    changed.fee_token = null;
    try testing.expect(!std.mem.eql(u8, &plain, &tx_mod.signingHash(changed)));
    changed = tx;
    changed.valid_before = 2_001;
    try testing.expect(!std.mem.eql(u8, &plain, &tx_mod.signingHash(changed)));
    changed = tx;
    changed.calls = calls[0..1];
    try testing.expect(!std.mem.eql(u8, &plain, &tx_mod.signingHash(changed)));

    // Sponsored: the sender no longer commits to the fee token, the sponsor does.
    tx.fee_payer_signature = .{ .r = 1, .s = 1, .y_parity = 0 };
    const sponsored_hash = tx_mod.signingHash(tx);
    try testing.expect(!std.mem.eql(u8, &plain, &sponsored_hash));
    changed = tx;
    changed.fee_token = system_contracts.tip20Address(3);
    try testing.expectEqualSlices(u8, &sponsored_hash, &tx_mod.signingHash(changed));
    try testing.expect(!std.mem.eql(
        u8,
        &tx_mod.feePayerHash(tx, sender.address),
        &tx_mod.feePayerHash(changed, sender.address),
    ));

    tx.signature = .{ .secp256k1 = try sender.sign(sponsored_hash) };
    tx.fee_payer_signature = try sponsor.sign(tx_mod.feePayerHash(tx, sender.address));
    got = try tx_mod.recoverSigners(tx);
    try testing.expect(got.sender.equals(sender.address));
    try testing.expect(got.fee_payer.equals(sponsor.address));

    tx.fee_payer_signature.?.y_parity = 9;
    try testing.expectError(error.InvalidFeePayerSignature, tx_mod.recoverSigners(tx));
}
