//! Shared Plasma benchmark workloads, bytecode, and seeded state for
//! `bench_plasma.zig` and `guillotine_plasma_bridge.zig`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const plasma = chains.plasma;
pub const host_common = chains.host_common;
pub const Address = voltaire.Address;
pub const Database = evm.Database;

pub const XPL: u256 = 1_000_000_000_000_000_000;
pub const SENDER = Address.fromU256(0xA11CE);
pub const RECIPIENT = Address.fromU256(0xB0B);
pub const CONTRACT = Address.fromU256(0xC0DE);
pub const PAYMASTER = Address.fromU256(0xFA7E);
pub const USDT0 = plasma.system_contracts.USDT0;
pub const BENEFICIARY = plasma.system_contracts.MAINNET_BENEFICIARY;

pub const BLOCK_NUMBER: u64 = 33_300_000;
pub const TIMESTAMP: u64 = 1_790_000_000;
pub const BASE_FEE: u64 = 10_000_000_000;
pub const MAX_FEE: u64 = 20_000_000_000;
pub const PRIORITY_FEE: u64 = 1_000_000_000;
pub const INITIAL_XPL: u256 = 1_000 * XPL;
pub const INITIAL_USDT0: u256 = 1_000_000_000_000;
pub const TRANSFER_AMOUNT: u256 = 250_000;
/// 0.25 USDT0 (6 decimals) per XPL.
pub const GAS_TOKEN_RATE: u256 = 250_000;
pub const GAS_TOKEN_MAX_COST: u256 = 1_000_000;

/// Minimal ERC-20: `transfer` and `transferFrom` with a `Transfer` log.
/// `balanceOf[a]` is slot `a`; `allowance[from][spender]` is slot `keccak256(from ++ spender)`.
pub const TOKEN_CODE = [_]u8{
    0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c, 0x80, 0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x14, 0x61, 0x00, 0x22,
    0x57, 0x80, 0x63, 0x23, 0xb8, 0x72, 0xdd, 0x14, 0x61, 0x00, 0x2f, 0x57, 0x5b, 0x60, 0x00, 0x60,
    0x00, 0xfd, 0x5b, 0x50, 0x33, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x61, 0x00, 0x55, 0x56, 0x5b,
    0x50, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x60, 0x44, 0x35, 0x82, 0x60, 0x00, 0x52, 0x33, 0x60,
    0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x80, 0x54, 0x82, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57,
    0x82, 0x90, 0x03, 0x90, 0x55, 0x5b, 0x82, 0x54, 0x81, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57, 0x81,
    0x90, 0x03, 0x83, 0x55, 0x81, 0x54, 0x81, 0x01, 0x82, 0x55, 0x60, 0x00, 0x52, 0x90, 0x7f, 0xdd,
    0xf2, 0x52, 0xad, 0x1b, 0xe2, 0xc8, 0x9b, 0x69, 0xc2, 0xb0, 0x68, 0xfc, 0x37, 0x8d, 0xaa, 0x95,
    0x2b, 0xa7, 0xf1, 0x63, 0xc4, 0xa1, 0x16, 0x28, 0xf5, 0x5a, 0x4d, 0xf5, 0x23, 0xb3, 0xef, 0x60,
    0x20, 0x60, 0x00, 0xa3, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
};

/// 200-iteration arithmetic loop storing `sum(1..200)` into slot 0 (Prague opcodes only).
pub const COMPUTE_LOOP_CODE = [_]u8{
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x91, 0x01, 0x90, 0x60, 0x01,
    0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// Repeated keccak256 mapping slot derivation (64 iterations) + SSTORE(0, acc).
pub const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60,
    0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 constant-product AMM swap quotes: out = (dx * 997 * y) / (x * 1000 + dx * 997).
pub const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61,
    0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01,
    0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// Fee lane a workload runs in.
pub const Lane = enum(u8) {
    standard = 0,
    sponsored_zero = 1,
    gas_token = 2,
};

pub fn word(addr: Address) u256 {
    return std.mem.readInt(u160, &addr.bytes, .big);
}

pub fn allowanceSlot(owner: Address, spender: Address) u256 {
    var preimage: [64]u8 = @splat(0);
    @memcpy(preimage[12..32], &owner.bytes);
    @memcpy(preimage[44..64], &spender.bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &digest, .{});
    return std.mem.readInt(u256, &digest, .big);
}

/// `transfer(RECIPIENT, TRANSFER_AMOUNT)` calldata.
pub fn transferCalldata() [68]u8 {
    var out: [68]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], plasma.paymaster.SELECTOR_TRANSFER, .big);
    std.mem.writeInt(u256, out[4..36], word(RECIPIENT), .big);
    std.mem.writeInt(u256, out[36..68], TRANSFER_AMOUNT, .big);
    return out;
}

