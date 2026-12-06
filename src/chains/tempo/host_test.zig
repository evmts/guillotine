//! End-to-end tests of `TempoHost` on Guillotine's real `Evm` at T0.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_mod = @import("host.zig");

const tempo = evm.chains.tempo;
const testing = std.testing;
const Address = primitives.Address;
const Database = evm.Database;
const TempoHost = host_mod.TempoHost;
const TempoTx = host_mod.TempoTx;
const Call = host_mod.Call;
const Block = host_mod.Block;
const slots = tempo.tip20.slots;
const fm_slots = tempo.fee_manager.slots;
const aw = tempo.storage.addressWord;
const Keccak256 = std.crypto.hash.sha3.Keccak256;
const K1 = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const R1 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

const PATH_USD = tempo.system_contracts.PATH_USD;
const USD_B = tempo.system_contracts.tip20Address(2);
const FM = tempo.system_contracts.TIP_FEE_MANAGER;
const ALICE = Address.fromU256(0xA11CE);
const BOB = Address.fromU256(0xB0B);
const LP = Address.fromU256(0x11D);
const VALIDATOR = Address.fromU256(0x7A1);
const CONTRACT = Address.fromU256(0xC0DE);
const BASE_FEE: u64 = tempo.eip1559.T0_BASE_FEE;
const Host = TempoHost(.mainnet, .T0, .optimized);

fn block() Block {
    return .{
        .chain_id = 4_217,
        .number = 1_000,
        .timestamp = 1_768_000_000,
        .gas_limit = tempo.hardforks.BLOCK_GAS_LIMIT,
        .coinbase = VALIDATOR,
        .base_fee = BASE_FEE,
    };
}

fn seedToken(db: *Database, token: Address) !void {
    const hash = try db.set_code(&.{0xEF});
    try db.set_account(token.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    try db.set_storage(token.bytes, slots.CURRENCY, tempo.storage.shortString("USD"));
    try db.set_storage(token.bytes, slots.NEXT_QUOTE_AND_POLICY, slots.policyWord(primitives.ZERO_ADDRESS, 1));
    try db.set_storage(token.bytes, slots.SUPPLY_CAP, std.math.maxInt(u128));
}

fn seedBalance(db: *Database, token: Address, account: Address, amount: u256) !void {
    try db.set_storage(token.bytes, slots.balance(account), amount);
}

fn seedContract(db: *Database, addr: Address, code: []const u8) !void {
    const hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
}

fn bal(db: *Database, token: Address, account: Address) !u256 {
    return db.get_storage(token.bytes, slots.balance(account));
}

fn nonceOf(db: *Database, account: Address) !u64 {
    return if (try db.get_account(account.bytes)) |acc| acc.nonce else 0;
}

fn encode(comptime selector: [4]u8, comptime count: usize, words: [count]u256) [4 + count * 32]u8 {
    var out: [4 + count * 32]u8 = undefined;
    out[0..4].* = selector;
    for (words, 0..) |word, idx| std.mem.writeInt(u256, out[4 + idx * 32 ..][0..32], word, .big);
    return out;
}

fn transferData(to: Address, amount: u256) [68]u8 {
    return encode(tempo.abi.tip20.transfer, 2, .{ aw(to), amount });
}

fn stdTx(to: ?Address, nonce: u64, gas_limit: u64, input: []const u8) host_mod.Transaction {
    return .{
        .kind = .eip1559,
        .sender = ALICE,
        .to = to,
        .nonce = nonce,
        .gas_limit = gas_limit,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = BASE_FEE, .max_priority_fee_per_gas = 0 } },
        .input = input,
    };
}

fn addressOf(point: [65]u8) Address {
    var hash: [32]u8 = undefined;
    Keccak256.hash(point[1..], &hash, .{});
    var out: Address = undefined;
    @memcpy(&out.bytes, hash[12..]);
    return out;
}

fn lowS(s: [32]u8, order: u256) [32]u8 {
    const value = std.mem.readInt(u256, &s, .big);
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, if (value > order / 2) order - value else value, .big);
    return out;
}

