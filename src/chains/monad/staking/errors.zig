//! Revert reasons of the Monad staking precompile.
//!
//! Mirrors three upstream status-code domains whose `message()` becomes the revert data
//! (`check_call_monad_precompile` in `category/execution/monad/monad_precompiles.cpp`):
//! - `StakingError` (`category/execution/monad/staking/util/staking_error.{hpp,cpp}`)
//! - `AbiDecodeError` (`category/execution/ethereum/core/contract/abi_decode_error.{hpp,cpp}`)
//! - `MathError` (`category/core/checked_math.{hpp,cpp}`)
//!
//! Internally every revert travels as a member of the `Revert` error set; `fromError`
//! maps it back to a `StakingError`. Any other Zig error is a host failure and propagates.

const std = @import("std");

/// Every upstream revert reason, in upstream enum order per domain.
pub const StakingError = enum {
    internal_error,
    method_not_supported,
    invalid_input,
    validator_exists,
    unknown_validator,
    unknown_delegator,
    withdrawal_id_exists,
    unknown_withdrawal_id,
    withdrawal_not_ready,
    insufficient_stake,
    invalid_secp_pubkey,
    invalid_bls_pubkey,
    invalid_secp_signature,
    invalid_bls_signature,
    secp_signature_verification_failed,
    bls_signature_verification_failed,
    not_in_validator_set,
    solvency_error,
    snapshot_in_boundary,
    invalid_epoch_change,
    requires_auth_address,
    commission_too_high,
    value_non_zero,
    delegation_too_small,
    external_reward_too_small,
    external_reward_too_large,
    /// `AbiDecodeError::InputTooShort`.
    abi_input_too_short,
    /// `AbiDecodeError::LengthMismatch`.
    abi_length_mismatch,
    /// `MathError::Overflow`.
    math_overflow,
    /// `MathError::Underflow`.
    math_underflow,
    /// `MathError::DivisionByZero`.
    math_division_by_zero,

    /// Upstream `message()` string, returned byte-for-byte as revert data.
    pub fn message(self: StakingError) []const u8 {
        return switch (self) {
            .internal_error => "internal error",
            .method_not_supported => "method not supported",
            .invalid_input => "invalid input",
            .validator_exists => "validator exists",
            .unknown_validator => "unknown validator",
            .unknown_delegator => "unknown delegator",
            .withdrawal_id_exists => "withdrawal id exists",
            .unknown_withdrawal_id => "unknown withdrawal id",
            .withdrawal_not_ready => "withdrawal not ready",
            .insufficient_stake => "insufficient stake",
            .invalid_secp_pubkey => "invalid secp pubkey",
            .invalid_bls_pubkey => "invalid bls pubkey",
            .invalid_secp_signature => "invalid secp signature",
            .invalid_bls_signature => "invalid bls signature",
            .secp_signature_verification_failed => "secp signature verification failed",
            .bls_signature_verification_failed => "bls signature verification failed",
            .not_in_validator_set => "not in validator set",
            .solvency_error => "solvency error",
            .snapshot_in_boundary => "called snapshot while in boundary",
            .invalid_epoch_change => "invalid epoch change",
            .requires_auth_address => "requires auth address",
            .commission_too_high => "commission too high",
            .value_non_zero => "value is nonzero",
            .delegation_too_small => "delegation is too small",
            .external_reward_too_small => "external reward too small",
            .external_reward_too_large => "external reward too large",
            .abi_input_too_short => "input too short",
            .abi_length_mismatch => "length mismatch",
            .math_overflow => "overflow",
            .math_underflow => "underflow",
            .math_division_by_zero => "division by zero",
        };
    }

    pub fn toError(self: StakingError) Revert {
        return switch (self) {
            .internal_error => error.StakingInternalError,
            .method_not_supported => error.StakingMethodNotSupported,
            .invalid_input => error.StakingInvalidInput,
            .validator_exists => error.StakingValidatorExists,
            .unknown_validator => error.StakingUnknownValidator,
            .unknown_delegator => error.StakingUnknownDelegator,
            .withdrawal_id_exists => error.StakingWithdrawalIdExists,
            .unknown_withdrawal_id => error.StakingUnknownWithdrawalId,
            .withdrawal_not_ready => error.StakingWithdrawalNotReady,
            .insufficient_stake => error.StakingInsufficientStake,
            .invalid_secp_pubkey => error.StakingInvalidSecpPubkey,
            .invalid_bls_pubkey => error.StakingInvalidBlsPubkey,
            .invalid_secp_signature => error.StakingInvalidSecpSignature,
            .invalid_bls_signature => error.StakingInvalidBlsSignature,
            .secp_signature_verification_failed => error.StakingSecpSignatureVerificationFailed,
            .bls_signature_verification_failed => error.StakingBlsSignatureVerificationFailed,
            .not_in_validator_set => error.StakingNotInValidatorSet,
            .solvency_error => error.StakingSolvencyError,
            .snapshot_in_boundary => error.StakingSnapshotInBoundary,
            .invalid_epoch_change => error.StakingInvalidEpochChange,
            .requires_auth_address => error.StakingRequiresAuthAddress,
            .commission_too_high => error.StakingCommissionTooHigh,
            .value_non_zero => error.StakingValueNonZero,
            .delegation_too_small => error.StakingDelegationTooSmall,
            .external_reward_too_small => error.StakingExternalRewardTooSmall,
            .external_reward_too_large => error.StakingExternalRewardTooLarge,
            .abi_input_too_short => error.AbiInputTooShort,
            .abi_length_mismatch => error.AbiLengthMismatch,
            .math_overflow => error.MathOverflow,
            .math_underflow => error.MathUnderflow,
            .math_division_by_zero => error.MathDivisionByZero,
        };
    }
};

