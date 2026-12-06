//! Execution outcome of a BSC native precompile with geth's three exit classes.
//!
//! `bnb-chain/bsc` `core/vm/evm.go` treats a precompile error in two ways:
//! `ErrExecutionReverted` keeps the gas left after `RequiredGas` (`revert`), and
//! every other error burns all gas of the call (`halt`).

const std = @import("std");
const precompiles = @import("precompiles");

pub const PrecompileError = precompiles.PrecompileError;
pub const PrecompileResult = precompiles.PrecompileResult;

/// Exit class of a precompile call.
pub const Status = enum { success, revert, halt };

/// Result of one precompile call. `output` is caller-owned and empty unless `status == .success`.
pub const Outcome = struct {
    status: Status,
    gas_used: u64,
    output: []u8 = &.{},

    /// Successful call returning `output` for `gas_used`.
    pub fn ok(gas_used: u64, output: []u8) Outcome {
        return .{ .status = .success, .gas_used = gas_used, .output = output };
    }

    /// `ErrExecutionReverted`: the call fails and keeps the gas above `gas_used`.
    pub fn reverted(gas_used: u64) Outcome {
        return .{ .status = .revert, .gas_used = gas_used };
    }

    /// Any other error: the call fails and burns all of `gas_limit`.
    pub fn halted(gas_limit: u64) Outcome {
        return .{ .status = .halt, .gas_used = gas_limit };
    }
};

/// Collapse an `Outcome` into the stateless precompile ABI, where every failure burns all gas.
/// `BscHost` routes the two precompiles that can revert through a dispatcher that keeps the
/// distinction; this adapter backs the always-warm comptime precompile table.
pub fn toRaw(outcome: Outcome) PrecompileError!PrecompileResult {
    return switch (outcome.status) {
        .success => .{ .output = outcome.output, .gas_used = outcome.gas_used },
        .revert, .halt => error.InvalidInput,
    };
}

const testing = std.testing;

test "Outcome constructors and raw adapter" {
    const ok = Outcome.ok(7, &.{});
    try testing.expectEqual(Status.success, ok.status);
    try testing.expectEqual(@as(u64, 7), (try toRaw(ok)).gas_used);
    try testing.expectEqual(Status.revert, Outcome.reverted(9).status);
    try testing.expectEqual(@as(u64, 100), Outcome.halted(100).gas_used);
    try testing.expectError(error.InvalidInput, toRaw(Outcome.reverted(9)));
    try testing.expectError(error.InvalidInput, toRaw(Outcome.halted(9)));
}