const K1Signer = struct {
    key: K1.KeyPair,
    address: Address,

    fn init(seed: u8) !K1Signer {
        const key = try K1.KeyPair.generateDeterministic(@splat(seed));
        return .{ .key = key, .address = addressOf(key.public_key.toUncompressedSec1()) };
    }

    fn sign(self: K1Signer, hash: [32]u8) !tempo.signature.Secp256k1 {
        const order: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        const raw = (try self.key.signPrehashed(hash, null)).toBytes();
        const s = lowS(raw[32..64].*, order);
        var sig = tempo.signature.Secp256k1{
            .r = std.mem.readInt(u256, raw[0..32], .big),
            .s = std.mem.readInt(u256, &s, .big),
            .y_parity = 0,
        };
        const got = tempo.signature.recoverSecp256k1(sig, hash) catch null;
        if (got == null or !got.?.equals(self.address)) sig.y_parity = 1;
        return sig;
    }
};

const R1Signer = struct {
    key: R1.KeyPair,
    point: [65]u8,
    address: Address,

    fn init(seed: u8) !R1Signer {
        const key = try R1.KeyPair.generateDeterministic(@splat(seed));
        const point = key.public_key.toUncompressedSec1();
        return .{ .key = key, .point = point, .address = addressOf(point) };
    }

    fn sign(self: R1Signer, hash: [32]u8) !tempo.signature.P256 {
        const order: u256 = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551;
        const raw = (try self.key.sign(&hash, null)).toBytes();
        return .{
            .r = raw[0..32].*,
            .s = lowS(raw[32..64].*, order),
            .x = self.point[1..33].*,
            .y = self.point[33..65].*,
            .pre_hash = true,
        };
    }
};

test "E2E Tempo: TIP-20 transfer pays its fee in PathUSD and credits the validator" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedToken(&db, PATH_USD);
    try seedBalance(&db, PATH_USD, ALICE, 10_000_000);
    var host = try Host.init(testing.allocator, &db, block());
    defer host.deinit();

    const data = transferData(BOB, 250_000);
    var r = try host.execute(stdTx(PATH_USD, 0, 100_000, &data));
    defer r.deinit(testing.allocator);

    try testing.expect(r.receipt.success);
    // 21,380 intrinsic + 31,274 precompile: the fee pre-charge leaves the sender's
    // balance, reward and policy slots warm, so only the recipient side is cold.
    try testing.expectEqual(@as(u64, 52_654), r.receipt.gas_used);
    try testing.expectEqual(@as(usize, 32), r.receipt.output.len);
    try testing.expectEqual(@as(u8, 1), r.receipt.output[31]);
    try testing.expect(r.payment);
    try testing.expect(r.fee_token.equals(PATH_USD));
    try testing.expect(r.fee_payer.equals(ALICE));
    try testing.expectEqual(@as(u256, 1_000), r.fee_collected);
    // 52,654 gas * 10 gwei = 526.54 token units, rounded up.
    try testing.expectEqual(@as(u256, 527), r.fee_spent);
    try testing.expectEqual(@as(u256, 527), r.validator_credit);

    try testing.expectEqual(@as(u256, 10_000_000 - 250_000 - 527), try bal(&db, PATH_USD, ALICE));
    try testing.expectEqual(@as(u256, 250_000), try bal(&db, PATH_USD, BOB));
    try testing.expectEqual(@as(u256, 527), try bal(&db, PATH_USD, FM));
    try testing.expectEqual(@as(u256, 527), try db.get_storage(FM.bytes, fm_slots.collectedFees(VALIDATOR, PATH_USD)));
    try testing.expectEqual(@as(u64, 1), try nonceOf(&db, ALICE));
    // No native balance exists anywhere.
    try testing.expectEqual(@as(u256, 0), (try db.get_account(ALICE.bytes)).?.balance);
    try testing.expect((try db.get_account(VALIDATOR.bytes)) == null);

    // The validator withdraws through distributeFees.
    const distribute = encode(tempo.abi.fee_manager.distribute_fees, 2, .{ aw(VALIDATOR), aw(PATH_USD) });
    var d = try host.execute(stdTx(FM, 1, 200_000, &distribute));
    defer d.deinit(testing.allocator);
    try testing.expect(d.receipt.success);
    try testing.expect(!d.payment);
    try testing.expectEqual(@as(u256, 527), try bal(&db, PATH_USD, VALIDATOR));
    const total = (try bal(&db, PATH_USD, ALICE)) + (try bal(&db, PATH_USD, BOB)) +
        (try bal(&db, PATH_USD, FM)) + (try bal(&db, PATH_USD, VALIDATOR));
    try testing.expectEqual(@as(u256, 10_000_000), total);
}

