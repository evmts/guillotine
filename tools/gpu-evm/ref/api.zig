//! C ABI between the CPU reference library (ref_lib.zig, compiled once in ReleaseFast) and its client
//! (ref.zig). The two are separate compilations, so everything that crosses has a fixed C layout.
//!
//! Memory: the library keeps no pointer of the caller after a call returns. What it hands out belongs to
//! the library and stays valid until the next call with the same handle.
//! Errors: null is success, anything else is the name of the error, a string that lives forever.

const std = @import("std");

/// 256-bit integer, least significant limb first.
pub const Word = [4]u64;

/// The word of an integer.
pub fn word(value: u256) Word {
    var out: Word = undefined;
    for (&out, 0..) |*limb, i| limb.* = @truncate(value >> @intCast(64 * i));
    return out;
}

/// The integer of a word.
pub fn int(value: Word) u256 {
    var out: u256 = 0;
    for (value, 0..) |limb, i| out |= @as(u256, limb) << @intCast(64 * i);
    return out;
}

/// The items behind a C pointer and a count.
pub fn slice(comptime T: type, ptr: ?[*]const T, len: usize) []const T {
    const items = ptr orelse return &.{};
    return items[0..len];
}

/// Values of types.Fork. The library has its own copy of these enums, so that a change of types.zig does not
/// compile the evm module again. ref.zig checks that they are equal.
pub const Fork = enum(u32) { cancun = 0, prague = 1, osaka = 2 };

/// Values of types.Kind.
pub const TransactionKind = enum(u8) { legacy = 0, access_list = 1, dynamic_fee = 2, blob = 3, set_code = 4 };

/// The values of types.Status that an executor reports.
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
    invalid = 63,
    unsupported_tx = 66,
};

pub const Bytes = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    pub fn from(bytes: []const u8) Bytes {
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }

    pub fn get(self: Bytes) []const u8 {
        return slice(u8, self.ptr, self.len);
    }
};

pub const Slot = extern struct { key: Word, value: Word };

pub const Account = extern struct {
    balance: Word,
    nonce: u64,
    code: Bytes,
    slots: ?[*]const Slot,
    slot_count: usize,
    address: [20]u8,
    reserved: [4]u8 = @splat(0),
};

pub const Access = extern struct {
    keys: ?[*]const Word,
    key_count: usize,
    address: [20]u8,
    reserved: [4]u8 = @splat(0),
};

/// `kind` has the values of `TransactionKind`. `creates` is 1 for a creation, `to` is then ignored.
pub const Transaction = extern struct {
    value: Word,
    max_fee: Word,
    priority_fee: Word,
    nonce: u64,
    gas_limit: u64,
    data: Bytes,
    accesses: ?[*]const Access,
    access_count: usize,
    from: [20]u8,
    to: [20]u8,
    kind: u32,
    creates: u32,
};

pub const Block = extern struct {
    prevrandao: Word,
    base_fee: Word,
    blob_base_fee: Word,
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    chain_id: u64,
    /// Hash of block `number - 1` first.
    hashes: ?[*]const [32]u8,
    hash_count: usize,
    coinbase: [20]u8,
    reserved: [4]u8 = @splat(0),
};

pub const Log = extern struct {
    topics: [4]Word,
    data: Bytes,
    address: [20]u8,
    topic_count: u32,
};

/// `status` has the values of `Status`. `has_created` is 1 when `created` is set.
pub const Receipt = extern struct {
    gas_used: u64,
    gas_refund: u64,
    output: Bytes,
    logs: ?[*]const Log,
    log_count: usize,
    status: u32,
    has_created: u32,
    created: [20]u8,
    reserved: [4]u8 = @splat(0),
};

/// Which executor runs a batch. Every kind returns the same receipts and the same state.
pub const Kind = enum(u32) {
    /// One thread, `tx_runner.executeTx`, interpreter tiers.
    serial = 0,
    /// Like `serial`, with native code for hot contracts.
    serial_jit = 1,
    /// Block-STM on several threads, interpreter tiers.
    parallel = 2,
    parallel_jit = 3,
    /// One Evm per thread. Every thread runs the transactions of its own senders in one overlay. Fails with
    /// NotIndependent, and leaves the state alone, when a thread needed what another one wrote.
    shards = 4,
    shards_jit = 5,
    /// The repository's small tracer interpreter with a transaction envelope of its own. One thread, no logs.
    minimal = 6,
    /// revm 30.2.0, an unrelated implementation in Rust (tools/gpu-evm/revm). One thread.
    revm = 7,
};

/// Return data of the receipts.
pub const flag_outputs: u32 = 1;
/// Logs of the receipts.
pub const flag_logs: u32 = 2;
/// Tell a revert that used all gas from a halt. Costs time that `Stats.ns` does not contain.
pub const flag_reasons: u32 = 4;

pub const Config = extern struct {
    threads: u32,
    flags: u32,
};

pub const Batch = extern struct {
    transactions: ?[*]const Transaction,
    count: usize,
    block: Block,
};

/// What a run cost. `ns` is wall time from the first transaction to the installed state, without the
/// conversion of the batch and of the receipts.
pub const Stats = extern struct {
    ns: u64 = 0,
    /// Part of `ns` that planned the parallel run.
    plan_ns: u64 = 0,
    /// Part of `ns` that installed the results of a parallel run, on one thread.
    install_ns: u64 = 0,
    gas: u64 = 0,
    threads: u64 = 0,
    /// Executions of a parallel run, repeats included.
    executions: u64 = 0,
    reexecutions: u64 = 0,
    /// Frames that ran as native code since the executor exists.
    native_frames: u64 = 0,
};

pub const Outcome = extern struct {
    receipts: ?[*]const Receipt = null,
    stats: Stats = .{},
};

pub const State = extern struct {
    accounts: ?[*]const Account = null,
    count: usize = 0,
};

pub const Failure = ?[*:0]const u8;

/// The functions of one executor.
pub const Engine = extern struct {
    create: *const fn (config: *const Config, out: *?*anyopaque) callconv(.c) Failure,
    destroy: *const fn (handle: *anyopaque) callconv(.c) void,
    load: *const fn (handle: *anyopaque, accounts: ?[*]const Account, count: usize) callconv(.c) Failure,
    execute: *const fn (handle: *anyopaque, batch: *const Batch, out: *Outcome) callconv(.c) Failure,
    dump: *const fn (handle: *anyopaque, out: *State) callconv(.c) Failure,
};

test "words keep the limbs in little-endian order" {
    const value: u256 = 0x0123456789abcdef_1111111111111111_2222222222222222_fedcba9876543210;
    const limbs = word(value);
    try std.testing.expectEqual(0xfedcba9876543210, limbs[0]);
    try std.testing.expectEqual(0x0123456789abcdef, limbs[3]);
    try std.testing.expectEqual(value, int(limbs));
}
