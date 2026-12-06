//! Arguments shared by every precompile method.
//!
//! Mirrors the `PrecompileFunc` signature `(byte_string_view input, Address const &sender,
//! uint256_be_t const &msg_value)` of `category/execution/monad/staking/staking_contract.hpp`
//! plus the `Traits` revision and the output allocator.

const std = @import("std");
const keys = @import("keys.zig");
const constants = @import("constants.zig");
const abi = @import("abi.zig");

pub const State = keys.State;
pub const Address = keys.Address;
pub const MonadRevision = constants.MonadRevision;

pub const Call = struct {
    allocator: std.mem.Allocator,
    state: State,
    rev: MonadRevision,
    /// Calldata after the 4-byte selector.
    input: []const u8,
    sender: Address,
    value: u256,

    pub fn reader(self: Call) abi.Reader {
        return .{ .data = self.input };
    }

    /// `function_not_payable(msg_value)`.
    pub fn notPayable(self: Call) error{StakingValueNonZero}!void {
        if (self.value != 0) return error.StakingValueNonZero;
    }

    /// `byte_string{abi_encode_bool(true)}`.
    pub fn ok(self: Call) std.mem.Allocator.Error![]u8 {
        return abi.encodeWord(self.allocator, abi.uintWord(1));
    }
};
