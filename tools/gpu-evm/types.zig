//! Host-level types shared by the GPU engine, the CPU references, the tests and the
//! benchmarks. Addresses and hashes are in wire order; numbers are native integers.
const std = @import("std");

pub const Address = [20]u8;
pub const Hash = [32]u8;

pub const Slot = struct { key: u256, value: u256 };

/// One account of the pre-state or post-state. Storage lists non-zero slots.
pub const Account = struct {
    address: Address,
    nonce: u64 = 0,
    balance: u256 = 0,
    code: []const u8 = &.{},
    storage: []const Slot = &.{},
};

pub const Access = struct { address: Address, keys: []const u256 = &.{} };

/// EIP-2718 transaction type. The engine refuses the types it cannot run.
pub const Kind = enum(u8) { legacy = 0, access_list = 1, dynamic_fee = 2, blob = 3, set_code = 4 };

/// EIP-7702 authorization. The engine uses `authority`, which the caller recovers like the sender of a
/// transaction. The CPU references read the signature and recover the signer themselves.
pub const Authorization = struct {
    chain_id: u256 = 0,
    /// Zero removes a delegation.
    address: Address,
    nonce: u64,
    /// Null when the signature is not valid: the entry is skipped, its gas is still paid.
    authority: ?Address,
    y_parity: u8 = 0,
    r: u256 = 0,
    s: u256 = 0,
};

/// A decoded transaction whose sender has already been recovered.
pub const Transaction = struct {
    kind: Kind = .legacy,
    from: Address,
    /// Null creates a contract.
    to: ?Address,
    nonce: u64 = 0,
    gas_limit: u64,
    /// Gas price for legacy and access-list transactions.
    max_fee: u256 = 0,
    /// Ignored for legacy and access-list transactions.
    priority_fee: u256 = 0,
    value: u256 = 0,
    data: []const u8 = &.{},
    access_list: []const Access = &.{},
    /// Blob transactions: fee cap per unit of blob gas and versioned hashes.
    max_blob_fee: u256 = 0,
    blob_hashes: []const Hash = &.{},
    /// Set-code transactions.
    authorizations: []const Authorization = &.{},
};

pub const Fork = enum(u32) { cancun = 0, prague = 1, osaka = 2 };

/// Block environment, constant for a batch.
pub const Block = struct {
    coinbase: Address = @splat(0),
    number: u64 = 1,
    timestamp: u64 = 1,
    gas_limit: u64 = 60_000_000,
    base_fee: u128 = 0,
    blob_base_fee: u128 = 1,
    prevrandao: u256 = 0,
    chain_id: u64 = 1,
    /// Hashes of the most recent blocks: hashes[0] belongs to block `number - 1`.
    hashes: []const Hash = &.{},
};

pub const Log = struct {
    address: Address,
    topics: []const u256,
    data: []const u8,
};

/// Outcome of one transaction. Engines that cannot report a specific halt reason
/// report `.halt`; compare with `Status.class`.
pub const Receipt = struct {
    status: Status,
    gas_used: u64 = 0,
    gas_refund: u64 = 0,
    output: []const u8 = &.{},
    logs: []const Log = &.{},
    created: ?Address = null,
};

pub const Class = enum { success, revert, halt, invalid, unsupported };

/// Values match GE_ST_* in shaders/abi.h.
pub const Status = enum(u32) {
    success = 1,
    revert = 2,
    out_of_gas = 3,
    stack_underflow = 4,
    stack_overflow = 5,
    invalid_jump = 6,
    invalid_opcode = 7,
    static_write = 8,
    returndata_oob = 9,
    create_collision = 10,
    code_too_large = 11,
    code_prefix = 12,
    initcode_too_large = 13,
    nonce_limit = 14,
    call_depth = 15,
    call_balance = 16,
    precompile = 17,
    /// An exceptional halt whose reason the engine does not expose.
    halt = 31,
    bad_nonce = 32,
    bad_balance = 33,
    bad_intrinsic = 34,
    bad_fee = 35,
    bad_tip = 36,
    bad_sender = 37,
    bad_gas_cap = 38,
    bad_block_gas = 39,
    bad_initcode = 40,
    bad_nonce_max = 41,
    bad_type = 42,
    bad_blob = 43,
    bad_auth = 44,
    /// A rejection whose reason the engine does not expose.
    invalid = 63,
    unsupported_precompile = 64,
    unsupported_opcode = 65,
    unsupported_tx = 66,
    unsupported_delegation = 67,
    _,

    pub fn class(self: Status) Class {
        const n = @backingInt(self);
        if (n == 1) return .success;
        if (n == 2) return .revert;
        if (n < 32) return .halt;
        if (n < 64) return .invalid;
        return .unsupported;
    }
};

test "status classes follow the ABI ranges" {
    try std.testing.expectEqual(Class.success, Status.success.class());
    try std.testing.expectEqual(Class.revert, Status.revert.class());
    try std.testing.expectEqual(Class.halt, Status.precompile.class());
    try std.testing.expectEqual(Class.invalid, Status.bad_type.class());
    try std.testing.expectEqual(Class.unsupported, Status.unsupported_tx.class());
    try std.testing.expectEqual(Class.unsupported, @as(Status, @fromBackingInt(@intCast(101))).class());
}
