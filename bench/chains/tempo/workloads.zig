//! Tempo (`4217`, T0) benchmark workloads shared by `bench_tempo.zig` and the C-ABI
//! bridge. The Rust comparator (`compare/src/main.rs`) rebuilds the same state and
//! transactions from the same constants.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const tempo = chains.tempo;
pub const host_common = chains.host_common;
pub const Address = voltaire.Address;
pub const Database = evm.Database;
const slots = tempo.tip20.slots;
const fm_slots = tempo.fee_manager.slots;
const aw = tempo.storage.addressWord;
const Keccak256 = std.crypto.hash.sha3.Keccak256;
const R1 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const PATH_USD = tempo.system_contracts.PATH_USD;
pub const USD_B = tempo.system_contracts.tip20Address(2);
pub const FM = tempo.system_contracts.TIP_FEE_MANAGER;
pub const SENDER = Address.fromU256(0xA11CE);
pub const RECIPIENT = Address.fromU256(0xB0B);
pub const RECIPIENT_2 = Address.fromU256(0xCA401);
pub const VALIDATOR = Address.fromU256(0x7A1);
pub const CONTRACT = Address.fromU256(0xC0DE);

pub const INITIAL_BALANCE: u256 = 1_000_000_000_000;
pub const POOL_RESERVE: u128 = 500_000_000;
pub const BASE_FEE: u64 = tempo.eip1559.T0_BASE_FEE;
pub const MAX_FEE: u64 = 12_000_000_000;
pub const PRIORITY_FEE: u64 = 1_000_000_000;
pub const TIMESTAMP: u64 = 1_768_000_000;
pub const BLOCK_NUMBER: u64 = 1_000;
pub const BATCH_NONCE_KEY: u256 = 7;
pub const P256_SEED: u8 = 0x31;

/// 200-iteration arithmetic + CLZ loop storing a checksum into slot 0.
pub const COMPUTE_CLZ_CODE = [_]u8{
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x1e, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90,
    0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 keccak256 mapping-slot derivations XORed into slot 0.
pub const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60,
    0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01,
    0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

pub const Workload = enum(u8) {
    tip20_transfer = 0,
    fee_amm_settlement = 1,
    tempo_batch_3 = 2,
    tempo_p256_transfer = 3,
    compute_clz_loop = 4,
    keccak_mapping = 5,
    tempo_webauthn_sponsored = 6,

    pub const ALL = [_]Workload{
        .tip20_transfer,   .fee_amm_settlement, .tempo_batch_3,            .tempo_p256_transfer,
        .compute_clz_loop, .keccak_mapping,     .tempo_webauthn_sponsored,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .tip20_transfer => "tip20_payment_pathusd",
            .fee_amm_settlement => "fee_amm_settlement_swap",
            .tempo_batch_3 => "tempo_0x76_batch_3_transfers",
            .tempo_p256_transfer => "tempo_0x76_p256_passkey",
            .compute_clz_loop => "compute_clz_loop_200",
            .keccak_mapping => "keccak_mapping_slot_64",
            .tempo_webauthn_sponsored => "tempo_0x76_webauthn_sponsored",
        };
    }

    pub fn fromId(id: u8) ?Workload {
        return if (id < ALL.len) @fromBackingInt(@intCast(id)) else null;
    }
};

pub fn transferData(to: Address, amount: u256) [68]u8 {
    var out: [68]u8 = @splat(0);
    out[0..4].* = tempo.abi.tip20.transfer;
    std.mem.writeInt(u256, out[4..36], aw(to), .big);
    std.mem.writeInt(u256, out[36..68], amount, .big);
    return out;
}

fn addressOf(point: [65]u8) Address {
    var hash: [32]u8 = undefined;
    Keccak256.hash(point[1..], &hash, .{});
    var out: Address = undefined;
    @memcpy(&out.bytes, hash[12..]);
    return out;
}

fn lowS(s: [32]u8) [32]u8 {
    const order: u256 = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551;
    const value = std.mem.readInt(u256, &s, .big);
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, if (value > order / 2) order - value else value, .big);
    return out;
}