/// Revert reasons as Zig errors. Prefixed so a host error cannot alias one.
pub const Revert = error{
    StakingInternalError,
    StakingMethodNotSupported,
    StakingInvalidInput,
    StakingValidatorExists,
    StakingUnknownValidator,
    StakingUnknownDelegator,
    StakingWithdrawalIdExists,
    StakingUnknownWithdrawalId,
    StakingWithdrawalNotReady,
    StakingInsufficientStake,
    StakingInvalidSecpPubkey,
    StakingInvalidBlsPubkey,
    StakingInvalidSecpSignature,
    StakingInvalidBlsSignature,
    StakingSecpSignatureVerificationFailed,
    StakingBlsSignatureVerificationFailed,
    StakingNotInValidatorSet,
    StakingSolvencyError,
    StakingSnapshotInBoundary,
    StakingInvalidEpochChange,
    StakingRequiresAuthAddress,
    StakingCommissionTooHigh,
    StakingValueNonZero,
    StakingDelegationTooSmall,
    StakingExternalRewardTooSmall,
    StakingExternalRewardTooLarge,
    AbiInputTooShort,
    AbiLengthMismatch,
    MathOverflow,
    MathUnderflow,
    MathDivisionByZero,
};

/// Upstream `MONAD_ASSERT_THROW` / `MONAD_ASSERT` failures ("staking compound logic
/// error", "withdrawal insolvent", "invalid list entry", empty `StorageArray::pop`).
/// Upstream throws out of block execution; this is never a revert.
pub const Invariant = error{StakingInvariantViolated};

/// Maps a `Revert` member back to its `StakingError`; `null` for every other error.
pub fn fromError(err: anyerror) ?StakingError {
    inline for (comptime std.enums.values(StakingError)) |tag| {
        if (err == comptime tag.toError()) return tag;
    }
    return null;
}

const testing = std.testing;

test "Monad staking: error messages and Revert mapping are bijective" {
    try testing.expectEqualStrings("value is nonzero", StakingError.value_non_zero.message());
    try testing.expectEqualStrings("called snapshot while in boundary", StakingError.snapshot_in_boundary.message());
    try testing.expectEqualStrings("input too short", StakingError.abi_input_too_short.message());
    try testing.expectEqualStrings("division by zero", StakingError.math_division_by_zero.message());
    const tags = comptime std.enums.values(StakingError);
    for (tags) |tag| {
        try testing.expectEqual(@as(?StakingError, tag), fromError(tag.toError()));
    }
    try testing.expectEqual(@as(?StakingError, null), fromError(error.OutOfMemory));
    try testing.expectEqual(@as(?StakingError, null), fromError(error.StakingInvariantViolated));
    try testing.expectEqual(error.StakingValueNonZero, StakingError.value_non_zero.toError());
    try testing.expectEqual(error.MathUnderflow, StakingError.math_underflow.toError());
}
