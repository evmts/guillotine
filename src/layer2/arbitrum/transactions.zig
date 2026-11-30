//! Arbitrum Nitro typed transactions: type bytes and the per-type rules ArbOS applies.
//!
//! Reference: Nitro go-ethereum fork `core/types/arb_types.go` and
//! `arbos/util/util.go` (`DoesTxTypeAlias`, `TxTypeHasPosterCosts`).
//!
//! | Type | Byte | Origin | Sender aliased | Poster fee | Nonce checked |
//! |------|------|--------|----------------|------------|---------------|
//! | deposit          | 0x64 | L1 inbox | no  | no | no  |
//! | unsigned         | 0x65 | L1 inbox | yes | no | yes |
//! | contract         | 0x66 | L1 inbox | yes | no | no  |
//! | retry            | 0x68 | ArbOS    | yes | no | no  |
//! | submit_retryable | 0x69 | L1 inbox | no  | no | no  |
//! | internal         | 0x6a | ArbOS    | no  | no | no  |

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const chain_config = @import("chain_config.zig");

pub const TxTypeError = error{
    /// The envelope is empty.
    MissingEnvelope,
    /// The first envelope byte is not an Arbitrum transaction type.
    NotArbitrumTxType,
};

/// Arbitrum-specific EIP-2718 transaction types.
pub const ArbTxType = enum(u8) {
    deposit = 0x64,
    unsigned = 0x65,
    contract = 0x66,
    retry = 0x68,
    submit_retryable = 0x69,
    internal = 0x6a,

    pub const ALL = [_]ArbTxType{ .deposit, .unsigned, .contract, .retry, .submit_retryable, .internal };

    /// Decode the type from the first byte of an EIP-2718 envelope.
    pub fn decode(envelope: []const u8) TxTypeError!ArbTxType {
        if (envelope.len == 0) return error.MissingEnvelope;
        return fromByte(envelope[0]) orelse error.NotArbitrumTxType;
    }

    pub fn fromByte(byte: u8) ?ArbTxType {
        return switch (byte) {
            0x64 => .deposit,
            0x65 => .unsigned,
            0x66 => .contract,
            0x68 => .retry,
            0x69 => .submit_retryable,
            0x6a => .internal,
            else => null,
        };
    }

    pub fn toByte(self: ArbTxType) u8 {
        return @backingInt(self);
    }

    /// Nitro `DoesTxTypeAlias`: the sender of these types is an aliased L1 address, so
    /// `ArbSys.wasMyCallersAddressAliased` is true for a top-level call.
    pub fn aliasesSender(self: ArbTxType) bool {
        return switch (self) {
            .unsigned, .contract, .retry => true,
            .deposit, .submit_retryable, .internal => false,
        };
    }

    /// No Arbitrum-specific type pays the L1 poster fee: none of them is posted in a
    /// sequencer batch (Nitro `TxTypeHasPosterCosts`; a deposit never reaches gas charging).
    pub fn paysPosterFee(self: ArbTxType) bool {
        _ = self;
        return false;
    }

    /// Only an unsigned transaction carries a nonce that is checked against the sender.
    pub fn checksNonce(self: ArbTxType) bool {
        return self == .unsigned;
    }

    /// Types that run an EVM message call. A deposit only mints, a retryable submission
    /// only creates a ticket (its auto-redeem is a separate `retry` transaction).
    pub fn runsEvm(self: ArbTxType) bool {
        return switch (self) {
            .unsigned, .contract, .retry, .internal => true,
            .deposit, .submit_retryable => false,
        };
    }
};

/// The L2 sender of an L1-to-L2 message from `l1_sender`. The inbox aliases the address
/// of an L1 contract; an externally owned L1 sender keeps its address.
pub fn l2Sender(l1_sender: Address, l1_sender_is_contract: bool) Address {
    if (l1_sender_is_contract) return chain_config.applyL1ToL2Alias(l1_sender);
    return l1_sender;
}

/// Nitro `RetryableSubmissionFee`: `(1400 + 6 * calldata_len) * l1_base_fee`.
pub fn retryableSubmissionFee(calldata_len: usize, l1_base_fee: u256) error{Overflow}!u256 {
    const units = try std.math.add(u256, 1400, try std.math.mul(u256, 6, calldata_len));
    return std.math.mul(u256, units, l1_base_fee);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "ArbTxType decodes every Arbitrum type byte and rejects the rest" {
    for (ArbTxType.ALL) |tx_type| {
        try testing.expectEqual(tx_type, try ArbTxType.decode(&.{ tx_type.toByte(), 0xc0 }));
    }
    try testing.expectEqual(@as(u8, 0x64), ArbTxType.deposit.toByte());
    try testing.expectEqual(@as(u8, 0x6a), ArbTxType.internal.toByte());
    try testing.expectError(error.MissingEnvelope, ArbTxType.decode(&.{}));
    // 0x67 is unassigned; 0x02 is EIP-1559; 0x7e is the OP Stack deposit type.
    for ([_]u8{ 0x02, 0x63, 0x67, 0x6b, 0x7e }) |byte| {
        try testing.expectError(error.NotArbitrumTxType, ArbTxType.decode(&.{byte}));
    }
}

test "ArbTxType rules: aliasing, poster fee, nonce and EVM execution" {
    try testing.expect(ArbTxType.unsigned.aliasesSender());
    try testing.expect(ArbTxType.contract.aliasesSender());
    try testing.expect(ArbTxType.retry.aliasesSender());
    try testing.expect(!ArbTxType.deposit.aliasesSender());
    try testing.expect(!ArbTxType.submit_retryable.aliasesSender());
    try testing.expect(!ArbTxType.internal.aliasesSender());
    for (ArbTxType.ALL) |tx_type| {
        try testing.expect(!tx_type.paysPosterFee());
        try testing.expectEqual(tx_type == .unsigned, tx_type.checksNonce());
    }
    try testing.expect(!ArbTxType.deposit.runsEvm());
    try testing.expect(!ArbTxType.submit_retryable.runsEvm());
    try testing.expect(ArbTxType.retry.runsEvm());
}

test "l2Sender aliases L1 contracts only; retryable submission fee formula" {
    const l1 = Address.fromU256(0x72Ce9c846789fdB6fC1f34aC4AD25Dd9ef7031ef);
    try testing.expect(l2Sender(l1, false).equals(l1));
    try testing.expectEqual(
        @as(u256, 0x83df9c846789fdb6fc1f34ac4ad25dd9ef704300),
        l2Sender(l1, true).toU256(),
    );
    try testing.expectEqual(@as(u256, 1400 * 7), try retryableSubmissionFee(0, 7));
    try testing.expectEqual(@as(u256, (1400 + 600) * 30_000_000_000), try retryableSubmissionFee(100, 30_000_000_000));
    try testing.expectError(error.Overflow, retryableSubmissionFee(1, std.math.maxInt(u256)));
}