/// Calldata and pre-signed transactions built once per run.
pub const Fixture = struct {
    pay_1: [68]u8,
    pay_2: [68]u8,
    pay_3: [68]u8,
    batch_calls: [3]tempo.tx.Call,
    single_call: [1]tempo.tx.Call,
    passkey: Address,
    p256_hash: [32]u8,
    p256: tempo.signature.P256,
    webauthn_buf: [256]u8,
    webauthn: tempo.signature.WebAuthn,

    /// Fill `self` in place: the call slices point into `self`.
    pub fn init(self: *Fixture) !void {
        self.pay_1 = transferData(RECIPIENT, 1_000_000);
        self.pay_2 = transferData(RECIPIENT_2, 2_000_000);
        self.pay_3 = transferData(RECIPIENT, 3_000_000);
        self.batch_calls = .{
            .{ .to = PATH_USD, .input = &self.pay_1 },
            .{ .to = PATH_USD, .input = &self.pay_2 },
            .{ .to = PATH_USD, .input = &self.pay_3 },
        };
        self.single_call = .{.{ .to = PATH_USD, .input = &self.pay_1 }};
        const key = try R1.KeyPair.generateDeterministic(@splat(P256_SEED));
        const point = key.public_key.toUncompressedSec1();
        self.passkey = addressOf(point);
        const dummy = tempo.signature.P256{ .r = @splat(0), .s = @splat(0), .x = @splat(0), .y = @splat(0) };

        self.p256_hash = tempo.tx.signingHash(self.p256Tx(dummy));
        const raw = (try key.sign(&self.p256_hash, null)).toBytes();
        self.p256 = .{
            .r = raw[0..32].*,
            .s = lowS(raw[32..64].*),
            .x = point[1..33].*,
            .y = point[33..65].*,
            .pre_hash = true,
        };

        // WebAuthn assertion over the sponsored transaction: authenticatorData(37) ‖ clientDataJSON.
        self.webauthn = .{ .data = &.{}, .r = @splat(0), .s = @splat(0), .x = self.p256.x, .y = self.p256.y };
        const hash = tempo.tx.signingHash(self.webauthnTx());
        var challenge: [43]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &hash);
        @memset(self.webauthn_buf[0..37], 0x11);
        self.webauthn_buf[32] = 0x05;
        const json = try std.fmt.bufPrint(
            self.webauthn_buf[37..],
            "{{\"type\":\"webauthn.get\",\"challenge\":\"{s}\",\"origin\":\"https://tempo.xyz\"}}",
            .{&challenge},
        );
        var message: [69]u8 = undefined;
        @memcpy(message[0..37], self.webauthn_buf[0..37]);
        std.crypto.hash.sha2.Sha256.hash(json, message[37..69], .{});
        const wraw = (try key.sign(&message, null)).toBytes();
        self.webauthn.data = self.webauthn_buf[0 .. 37 + json.len];
        self.webauthn.r = wraw[0..32].*;
        self.webauthn.s = lowS(wraw[32..64].*);
    }

    pub fn batchTx(self: *const Fixture) tempo.tx.TempoTx {
        return .{
            .chain_id = 4_217,
            .max_priority_fee_per_gas = PRIORITY_FEE,
            .max_fee_per_gas = MAX_FEE,
            .gas_limit = 300_000,
            .calls = &self.batch_calls,
            .nonce_key = BATCH_NONCE_KEY,
            .signature = .{ .secp256k1 = .{ .r = 1, .s = 1, .y_parity = 0 } },
        };
    }

    fn p256Tx(self: *const Fixture, sig: tempo.signature.P256) tempo.tx.TempoTx {
        return .{
            .chain_id = 4_217,
            .max_priority_fee_per_gas = PRIORITY_FEE,
            .max_fee_per_gas = MAX_FEE,
            .gas_limit = 150_000,
            .calls = &self.single_call,
            .signature = .{ .p256 = sig },
        };
    }

    /// WebAuthn-signed, sponsored by `SENDER` (recovered path for the sponsor).
    fn webauthnTx(self: *const Fixture) tempo.tx.TempoTx {
        return .{
            .chain_id = 4_217,
            .max_priority_fee_per_gas = PRIORITY_FEE,
            .max_fee_per_gas = MAX_FEE,
            .gas_limit = 150_000,
            .calls = &self.single_call,
            .fee_token = PATH_USD,
            .signature = .{ .webauthn = self.webauthn },
        };
    }
};

pub fn block() host_common.Block {
    return .{
        .chain_id = 4_217,
        .number = BLOCK_NUMBER,
        .timestamp = TIMESTAMP,
        .gas_limit = tempo.hardforks.BLOCK_GAS_LIMIT,
        .coinbase = VALIDATOR,
        .base_fee = BASE_FEE,
    };
}