test "E2E Tempo: Fee AMM settles a PathUSD fee for a validator paid in another token" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedToken(&db, PATH_USD);
    try seedToken(&db, USD_B);
    try seedBalance(&db, PATH_USD, ALICE, 10_000_000);
    try seedBalance(&db, USD_B, ALICE, 10_000_000);
    try db.set_storage(FM.bytes, fm_slots.validatorToken(VALIDATOR), aw(USD_B));
    var host = try Host.init(testing.allocator, &db, block());
    defer host.deinit();
    const pool_slot = fm_slots.pool(tempo.fees.poolId(PATH_USD, USD_B));
    const data = transferData(BOB, 1_000);

    // No liquidity: the transaction is invalid and changes nothing.
    try testing.expectError(error.FeeCollectionFailed, host.execute(stdTx(PATH_USD, 0, 100_000, &data)));
    try testing.expectEqual(@as(u64, 0), try nonceOf(&db, ALICE));
    try testing.expectEqual(@as(u256, 10_000_000), try bal(&db, PATH_USD, ALICE));

    // Alice provides liquidity, paying that fee in USD_B (the pool token itself).
    const mint = encode(tempo.abi.fee_manager.mint, 4, .{ aw(PATH_USD), aw(USD_B), 1_000_000, aw(ALICE) });
    var mint_tx = stdTx(FM, 0, 400_000, &mint);
    try db.set_storage(FM.bytes, fm_slots.userToken(ALICE), aw(USD_B));
    var m = try host.execute(mint_tx);
    defer m.deinit(testing.allocator);
    try testing.expect(m.receipt.success);
    try testing.expect(m.fee_token.equals(USD_B));
    try testing.expectEqual(@as(u256, 499_000), std.mem.readInt(u256, m.receipt.output[0..32], .big));
    var pool = tempo.fees.Pool.decode(try db.get_storage(FM.bytes, pool_slot));
    try testing.expectEqual(@as(u128, 1_000_000), pool.reserve_validator_token);

    // Now a PathUSD-paying transfer is admitted and swapped at 0.9970.
    try db.set_storage(FM.bytes, fm_slots.userToken(ALICE), aw(PATH_USD));
    mint_tx = stdTx(PATH_USD, 1, 100_000, &data);
    var r = try host.execute(mint_tx);
    defer r.deinit(testing.allocator);
    try testing.expect(r.receipt.success);
    try testing.expect(r.fee_token.equals(PATH_USD));
    const credit = tempo.fees.computeAmountOut(r.fee_spent).?;
    try testing.expectEqual(credit, r.validator_credit);
    try testing.expect(credit < r.fee_spent);
    pool = tempo.fees.Pool.decode(try db.get_storage(FM.bytes, pool_slot));
    try testing.expectEqual(@as(u256, r.fee_spent), pool.reserve_user_token);
    try testing.expectEqual(@as(u256, 1_000_000) - credit, pool.reserve_validator_token);
    // The validator ledger also holds the mint transaction's USD_B fee.
    try testing.expectEqual(
        credit + m.fee_spent,
        try db.get_storage(FM.bytes, fm_slots.collectedFees(VALIDATOR, USD_B)),
    );
    // Fee manager custody: PathUSD = pool user reserve; USD_B = pool reserve + ledgers.
    try testing.expectEqual(@as(u256, r.fee_spent), try bal(&db, PATH_USD, FM));
    try testing.expectEqual(
        @as(u256, pool.reserve_validator_token) + credit + m.fee_spent,
        try bal(&db, USD_B, FM),
    );
}

