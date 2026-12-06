//! Events emitted by the staking precompile.
//!
//! Mirrors the `emit_*_event` methods of `category/execution/monad/staking/staking_contract.cpp`
//! built with `EventBuilder` (`category/execution/ethereum/core/contract/events.hpp`):
//! topic 0 is the event signature, indexed values follow as topics, and data is the
//! concatenation of 32-byte ABI words. Signatures are checked at comptime against both
//! keccak of the declaration and the upstream hex literal.

const std = @import("std");
const constants = @import("constants.zig");
const abi = @import("abi.zig");
const keys = @import("keys.zig");

pub const Address = keys.Address;
pub const State = keys.State;

fn sig(comptime decl: []const u8, comptime expected: u256) u256 {
    const h = comptime constants.keccak(decl);
    const value = comptime std.mem.readInt(u256, &h, .big);
    if (value != expected) @compileError("event signature mismatch: " ++ decl);
    return value;
}

pub const signature = struct {
    pub const VALIDATOR_REWARDED = sig(
        "ValidatorRewarded(uint64,address,uint256,uint64)",
        0x3a420a01486b6b28d6ae89c51f5c3bde3e0e74eecbb646a0c481ccba3aae3754,
    );
    pub const VALIDATOR_CREATED = sig(
        "ValidatorCreated(uint64,address,uint256)",
        0x6f8045cd38e512b8f12f6f02947c632e5f25af03aad132890ecf50015d97c1b2,
    );
    pub const VALIDATOR_STATUS_CHANGED = sig(
        "ValidatorStatusChanged(uint64,uint64)",
        0xc95966754e882e03faffaf164883d98986dda088d09471a35f9e55363daf0c53,
    );
    pub const DELEGATE = sig(
        "Delegate(uint64,address,uint256,uint64)",
        0xe4d4df1e1827dd28252fd5c3cd7ebccd3da6e0aa31f74c828f3c8542af49d840,
    );
    pub const UNDELEGATE = sig(
        "Undelegate(uint64,address,uint8,uint256,uint64)",
        0x3e53c8b91747e1b72a44894db10f2a45fa632b161fdcdd3a17bd6be5482bac62,
    );
    pub const WITHDRAW = sig(
        "Withdraw(uint64,address,uint8,uint256,uint64)",
        0x63030e4238e1146c63f38f4ac81b2b23c8be28882e68b03f0887e50d0e9bb18f,
    );
    pub const CLAIM_REWARDS = sig(
        "ClaimRewards(uint64,address,uint256,uint64)",
        0xcb607e6b63c89c95f6ae24ece9fe0e38a7971aa5ed956254f1df47490921727b,
    );
    pub const COMMISSION_CHANGED = sig(
        "CommissionChanged(uint64,uint256,uint256)",
        0xd1698d3454c5b5384b70aaae33f1704af7c7e055f0c75503ba3146dc28995920,
    );
    pub const EPOCH_CHANGED = sig(
        "EpochChanged(uint64,uint64)",
        0x4fae4dbe0ed659e8ce6637e3c273cd8e4d3bf029b9379a9e8b3f3f27dbef809b,
    );
};

fn words(comptime n: usize, values: [n]u256) [n * 32]u8 {
    var out: [n * 32]u8 = undefined;
    for (values, 0..) |v, i| out[i * 32 ..][0..32].* = abi.uintWord(v);
    return out;
}

/// `ValidatorRewarded(valId indexed, from indexed, amount, epoch)`; epoch read from state.
pub fn validatorRewarded(state: State, val_id: u64, from: Address, amount: u256) anyerror!void {
    const epoch = try keys.epoch(state).load();
    const data = words(2, .{ amount, epoch });
    try state.emitLog(&.{ signature.VALIDATOR_REWARDED, val_id, from.toU256() }, &data);
}

/// `ValidatorCreated(valId indexed, auth_delegator indexed, commission)`.
pub fn validatorCreated(state: State, val_id: u64, auth: Address, commission: u256) anyerror!void {
    const data = words(1, .{commission});
    try state.emitLog(&.{ signature.VALIDATOR_CREATED, val_id, auth.toU256() }, &data);
}