pub fn block() host_common.Block {
    return .{
        .chain_id = 9_745,
        .number = BLOCK_NUMBER,
        .timestamp = TIMESTAMP,
        .gas_limit = 36_000_000,
        .coinbase = BENEFICIARY,
        .base_fee = BASE_FEE,
    };
}

pub const SPONSOR = chains.hosts.plasma.SponsorConfig{
    .paymaster = PAYMASTER,
    .policy = .{
        .gas_cap = 100_000,
        .window_seconds = 86_400,
        .max_calls_per_window = 10,
        .priority_fee_per_gas = PRIORITY_FEE,
    },
};

pub const GAS_TOKEN = chains.hosts.plasma.GasTokenConfig{
    .paymaster = PAYMASTER,
    .limits = .{ .max_rate_deviation_bps = 500, .max_quote_age_seconds = 300 },
};

pub const QUOTE = plasma.gas_token.Quote{
    .rate = GAS_TOKEN_RATE,
    .reference_rate = GAS_TOKEN_RATE,
    .issued_at = TIMESTAMP,
    .max_token_cost = GAS_TOKEN_MAX_COST,
};

/// Seed the sender (no XPL in the sponsored lane), the paymaster, the USDT0
/// token with the sender's balance and paymaster allowance, and `code` at `CONTRACT`.
pub fn seed(db: *Database, lane: Lane, code: []const u8) !void {
    try db.set_account(SENDER.bytes, .{
        .balance = if (lane == .sponsored_zero) 0 else INITIAL_XPL,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    try db.set_account(PAYMASTER.bytes, .{
        .balance = INITIAL_XPL,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    const token_hash = try db.set_code(&TOKEN_CODE);
    try db.set_account(USDT0.bytes, .{ .balance = 0, .nonce = 1, .code_hash = token_hash, .storage_root = @splat(0) });
    try db.set_storage(USDT0.bytes, word(SENDER), INITIAL_USDT0);
    try db.set_storage(USDT0.bytes, allowanceSlot(SENDER, PAYMASTER), INITIAL_USDT0);
    if (code.len > 0) {
        const hash = try db.set_code(code);
        try db.set_account(CONTRACT.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }
}

/// Post-transaction observables compared with 0 tolerance across profiles and engines.
pub const Digest = struct {
    success: bool,
    gas_used: u64,
    base_fee_paid: u256,
    priority_fee_paid: u256,
    sender_xpl: u256,
    paymaster_xpl: u256,
    beneficiary_xpl: u256,
    sender_usdt0: u256,
    recipient_usdt0: u256,
    paymaster_usdt0: u256,
    slot0: u256,
};

fn xplOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

/// Execute one transaction in `lane` on `host` and read back the `Digest`.
pub fn runOnce(host: anytype, db: *Database, lane: Lane, tx: host_common.Transaction) !Digest {
    const allocator = host.inner.allocator;
    var receipt: host_common.ExecutionReceipt = switch (lane) {
        .standard => try host.execute(tx),
        .sponsored_zero => (try host.executeSponsored(tx)).receipt,
        .gas_token => (try host.executeWithGasToken(tx, QUOTE)).receipt,
    };
    defer receipt.deinit(allocator);
    return .{
        .success = receipt.success,
        .gas_used = receipt.gas_used,
        .base_fee_paid = receipt.base_fee_paid,
        .priority_fee_paid = receipt.priority_fee_paid,
        .sender_xpl = try xplOf(db, SENDER),
        .paymaster_xpl = try xplOf(db, PAYMASTER),
        .beneficiary_xpl = try xplOf(db, BENEFICIARY),
        .sender_usdt0 = try db.get_storage(USDT0.bytes, word(SENDER)),
        .recipient_usdt0 = try db.get_storage(USDT0.bytes, word(RECIPIENT)),
        .paymaster_usdt0 = try db.get_storage(USDT0.bytes, word(PAYMASTER)),
        .slot0 = try db.get_storage(CONTRACT.bytes, 0),
    };
}