fn seedToken(db: *Database, token: Address) !void {
    const hash = try db.set_code(&.{0xEF});
    try db.set_account(token.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    try db.set_storage(token.bytes, slots.CURRENCY, tempo.storage.shortString("USD"));
    try db.set_storage(token.bytes, slots.NEXT_QUOTE_AND_POLICY, slots.policyWord(voltaire.ZERO_ADDRESS, 1));
    try db.set_storage(token.bytes, slots.SUPPLY_CAP, std.math.maxInt(u128));
}

/// Seed tokens, balances, the PathUSD -> USD_B pool and the workload's contract.
pub fn seed(db: *Database, workload: Workload, fixture: *const Fixture) !void {
    try seedToken(db, PATH_USD);
    try seedToken(db, USD_B);
    try db.set_storage(PATH_USD.bytes, slots.balance(SENDER), INITIAL_BALANCE);
    try db.set_storage(PATH_USD.bytes, slots.balance(fixture.passkey), INITIAL_BALANCE);
    const pool = tempo.fees.Pool{ .reserve_validator_token = POOL_RESERVE };
    try db.set_storage(FM.bytes, fm_slots.pool(tempo.fees.poolId(PATH_USD, USD_B)), pool.encode());
    try db.set_storage(USD_B.bytes, slots.balance(FM), POOL_RESERVE);
    if (workload == .fee_amm_settlement) {
        try db.set_storage(FM.bytes, fm_slots.validatorToken(VALIDATOR), aw(USD_B));
    }
    const code: ?[]const u8 = switch (workload) {
        .compute_clz_loop => &COMPUTE_CLZ_CODE,
        .keccak_mapping => &KECCAK_MAPPING_CODE,
        else => null,
    };
    if (code) |bytes| {
        const hash = try db.set_code(bytes);
        try db.set_account(CONTRACT.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }
}

/// Execute `workload` once on `host` (any `TempoHost` instantiation).
pub fn run(host: anytype, workload: Workload, fixture: *const Fixture) !chains.hosts.tempo.TempoReceipt {
    switch (workload) {
        .tip20_transfer, .fee_amm_settlement, .compute_clz_loop, .keccak_mapping => {
            const to_token = workload == .tip20_transfer or workload == .fee_amm_settlement;
            return host.execute(.{
                .kind = .eip1559,
                .sender = SENDER,
                .to = if (to_token) PATH_USD else CONTRACT,
                .nonce = 0,
                .gas_limit = if (to_token) 100_000 else 1_000_000,
                .fee = .{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = PRIORITY_FEE } },
                .input = if (to_token) &fixture.pay_1 else &.{},
            });
        },
        .tempo_batch_3 => return host.executeTempoRecovered(fixture.batchTx(), SENDER, SENDER),
        .tempo_p256_transfer => return host.executeTempo(fixture.p256Tx(fixture.p256)),
        .tempo_webauthn_sponsored => {
            const tx = fixture.webauthnTx();
            const sender = try tempo.signature.recover(tx.signature, tempo.tx.signingHash(tx));
            return host.executeTempoRecovered(tx, sender, SENDER);
        },
    }
}

/// Post-state every engine and profile must agree on.
pub const Digest = struct {
    success: bool,
    gas_used: u64,
    fee_spent: u256,
    validator_credit: u256,
    sender_balance: u256,
    recipient_balance: u256,
    fee_manager_balance: u256,
    pool: u256,
    slot0: u256,
    output_len: usize,
};

pub fn digest(db: *Database, receipt: anytype, workload: Workload, fixture: *const Fixture) !Digest {
    const sender = switch (workload) {
        .tempo_p256_transfer => fixture.passkey,
        else => SENDER,
    };
    return .{
        .success = receipt.receipt.success,
        .gas_used = receipt.receipt.gas_used,
        .fee_spent = receipt.fee_spent,
        .validator_credit = receipt.validator_credit,
        .sender_balance = try db.get_storage(PATH_USD.bytes, slots.balance(sender)),
        .recipient_balance = try db.get_storage(PATH_USD.bytes, slots.balance(RECIPIENT)),
        .fee_manager_balance = try db.get_storage(PATH_USD.bytes, slots.balance(FM)),
        .pool = try db.get_storage(FM.bytes, fm_slots.pool(tempo.fees.poolId(PATH_USD, USD_B))),
        .slot0 = try db.get_storage(CONTRACT.bytes, 0),
        .output_len = receipt.receipt.output.len,
    };
}