/// `ValidatorStatusChanged(valId indexed, flags)`.
pub fn validatorStatusChanged(state: State, val_id: u64, flags: u64) anyerror!void {
    const data = words(1, .{flags});
    try state.emitLog(&.{ signature.VALIDATOR_STATUS_CHANGED, val_id }, &data);
}

/// `Delegate(valId indexed, delegator indexed, amount, activationEpoch)`.
pub fn delegation(state: State, val_id: u64, delegator: Address, amount: u256, epoch: u64) anyerror!void {
    const data = words(2, .{ amount, epoch });
    try state.emitLog(&.{ signature.DELEGATE, val_id, delegator.toU256() }, &data);
}

/// `Undelegate(valId indexed, delegator indexed, withdrawal_id, amount, activationEpoch)`.
pub fn undelegate(
    state: State,
    val_id: u64,
    delegator: Address,
    withdrawal_id: u8,
    amount: u256,
    epoch: u64,
) anyerror!void {
    const data = words(3, .{ withdrawal_id, amount, epoch });
    try state.emitLog(&.{ signature.UNDELEGATE, val_id, delegator.toU256() }, &data);
}

/// `Withdraw(valId indexed, delegator indexed, withdrawal_id, amount, withdrawEpoch)`;
/// the epoch is the current epoch read from state.
pub fn withdraw(state: State, val_id: u64, delegator: Address, withdrawal_id: u8, amount: u256) anyerror!void {
    const epoch = try keys.epoch(state).load();
    const data = words(3, .{ withdrawal_id, amount, epoch });
    try state.emitLog(&.{ signature.WITHDRAW, val_id, delegator.toU256() }, &data);
}

/// `ClaimRewards(valId indexed, delegator indexed, amount, epoch)`; epoch read from state.
pub fn claimRewards(state: State, val_id: u64, delegator: Address, amount: u256) anyerror!void {
    const epoch = try keys.epoch(state).load();
    const data = words(2, .{ amount, epoch });
    try state.emitLog(&.{ signature.CLAIM_REWARDS, val_id, delegator.toU256() }, &data);
}

/// `CommissionChanged(valId indexed, oldCommission, newCommission)`.
pub fn commissionChanged(state: State, val_id: u64, old: u256, new: u256) anyerror!void {
    const data = words(2, .{ old, new });
    try state.emitLog(&.{ signature.COMMISSION_CHANGED, val_id }, &data);
}

/// `EpochChanged(oldEpoch, newEpoch)`.
pub fn epochChanged(state: State, old: u64, new: u64) anyerror!void {
    const data = words(2, .{ old, new });
    try state.emitLog(&.{signature.EPOCH_CHANGED}, &data);
}

const testing = std.testing;
const MemoryState = @import("memory_state.zig").MemoryState;

test "Monad staking: event signatures and encodings" {
    try testing.expectEqual(
        @as(u256, 0xe4d4df1e1827dd28252fd5c3cd7ebccd3da6e0aa31f74c828f3c8542af49d840),
        signature.DELEGATE,
    );
    var mem = MemoryState.init(testing.allocator);
    defer mem.deinit();
    const s = mem.state();
    try keys.epoch(s).store(9);
    try withdraw(s, 3, Address.fromU256(0xabc), 2, 500);
    const log = mem.logs.items[0];
    try testing.expectEqualSlices(u256, &.{ signature.WITHDRAW, 3, 0xabc }, log.topics);
    try testing.expectEqual(@as(usize, 96), log.data.len);
    try testing.expectEqual(@as(u8, 2), log.data[31]);
    try testing.expectEqual(@as(u256, 500), std.mem.readInt(u256, log.data[32..64], .big));
    try testing.expectEqual(@as(u8, 9), log.data[95]);
    try epochChanged(s, 1, 2);
    try testing.expectEqual(@as(usize, 1), mem.logs.items[1].topics.len);
}
