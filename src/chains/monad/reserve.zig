//! Monad reserve balance rule.
//!
//! Source: `category-labs/monad` `category/execution/monad/reserve_balance.cpp`
//! (`dipped_into_reserve`, `can_sender_dip_into_reserve`, `get_max_reserve`) and
//! `category/execution/ethereum/execute_message.cpp` (`revert_transaction` at depth 0).
//!
//! Consensus orders a block before execution runs it, so it must know that every
//! included sender can still pay its gas fee. From MONAD_FOUR each EOA or EIP-7702
//! delegated account keeps a reserve of `min(10 MON, balance before the
//! transaction)`. A transaction that leaves such an account below its reserve is
//! reverted (its fee and nonce increment stay), unless the account is the sender
//! and the sender may dip into its reserve.

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const MonadRevision = hardforks.MonadRevision;

/// `monad_default_max_reserve_balance_mon` (10 MON) in wei.
pub const MAX_RESERVE: u256 = 10 * 1_000_000_000_000_000_000;

/// Senders and EIP-7702 authorities of the blocks consensus has ordered but
/// execution has not finished (`ChainContext`).
pub const Context = struct {
    /// Senders and authorities of the grandparent block.
    grandparent: []const Address = &.{},
    /// Senders and authorities of the parent block.
    parent: []const Address = &.{},
    /// Sender of each transaction in the current block, in order.
    senders: []const Address = &.{},
    /// Authorities of each transaction in the current block, in order.
    authorities: []const []const Address = &.{},
    /// Index of the executing transaction in the current block.
    index: usize = 0,
};

fn contains(list: []const Address, address: Address) bool {
    for (list) |item| {
        if (item.equals(address)) return true;
    }
    return false;
}

/// `can_sender_dip_into_reserve`: a sender that is not delegated and has no other
/// pending transaction or authorization may spend its reserve.
pub fn canSenderDip(sender: Address, sender_is_delegated: bool, ctx: Context) bool {
    if (sender_is_delegated) return false;
    if (contains(ctx.grandparent, sender) or contains(ctx.parent, sender)) return false;
    var j: usize = 0;
    while (j <= ctx.index) : (j += 1) {
        if (j < ctx.index and j < ctx.senders.len and ctx.senders[j].equals(sender)) return false;
        if (j < ctx.authorities.len and contains(ctx.authorities[j], sender)) return false;
    }
    return true;
}

/// One account whose balance the transaction changed.
pub const Subject = struct {
    is_sender: bool,
    /// Balance before the transaction, including before the gas fee for the sender.
    original_balance: u256,
    /// Balance after the top-level frame.
    current_balance: u256,
};

/// True when `subject` ends below its reserve and may not (`dipped_into_reserve`).
/// `gas_fees` is `gas_limit * effective_gas_price` of the transaction.
pub fn violates(subject: Subject, gas_fees: u256, sender_can_dip: bool) bool {
    const reserve = @min(MAX_RESERVE, subject.original_balance);
    if (!subject.is_sender) return subject.current_balance < reserve;
    // A fee above the reserve means the sender is dipping by paying it.
    if (gas_fees > reserve) return !sender_can_dip;
    if (subject.current_balance < reserve - gas_fees) return !sender_can_dip;
    return false;
}

/// True when the rule reads an account's code after the transaction's changes
/// (`reserve_balance_uses_recent_code_hash`, MONAD_EIGHT+) instead of before them.
/// Before MONAD_EIGHT a contract created by the transaction still counts as the
/// codeless account it was.
pub fn usesRecentCodeHash(rev: MonadRevision) bool {
    return rev.isAtLeast(.MONAD_EIGHT);
}

const testing = std.testing;
const MON: u256 = 1_000_000_000_000_000_000;

test "Monad reserve: a sender with no pending activity may dip, a delegated one may not" {
    const sender = Address.fromU256(0xA11CE);
    const other = Address.fromU256(0xB0B);
    try testing.expect(canSenderDip(sender, false, .{}));
    try testing.expect(!canSenderDip(sender, true, .{}));
    try testing.expect(!canSenderDip(sender, false, .{ .grandparent = &.{sender} }));
    try testing.expect(!canSenderDip(sender, false, .{ .parent = &.{ other, sender } }));
    try testing.expect(canSenderDip(sender, false, .{ .parent = &.{other} }));

    // An earlier transaction of the same sender in this block blocks dipping.
    const senders = [_]Address{ sender, other, sender };
    try testing.expect(canSenderDip(sender, false, .{ .senders = &senders, .index = 0 }));
    try testing.expect(!canSenderDip(sender, false, .{ .senders = &senders, .index = 2 }));
    try testing.expect(canSenderDip(other, false, .{ .senders = &senders, .index = 1 }));

    // So does being an authority of this or an earlier transaction.
    const auths = [_][]const Address{ &.{}, &.{sender} };
    try testing.expect(canSenderDip(sender, false, .{ .senders = &senders, .authorities = &auths, .index = 0 }));
    try testing.expect(!canSenderDip(sender, false, .{ .senders = &senders, .authorities = &auths, .index = 1 }));
}

test "Monad reserve: a sender that cannot dip must keep min(10 MON, balance) minus its fee" {
    const fee = 2 * MON;
    // 50 MON before: reserve 10 MON, threshold 8 MON after paying a 2 MON fee.
    const keeps = Subject{ .is_sender = true, .original_balance = 50 * MON, .current_balance = 8 * MON };
    try testing.expect(!violates(keeps, fee, false));
    const dips = Subject{ .is_sender = true, .original_balance = 50 * MON, .current_balance = 8 * MON - 1 };
    try testing.expect(violates(dips, fee, false));
    try testing.expect(!violates(dips, fee, true));

    // 3 MON before: the reserve is the whole balance, so any value sent dips.
    const small = Subject{ .is_sender = true, .original_balance = 3 * MON, .current_balance = MON - 1 };
    try testing.expect(violates(small, fee, false));
    const small_ok = Subject{ .is_sender = true, .original_balance = 3 * MON, .current_balance = MON };
    try testing.expect(!violates(small_ok, fee, false));

    // A fee above the reserve is itself a dip.
    const pricey = Subject{ .is_sender = true, .original_balance = 50 * MON, .current_balance = 39 * MON };
    try testing.expect(violates(pricey, 11 * MON, false));
    try testing.expect(!violates(pricey, 11 * MON, true));
}

test "Monad reserve: another account may never end below its reserve" {
    const drained = Subject{ .is_sender = false, .original_balance = 30 * MON, .current_balance = 10 * MON - 1 };
    try testing.expect(violates(drained, 0, true));
    const kept = Subject{ .is_sender = false, .original_balance = 30 * MON, .current_balance = 10 * MON };
    try testing.expect(!violates(kept, 0, true));
    const poor = Subject{ .is_sender = false, .original_balance = 4 * MON, .current_balance = 4 * MON };
    try testing.expect(!violates(poor, 0, false));
    const poorer = Subject{ .is_sender = false, .original_balance = 4 * MON, .current_balance = 4 * MON - 1 };
    try testing.expect(violates(poorer, 0, false));
    const empty = Subject{ .is_sender = false, .original_balance = 0, .current_balance = 0 };
    try testing.expect(!violates(empty, 0, false));

    try testing.expect(!usesRecentCodeHash(.MONAD_SEVEN));
    try testing.expect(usesRecentCodeHash(.MONAD_EIGHT));
    try testing.expectEqual(@as(u256, 10_000_000_000_000_000_000), MAX_RESERVE);
}