test "E2E Tempo: 0x76 batch is atomic, uses a 2D nonce, a P256 signer and a sponsor" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const passkey = try R1Signer.init(31);
    const sponsor = try K1Signer.init(32);
    try seedToken(&db, PATH_USD);
    try seedBalance(&db, PATH_USD, passkey.address, 1_000_000);
    try seedBalance(&db, PATH_USD, sponsor.address, 1_000_000);
    // CALLDATALOAD(0); PUSH1 0; SSTORE; STOP.
    try seedContract(&db, CONTRACT, &.{ 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00 });
    var host = try Host.init(testing.allocator, &db, block());
    defer host.deinit();

    const pay_bob = transferData(BOB, 100);
    const pay_lp = transferData(LP, 200);
    var word: [32]u8 = @splat(0);
    word[31] = 0x42;
    const calls = [_]Call{
        .{ .to = PATH_USD, .input = &pay_bob },
        .{ .to = PATH_USD, .input = &pay_lp },
        .{ .to = CONTRACT, .input = &word },
    };
    var tx = TempoTx{
        .chain_id = 4_217,
        .max_fee_per_gas = BASE_FEE,
        .gas_limit = 300_000,
        .calls = &calls,
        .nonce_key = 77,
        .nonce = 0,
        .valid_before = 1_768_000_001,
        .fee_token = PATH_USD,
        .fee_payer_signature = .{ .r = 1, .s = 1, .y_parity = 0 },
        .signature = .{ .p256 = try passkey.sign(@splat(0)) },
    };
    tx.signature = .{ .p256 = try passkey.sign(tempo.tx.signingHash(tx)) };
    tx.fee_payer_signature = try sponsor.sign(tempo.tx.feePayerHash(tx, passkey.address));

    var r = try host.executeTempo(tx);
    defer r.deinit(testing.allocator);
    try testing.expect(r.receipt.success);
    try testing.expect(!r.payment);
    try testing.expect(r.fee_payer.equals(sponsor.address));
    try testing.expectEqual(@as(u256, 999_700), try bal(&db, PATH_USD, passkey.address));
    try testing.expectEqual(@as(u256, 100), try bal(&db, PATH_USD, BOB));
    try testing.expectEqual(@as(u256, 200), try bal(&db, PATH_USD, LP));
    try testing.expectEqual(@as(u256, 0x42), try db.get_storage(CONTRACT.bytes, 0));
    try testing.expectEqual(@as(u256, 1_000_000) - r.fee_spent, try bal(&db, PATH_USD, sponsor.address));
    // The 2D nonce advanced; the protocol nonce did not.
    const nonce_slot = tempo.nonce.slots.nonce(passkey.address, 77);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(tempo.nonce.ADDRESS.bytes, nonce_slot));
    try testing.expectEqual(@as(u64, 0), try nonceOf(&db, passkey.address));
    // Intrinsic: 21,000 + 5,000 P256 + 2 * 2,600 extra calls + calldata + 22,100 new nonce key.
    const tokens = 2 * tempo.tx.calldataTokens(&pay_bob) + tempo.tx.calldataTokens(&word);
    try testing.expectEqual(
        @as(u64, 21_000 + 5_000 + 5_200 + 22_100) + tokens * 4,
        tempo.tx.intrinsicGas(tx, .T0, true).gas,
    );

    // Replay: the 2D nonce is spent.
    try testing.expectError(error.NonceMismatch, host.executeTempo(tx));

    // A failing call rolls back the whole batch; the fee and the nonce stay consumed.
    const too_much = transferData(LP, 5_000_000);
    const failing = [_]Call{ .{ .to = PATH_USD, .input = &pay_bob }, .{ .to = PATH_USD, .input = &too_much } };
    tx.calls = &failing;
    tx.nonce = 1;
    tx.signature = .{ .p256 = try passkey.sign(tempo.tx.signingHash(tx)) };
    tx.fee_payer_signature = try sponsor.sign(tempo.tx.feePayerHash(tx, passkey.address));
    const sponsor_before = try bal(&db, PATH_USD, sponsor.address);
    var f = try host.executeTempo(tx);
    defer f.deinit(testing.allocator);
    try testing.expect(!f.receipt.success);
    try testing.expect(f.payment);
    try testing.expectEqualSlices(u8, &tempo.abi.tip20.InsufficientBalance, f.receipt.output[0..4]);
    try testing.expectEqual(@as(u256, 100), try bal(&db, PATH_USD, BOB));
    try testing.expectEqual(@as(u256, 999_700), try bal(&db, PATH_USD, passkey.address));
    try testing.expectEqual(sponsor_before - f.fee_spent, try bal(&db, PATH_USD, sponsor.address));
    try testing.expectEqual(@as(u256, 2), try db.get_storage(tempo.nonce.ADDRESS.bytes, nonce_slot));

    // Tampering with a signed field invalidates the passkey signature.
    tx.nonce = 2;
    try testing.expectError(error.InvalidSignature, host.executeTempo(tx));
}

