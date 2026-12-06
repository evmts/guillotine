//! Tempo transaction (type `0x76`): batched calls, 2D nonces, validity windows,
//! fee token selection and fee sponsorship.
//!
//! Mirrors `tempoxyz/tempo` `crates/primitives/src/transaction/tempo_transaction.rs`
//! (fields, signing hashes, `validate`) and `crates/evm/src/handler.rs` (intrinsic
//! gas, time window) at T0. Not modeled: `tempo_authorization_list`,
//! `key_authorization` and keychain signatures; the typed `TempoTx` cannot express
//! them, and both lists hash as empty.

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");
const rlp = @import("rlp_hash.zig");
const signature = @import("signature.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
pub const TempoSpecId = hardforks.TempoSpecId;
pub const Signature = signature.Signature;

pub const TEMPO_TX_TYPE: u8 = 0x76;
pub const FEE_PAYER_SIGNATURE_MAGIC_BYTE: u8 = 0x78;
/// 2D nonce keys whose most significant byte is `0x5b` are reserved for subblocks.
pub const SUBBLOCK_NONCE_KEY_PREFIX: u8 = 0x5b;

pub const TX_BASE_GAS: u64 = 21_000;
pub const COLD_ACCOUNT_ACCESS_GAS: u64 = 2_600;
pub const CREATE_GAS: u64 = 32_000;
pub const INITCODE_WORD_GAS: u64 = 2;
pub const TOKEN_GAS: u64 = 4;
pub const FLOOR_TOKEN_GAS: u64 = 10;
pub const ACCESS_LIST_ADDRESS_GAS: u64 = 2_400;
pub const ACCESS_LIST_STORAGE_KEY_GAS: u64 = 1_900;
pub const NEW_ACCOUNT_GAS: u64 = 25_000;

/// One call of a batch. `to == null` is a contract creation.
pub const Call = struct {
    to: ?Address,
    /// Must be zero: Tempo has no native value.
    value: u256 = 0,
    input: []const u8 = &.{},
};

pub const AccessListEntry = struct {
    address: Address,
    storage_keys: []const u256 = &.{},
};

/// A type `0x76` transaction.
pub const TempoTx = struct {
    chain_id: u64,
    max_priority_fee_per_gas: u128 = 0,
    max_fee_per_gas: u128,
    gas_limit: u64,
    calls: []const Call,
    access_list: []const AccessListEntry = &.{},
    /// `0` uses the account's protocol nonce; any other key is an independent sequence.
    nonce_key: u256 = 0,
    nonce: u64 = 0,
    /// Exclusive upper bound on the block timestamp, in seconds.
    valid_before: ?u64 = null,
    /// Inclusive lower bound on the block timestamp, in seconds.
    valid_after: ?u64 = null,
    /// TIP-20 token that pays the fee; null resolves through the fee manager.
    fee_token: ?Address = null,
    /// A sponsor's secp256k1 signature over `feePayerHash`; null means the sender pays.
    fee_payer_signature: ?signature.Secp256k1 = null,
    signature: Signature,

    pub fn isCreate(self: TempoTx) bool {
        return self.calls.len > 0 and self.calls[0].to == null;
    }
};

pub const ValidationError = error{
    ChainIdMismatch,
    NoCalls,
    CreateNotFirstCall,
    ValueTransferNotAllowed,
    InvalidValidityWindow,
    TxNotYetValid,
    TxExpired,
    SubblockNonceKey,
    PriorityFeeGreaterThanMaxFee,
};

/// Stateless checks: `TempoTransaction::validate` plus the handler's value, nonce-key
/// and time-window rules. `timestamp` is the block timestamp in seconds.
pub fn validate(tx: TempoTx, chain_id: u64, timestamp: u64) ValidationError!void {
    if (tx.chain_id != chain_id) return error.ChainIdMismatch;
    if (tx.nonce_key >> 248 == SUBBLOCK_NONCE_KEY_PREFIX) return error.SubblockNonceKey;
    if (tx.calls.len == 0) return error.NoCalls;
    for (tx.calls, 0..) |call, idx| {
        if (idx > 0 and call.to == null) return error.CreateNotFirstCall;
        if (call.value != 0) return error.ValueTransferNotAllowed;
    }
    if (tx.valid_before) |before| {
        if (tx.valid_after) |after| {
            if (before <= after) return error.InvalidValidityWindow;
        }
        if (timestamp >= before) return error.TxExpired;
    }
    if (tx.valid_after) |after| {
        if (timestamp < after) return error.TxNotYetValid;
    }
    if (tx.max_priority_fee_per_gas > tx.max_fee_per_gas) return error.PriorityFeeGreaterThanMaxFee;
}

/// `is_payment_v1` (before T5): every call targets a TIP-20 address. Payment
/// transactions may use the whole block; others share the general gas lane.
pub fn isPayment(tx: TempoTx) bool {
    for (tx.calls) |call| {
        const to = call.to orelse return false;
        if (!system_contracts.isTip20(to)) return false;
    }
    return tx.calls.len > 0;
}

/// Same rule for a standard (legacy, EIP-2930, EIP-1559, EIP-7702) transaction.
pub fn isPaymentTarget(to: ?Address) bool {
    return if (to) |target| system_contracts.isTip20(target) else false;
}

pub fn calldataTokens(data: []const u8) u64 {
    var tokens: u64 = 0;
    for (data) |byte| tokens += if (byte == 0) 1 else 4;
    return tokens;
}

pub const IntrinsicGas = struct {
    gas: u64,
    /// EIP-7623 calldata floor.
    floor: u64,
};

/// Intrinsic gas of a `0x76` transaction at T0..T1A. `sender_is_new` is true when the
/// sender account is absent or has protocol nonce 0; it only matters for a
/// 2D-nonce CREATE, which then pays the new-account cost.
pub fn intrinsicGas(tx: TempoTx, spec: TempoSpecId, sender_is_new: bool) IntrinsicGas {
    var gas: u64 = TX_BASE_GAS +| signature.verificationSurcharge(tx.signature);
    gas +|= COLD_ACCOUNT_ACCESS_GAS *| (@as(u64, tx.calls.len) -| 1);
    var tokens: u64 = 0;
    for (tx.calls) |call| {
        tokens +|= calldataTokens(call.input);
        if (call.to == null) {
            const words = (@as(u64, call.input.len) + 31) / 32;
            gas +|= CREATE_GAS +| words *| INITCODE_WORD_GAS;
        }
    }
    gas +|= tokens *| TOKEN_GAS;
    for (tx.access_list) |entry| {
        gas +|= ACCESS_LIST_ADDRESS_GAS;
        gas +|= ACCESS_LIST_STORAGE_KEY_GAS *| @as(u64, entry.storage_keys.len);
    }
    if (tx.nonce_key != 0) {
        gas +|= if (tx.nonce == 0) spec.gasNewNonceKey() else spec.gasExistingNonceKey();
        if (tx.isCreate() and sender_is_new) gas +|= NEW_ACCOUNT_GAS;
    }
    return .{ .gas = gas, .floor = TX_BASE_GAS +| tokens *| FLOOR_TOKEN_GAS };
}

fn optionalLen(value: ?u64) usize {
    return rlp.uintLen(value orelse 0);
}

fn callLen(call: Call) usize {
    const to_len = if (call.to == null) rlp.EMPTY_LEN else rlp.ADDRESS_LEN;
    return rlp.listLen(to_len + rlp.uintLen(call.value) + rlp.bytesLen(call.input));
}

fn accessEntryPayloadLen(entry: AccessListEntry) usize {
    return rlp.ADDRESS_LEN + rlp.listLen(entry.storage_keys.len * 33);
}

fn callsPayloadLen(tx: TempoTx) usize {
    var len: usize = 0;
    for (tx.calls) |call| len += callLen(call);
    return len;
}

fn accessListPayloadLen(tx: TempoTx) usize {
    var len: usize = 0;
    for (tx.access_list) |entry| len += rlp.listLen(accessEntryPayloadLen(entry));
    return len;
}

/// Payload size of fields 1..10 (`chain_id` through `valid_after`).
fn commonPayloadLen(tx: TempoTx) usize {
    return rlp.uintLen(tx.chain_id) + rlp.uintLen(tx.max_priority_fee_per_gas) +
        rlp.uintLen(tx.max_fee_per_gas) + rlp.uintLen(tx.gas_limit) +
        rlp.listLen(callsPayloadLen(tx)) + rlp.listLen(accessListPayloadLen(tx)) +
        rlp.uintLen(tx.nonce_key) + rlp.uintLen(tx.nonce) +
        optionalLen(tx.valid_before) + optionalLen(tx.valid_after);
}

fn writeCommon(w: *rlp.Writer, tx: TempoTx) void {
    w.uint(tx.chain_id);
    w.uint(tx.max_priority_fee_per_gas);
    w.uint(tx.max_fee_per_gas);
    w.uint(tx.gas_limit);
    w.listHeader(callsPayloadLen(tx));
    for (tx.calls) |call| {
        const to_len = if (call.to == null) rlp.EMPTY_LEN else rlp.ADDRESS_LEN;
        w.listHeader(to_len + rlp.uintLen(call.value) + rlp.bytesLen(call.input));
        if (call.to) |to| w.address(to) else w.empty();
        w.uint(call.value);
        w.bytes(call.input);
    }
    w.listHeader(accessListPayloadLen(tx));
    for (tx.access_list) |entry| {
        w.listHeader(accessEntryPayloadLen(entry));
        w.address(entry.address);
        w.listHeader(entry.storage_keys.len * 33);
        for (entry.storage_keys) |key| {
            var buf: [32]u8 = undefined;
            std.mem.writeInt(u256, &buf, key, .big);
            w.raw(&[_]u8{0xa0});
            w.raw(&buf);
        }
    }
    w.uint(tx.nonce_key);
    w.uint(tx.nonce);
    w.uint(tx.valid_before orelse 0);
    w.uint(tx.valid_after orelse 0);
}

/// `signature_hash`: what the sender signs. With a sponsor the fee token is left
/// out (the sponsor chooses it) and the sponsor slot holds the placeholder `0x00`.
pub fn signingHash(tx: TempoTx) [32]u8 {
    const sponsored = tx.fee_payer_signature != null;
    const fee_token_len: usize = if (sponsored or tx.fee_token == null) rlp.EMPTY_LEN else rlp.ADDRESS_LEN;
    // fee payer placeholder (1) + empty authorization list (1); no key authorization.
    const payload = commonPayloadLen(tx) + fee_token_len + 2;
    var w = rlp.Writer{};
    w.raw(&[_]u8{TEMPO_TX_TYPE});
    w.listHeader(payload);
    writeCommon(&w, tx);
    if (sponsored or tx.fee_token == null) w.empty() else w.address(tx.fee_token.?);
    w.raw(&[_]u8{if (sponsored) 0x00 else 0x80});
    w.listHeader(0);
    return w.finish();
}

/// `fee_payer_signature_hash`: what the sponsor signs. It commits to the fee token
/// and to `sender` in place of the sponsor signature.
pub fn feePayerHash(tx: TempoTx, sender: Address) [32]u8 {
    const fee_token_len: usize = if (tx.fee_token == null) rlp.EMPTY_LEN else rlp.ADDRESS_LEN;
    const payload = commonPayloadLen(tx) + fee_token_len + rlp.ADDRESS_LEN + 1;
    var w = rlp.Writer{};
    w.raw(&[_]u8{FEE_PAYER_SIGNATURE_MAGIC_BYTE});
    w.listHeader(payload);
    writeCommon(&w, tx);
    if (tx.fee_token) |token| w.address(token) else w.empty();
    w.address(sender);
    w.listHeader(0);
    return w.finish();
}

pub const Signers = struct {
    sender: Address,
    fee_payer: Address,
};

pub const SignerError = signature.Error || error{InvalidFeePayerSignature};

/// Verify the sender signature and, when present, the sponsor signature.
pub fn recoverSigners(tx: TempoTx) SignerError!Signers {
    const sender = try signature.recover(tx.signature, signingHash(tx));
    const sponsor_sig = tx.fee_payer_signature orelse return .{ .sender = sender, .fee_payer = sender };
    const fee_payer = signature.recoverSecp256k1(sponsor_sig, feePayerHash(tx, sender)) catch
        return error.InvalidFeePayerSignature;
    return .{ .sender = sender, .fee_payer = fee_payer };
}

test {
    _ = @import("tx_test.zig");
}
