//! Monad system sender, staking system calls and their calldata.
//!
//! Source: `category-labs/monad` `category/execution/monad/system_sender.hpp`,
//! `category/execution/monad/staking/util/constants.hpp` (`selector`) and
//! `category/execution/monad/validate_system_transaction.cpp`.
//!
//! Consensus places system transactions at the start of a block. Each one is a
//! legacy transaction from `SYSTEM_SENDER` to the staking contract with a gas
//! limit of zero and a gas price of zero; execution runs it without the EVM.

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

/// Sender of every system transaction.
pub const SYSTEM_SENDER: Address = .{ .bytes = .{
    0x6f, 0x49, 0xa8, 0xF6, 0x21, 0x35, 0x3f, 0x12, 0x37, 0x8d,
    0x00, 0x46, 0xE7, 0xd7, 0xe4, 0xb9, 0xB2, 0x49, 0xDC, 0x9e,
} };
/// Staking contract (`staking::STAKING_CA`).
pub const STAKING_ADDRESS: Address = Address.fromU256(0x1000);

/// `syscallReward(address)`.
pub const SELECTOR_REWARD: [4]u8 = .{ 0x79, 0x1b, 0xdc, 0xf3 };
/// `syscallSnapshot()`.
pub const SELECTOR_SNAPSHOT: [4]u8 = .{ 0x15, 0x7e, 0xeb, 0x21 };
/// `syscallOnEpochChange(uint64)`.
pub const SELECTOR_ON_EPOCH_CHANGE: [4]u8 = .{ 0x1d, 0x4e, 0x9f, 0x02 };

/// Largest block reward a `syscallReward` may mint (`limits::maximum_block_reward`, 25 MON).
pub const MAXIMUM_BLOCK_REWARD: u256 = 25 * 1_000_000_000_000_000_000;

/// Why consensus rejects a system transaction (`SystemTransactionError`).
pub const SystemTransactionError = error{
    SystemTxnBeforeFork,
    BadSender,
    TypeNotLegacy,
    MissingTo,
    InvalidSystemContract,
    GasNonZero,
    NonEmptyAuthorizationList,
};

/// Fields of a system transaction that static validation reads.
pub const SystemTransaction = struct {
    sender: Address,
    to: ?Address,
    is_legacy: bool = true,
    gas_limit: u64 = 0,
    max_fee_per_gas: u256 = 0,
    max_priority_fee_per_gas: u256 = 0,
    authorization_count: usize = 0,
};

/// `static_validate_system_transaction`, in upstream check order.
pub fn validate(staking_active: bool, tx: SystemTransaction) SystemTransactionError!void {
    if (!staking_active) return error.SystemTxnBeforeFork;
    if (!tx.sender.equals(SYSTEM_SENDER)) return error.BadSender;
    if (!tx.is_legacy) return error.TypeNotLegacy;
    const to = tx.to orelse return error.MissingTo;
    if (!to.equals(STAKING_ADDRESS)) return error.InvalidSystemContract;
    if (tx.gas_limit != 0) return error.GasNonZero;
    if (tx.max_fee_per_gas != 0) return error.GasNonZero;
    if (tx.max_priority_fee_per_gas != 0) return error.GasNonZero;
    if (tx.authorization_count != 0) return error.NonEmptyAuthorizationList;
}

/// Calldata of `syscallReward(block_author)`.
pub fn encodeReward(block_author: Address) [36]u8 {
    var out: [36]u8 = @splat(0);
    out[0..4].* = SELECTOR_REWARD;
    out[16..36].* = block_author.bytes;
    return out;
}

/// Calldata of `syscallSnapshot()`.
pub fn encodeSnapshot() [4]u8 {
    return SELECTOR_SNAPSHOT;
}

/// Calldata of `syscallOnEpochChange(next_epoch)`.
pub fn encodeOnEpochChange(next_epoch: u64) [36]u8 {
    var out: [36]u8 = @splat(0);
    out[0..4].* = SELECTOR_ON_EPOCH_CHANGE;
    std.mem.writeInt(u64, out[28..36], next_epoch, .big);
    return out;
}

const testing = std.testing;

fn selectorOf(comptime signature: []const u8) [4]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(signature, &hash, .{});
    return hash[0..4].*;
}

test "Monad system: selectors are the keccak of their signatures" {
    try testing.expectEqual(selectorOf("syscallReward(address)"), SELECTOR_REWARD);
    try testing.expectEqual(selectorOf("syscallSnapshot()"), SELECTOR_SNAPSHOT);
    try testing.expectEqual(selectorOf("syscallOnEpochChange(uint64)"), SELECTOR_ON_EPOCH_CHANGE);
    try testing.expectEqualStrings(
        "6f49a8f621353f12378d0046e7d7e4b9b249dc9e",
        &std.fmt.bytesToHex(SYSTEM_SENDER.bytes, .lower),
    );
}

test "Monad system: calldata encoders pad arguments to one ABI word" {
    const author = Address.fromU256(0xB10C);
    const reward = encodeReward(author);
    try testing.expectEqualSlices(u8, &SELECTOR_REWARD, reward[0..4]);
    try testing.expectEqualSlices(u8, &@as([12]u8, @splat(0)), reward[4..16]);
    try testing.expectEqualSlices(u8, &author.bytes, reward[16..36]);

    const epoch = encodeOnEpochChange(0x0102030405060708);
    try testing.expectEqualSlices(u8, &SELECTOR_ON_EPOCH_CHANGE, epoch[0..4]);
    try testing.expectEqualSlices(u8, &@as([24]u8, @splat(0)), epoch[4..28]);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, epoch[28..36]);
    try testing.expectEqualSlices(u8, &SELECTOR_SNAPSHOT, &encodeSnapshot());
}

test "Monad system: static validation rejects in upstream order" {
    const ok = SystemTransaction{ .sender = SYSTEM_SENDER, .to = STAKING_ADDRESS };
    try validate(true, ok);
    try testing.expectError(error.SystemTxnBeforeFork, validate(false, ok));

    var bad = ok;
    bad.sender = Address.fromU256(1);
    try testing.expectError(error.BadSender, validate(true, bad));
    bad = ok;
    bad.is_legacy = false;
    try testing.expectError(error.TypeNotLegacy, validate(true, bad));
    bad = ok;
    bad.to = null;
    try testing.expectError(error.MissingTo, validate(true, bad));
    bad = ok;
    bad.to = Address.fromU256(0x1001);
    try testing.expectError(error.InvalidSystemContract, validate(true, bad));
    bad = ok;
    bad.gas_limit = 1;
    try testing.expectError(error.GasNonZero, validate(true, bad));
    bad = ok;
    bad.max_fee_per_gas = 1;
    try testing.expectError(error.GasNonZero, validate(true, bad));
    bad = ok;
    bad.max_priority_fee_per_gas = 1;
    try testing.expectError(error.GasNonZero, validate(true, bad));
    bad = ok;
    bad.authorization_count = 1;
    try testing.expectError(error.NonEmptyAuthorizationList, validate(true, bad));
}