test "E2E Tempo: validity window, CREATE in a batch and precompile revert rollback" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const signer = try K1Signer.init(41);
    try seedToken(&db, PATH_USD);
    try seedBalance(&db, PATH_USD, signer.address, 10_000_000);
    try seedBalance(&db, PATH_USD, BOB, 50);
    var host = try Host.init(testing.allocator, &db, block());
    defer host.deinit();

    // PUSH1 1; PUSH1 0; RETURN -> deploys one zero byte.
    const initcode = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0xf3 };
    const pay = transferData(BOB, 10);
    const calls = [_]Call{ .{ .to = null, .input = &initcode }, .{ .to = PATH_USD, .input = &pay } };
    var tx = TempoTx{
        .chain_id = 4_217,
        .max_fee_per_gas = BASE_FEE,
        .gas_limit = 400_000,
        .calls = &calls,
        .valid_after = 1_768_000_001,
        .signature = .{ .secp256k1 = .{ .r = 1, .s = 1, .y_parity = 0 } },
    };
    try testing.expectError(error.TxNotYetValid, host.executeTempoRecovered(tx, signer.address, signer.address));
    tx.valid_after = 1_768_000_000;
    tx.valid_before = 1_768_000_000;
    try testing.expectError(
        error.InvalidValidityWindow,
        host.executeTempoRecovered(tx, signer.address, signer.address),
    );
    tx.valid_before = null;
    tx.signature = .{ .secp256k1 = try signer.sign(tempo.tx.signingHash(tx)) };
    var r = try host.executeTempo(tx);
    defer r.deinit(testing.allocator);
    try testing.expect(r.receipt.success);
    const created = r.receipt.created_address orelse return error.MissingCreatedAddress;
    const expected_address = try primitives.Address.getContractAddress(testing.allocator, signer.address, 0);
    try testing.expect(created.equals(expected_address));
    const code = try db.get_code((try db.get_account(created.bytes)).?.code_hash);
    try testing.expectEqual(@as(usize, 1), code.len);
    try testing.expectEqual(@as(u64, 1), try nonceOf(&db, signer.address));
    try testing.expectEqual(@as(u256, 60), try bal(&db, PATH_USD, BOB));
    // No fee token was named: the default PathUSD paid.
    try testing.expect(r.fee_token.equals(PATH_USD));

    // transferFrom spends the allowance, then fails on the balance: the EVM rolls the
    // allowance write back with the reverted call.
    const allowance_slot = slots.allowance(BOB, ALICE);
    try db.set_storage(PATH_USD.bytes, allowance_slot, 1_000);
    try seedBalance(&db, PATH_USD, ALICE, 1_000_000);
    const pull = encode(tempo.abi.tip20.transfer_from, 3, .{ aw(BOB), aw(LP), 500 });
    var p = try host.execute(stdTx(PATH_USD, 0, 200_000, &pull));
    defer p.deinit(testing.allocator);
    try testing.expect(!p.receipt.success);
    try testing.expectEqualSlices(u8, &tempo.abi.tip20.InsufficientBalance, p.receipt.output[0..4]);
    try testing.expectEqual(@as(u256, 1_000), try db.get_storage(PATH_USD.bytes, allowance_slot));
    try testing.expectEqual(@as(u256, 0), try bal(&db, PATH_USD, LP));
}

test "E2E Tempo: unmodeled precompiles abort, 0x100 is absent at T0 and value is refused" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedToken(&db, PATH_USD);
    try seedBalance(&db, PATH_USD, ALICE, 10_000_000);
    var host = try Host.init(testing.allocator, &db, block());
    defer host.deinit();

    const name = tempo.abi.selector("name()");
    try testing.expectError(error.Unmodeled, host.execute(stdTx(PATH_USD, 0, 100_000, &name)));
    try testing.expectError(
        error.Unmodeled,
        host.execute(stdTx(tempo.system_contracts.STABLECOIN_DEX, 0, 100_000, &name)),
    );
    try testing.expectError(
        error.Unmodeled,
        host.execute(stdTx(tempo.system_contracts.TIP20_FACTORY, 0, 100_000, &name)),
    );
    try testing.expectEqual(@as(u64, 0), try nonceOf(&db, ALICE));
    try testing.expectEqual(@as(u256, 10_000_000), try bal(&db, PATH_USD, ALICE));

    var with_value = stdTx(BOB, 0, 100_000, &.{});
    with_value.value = 1;
    try testing.expectError(error.ValueTransferNotAllowed, host.execute(with_value));
    var blob = stdTx(BOB, 0, 100_000, &.{});
    blob.kind = .eip4844;
    try testing.expectError(error.TxTypeNotSupported, host.execute(blob));
    try testing.expectError(error.GasLimitExceedsCap, host.execute(stdTx(BOB, 0, 16_777_217, &.{})));
    try testing.expectError(error.NonceMismatch, host.execute(stdTx(BOB, 5, 100_000, &.{})));
    var cheap = stdTx(BOB, 0, 100_000, &.{});
    cheap.fee = .{ .dynamic = .{ .max_fee_per_gas = BASE_FEE - 1, .max_priority_fee_per_gas = 0 } };
    try testing.expectError(error.GasPriceBelowBaseFee, host.execute(cheap));
    try testing.expectError(
        error.InsufficientFeeTokenBalance,
        host.execute(.{ .sender = LP, .to = BOB, .gas_limit = 100_000, .fee = stdTx(BOB, 0, 0, &.{}).fee }),
    );

    // P256VERIFY is not a precompile before T1C: 0x100 is an empty account.
    var vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    var r = try host.execute(stdTx(tempo.precompiles.P256_VERIFY_ADDRESS, 0, 100_000, &vec));
    defer r.deinit(testing.allocator);
    try testing.expect(r.receipt.success);
    try testing.expectEqual(@as(usize, 0), r.receipt.output.len);
    // The EIP-7623 floor (10 gas per token) exceeds the 4 gas per token actually charged.
    try testing.expectEqual(tempo.tx.TX_BASE_GAS + tempo.tx.calldataTokens(&vec) * 10, r.receipt.gas_used);
}

test "E2E Tempo: portable, optimized and JIT EvmProfiles produce bit-identical results" {
    // Sum 1..50 into slot 0.
    const loop_code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01,
        0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
        0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
    };
    var baseline: ?[3]u256 = null;
    const ci_profiles = [_]host_mod.EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedToken(&db, PATH_USD);
        try seedBalance(&db, PATH_USD, ALICE, 10_000_000);
        try seedContract(&db, CONTRACT, &loop_code);
        var host = try TempoHost(.mainnet, .T0, profile).init(testing.allocator, &db, block());
        defer host.deinit();

        var gas_sum: u256 = 0;
        var nonce: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            const data = transferData(BOB, 7);
            var r = try host.execute(stdTx(if (nonce % 2 == 0) CONTRACT else PATH_USD, nonce, 500_000, &data));
            defer r.deinit(testing.allocator);
            try testing.expect(r.receipt.success);
            gas_sum += r.receipt.gas_used;
        }
        try testing.expectEqual(@as(u256, 1275), try db.get_storage(CONTRACT.bytes, 0));
        const digest = [3]u256{ gas_sum, try bal(&db, PATH_USD, ALICE), try bal(&db, PATH_USD, FM) };
        if (baseline) |expected| {
            try testing.expectEqual(expected, digest);
        } else {
            baseline = digest;
        }
    }
}
