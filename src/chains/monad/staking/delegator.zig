//! Delegator records and the per-epoch records keyed by validator.
//!
//! Mirrors `category/execution/monad/staking/util/delegator.hpp` (`Delegator`, `Epochs`,
//! `ListNode`) and `StakingContract::WithdrawalRequest` / `RefCountedAccumulator` in
//! `category/execution/monad/staking/staking_contract.hpp`. Delegator slot offsets:
//! stake 0, accumulated_reward_per_token 1, rewards 2, delta_stake 3,
//! next_delta_stake 4, epochs 5, list_node 6..7.

const std = @import("std");
const storage = @import("storage.zig");
const keys = @import("keys.zig");

pub const Address = storage.Address;
pub const State = storage.State;

/// `Delegator::Epochs`: `u64_be delta_epoch; u64_be next_delta_epoch;` (16 bytes, 1 slot).
pub const Epochs = struct {
    delta_epoch: u64,
    next_delta_epoch: u64,
};

/// `Delegator::ListNode`: `u64_be inext, iprev; Address anext, aprev;` (56 bytes, 2 slots).
pub const ListNode = struct {
    inext: u64,
    iprev: u64,
    anext: Address,
    aprev: Address,
};

pub const Delegator = struct {
    state: State,
    key: u256,

    pub fn at(state: State, val_id: u64, address: Address) Delegator {
        return .{ .state = state, .key = keys.delegator(val_id, address) };
    }

    pub fn stake(self: Delegator) storage.Word {
        return .{ .state = self.state, .key = self.key +% 0 };
    }

    pub fn accumulatedRewardPerToken(self: Delegator) storage.Word {
        return .{ .state = self.state, .key = self.key +% 1 };
    }

    pub fn rewards(self: Delegator) storage.Word {
        return .{ .state = self.state, .key = self.key +% 2 };
    }

    pub fn deltaStake(self: Delegator) storage.Word {
        return .{ .state = self.state, .key = self.key +% 3 };
    }

    pub fn nextDeltaStake(self: Delegator) storage.Word {
        return .{ .state = self.state, .key = self.key +% 4 };
    }

    pub fn loadEpochs(self: Delegator) anyerror!Epochs {
        const b = try storage.read(self.state, self.key +% 5, 1);
        return .{ .delta_epoch = storage.getU64(&b, 0), .next_delta_epoch = storage.getU64(&b, 8) };
    }

    pub fn storeEpochs(self: Delegator, value: Epochs) anyerror!void {
        var b: [32]u8 = @splat(0);
        storage.putU64(&b, 0, value.delta_epoch);
        storage.putU64(&b, 8, value.next_delta_epoch);
        try storage.write(self.state, self.key +% 5, 1, &b);
    }

    pub fn loadListNode(self: Delegator) anyerror!ListNode {
        const b = try storage.read(self.state, self.key +% 6, 2);
        return .{
            .inext = storage.getU64(&b, 0),
            .iprev = storage.getU64(&b, 8),
            .anext = storage.getAddress(&b, 16),
            .aprev = storage.getAddress(&b, 36),
        };
    }

    pub fn storeListNode(self: Delegator, value: ListNode) anyerror!void {
        var b: [64]u8 = @splat(0);
        storage.putU64(&b, 0, value.inext);
        storage.putU64(&b, 8, value.iprev);
        storage.putAddress(&b, 16, value.anext);
        storage.putAddress(&b, 36, value.aprev);
        try storage.write(self.state, self.key +% 6, 2, &b);
    }

    /// `get_delta_epoch()`.
    pub fn getDeltaEpoch(self: Delegator) anyerror!u64 {
        return (try self.loadEpochs()).delta_epoch;
    }

    /// `get_next_delta_epoch()`.
    pub fn getNextDeltaEpoch(self: Delegator) anyerror!u64 {
        return (try self.loadEpochs()).next_delta_epoch;
    }

    /// `set_delta_epoch(e)`: read-modify-write of the packed epochs slot.
    pub fn setDeltaEpoch(self: Delegator, value: u64) anyerror!void {
        var e = try self.loadEpochs();
        e.delta_epoch = value;
        try self.storeEpochs(e);
    }

    /// `set_next_delta_epoch(e)`: read-modify-write of the packed epochs slot.
    pub fn setNextDeltaEpoch(self: Delegator, value: u64) anyerror!void {
        var e = try self.loadEpochs();
        e.next_delta_epoch = value;
        try self.storeEpochs(e);
    }

    /// `get_next_epoch_stake()`: `stake + delta_stake + next_delta_stake`. Upstream uses
    /// unchecked `uint256_t` addition, so this wraps modulo 2^256 exactly like upstream.
    pub fn getNextEpochStake(self: Delegator) anyerror!u256 {
        const s = try self.stake().load();
        const delta = try self.deltaStake().load();
        const next_delta = try self.nextDeltaStake().load();
        return s +% delta +% next_delta;
    }
};

/// `WithdrawalRequest`: `u256_be amount; u256_be acc; u64_be epoch;` (72 bytes, 3 slots).
pub const WithdrawalRequest = struct {
    amount: u256,
    acc: u256,
    epoch: u64,
};

pub const WithdrawalCell = struct {
    state: State,
    key: u256,

    pub fn at(state: State, val_id: u64, address: Address, withdrawal_id: u8) WithdrawalCell {
        return .{ .state = state, .key = keys.withdrawalRequest(val_id, address, withdrawal_id) };
    }

    fn decode(b: *const [96]u8) WithdrawalRequest {
        return .{ .amount = storage.getU256(b, 0), .acc = storage.getU256(b, 32), .epoch = storage.getU64(b, 64) };
    }

    pub fn load(self: WithdrawalCell) anyerror!WithdrawalRequest {
        const b = try storage.read(self.state, self.key, 3);
        return decode(&b);
    }

    pub fn loadChecked(self: WithdrawalCell) anyerror!?WithdrawalRequest {
        const b = try storage.read(self.state, self.key, 3);
        if (!storage.isNonzero(&b)) return null;
        return decode(&b);
    }

    pub fn store(self: WithdrawalCell, value: WithdrawalRequest) anyerror!void {
        var b: [96]u8 = @splat(0);
        storage.putU256(&b, 0, value.amount);
        storage.putU256(&b, 32, value.acc);
        storage.putU64(&b, 64, value.epoch);
        try storage.write(self.state, self.key, 3, &b);
    }

    pub fn clear(self: WithdrawalCell) anyerror!void {
        try storage.clear(self.state, self.key, 3);
    }
};

/// `RefCountedAccumulator`: `u256_be value; u256_be refcount;` (64 bytes, 2 slots).
pub const RefCountedAccumulator = struct {
    value: u256,
    refcount: u256,
};

pub const AccumulatorCell = struct {
    state: State,
    key: u256,

    pub fn at(state: State, epoch: u64, val_id: u64) AccumulatorCell {
        return .{ .state = state, .key = keys.accumulator(epoch, val_id) };
    }

    pub fn load(self: AccumulatorCell) anyerror!RefCountedAccumulator {
        return .{ .value = try self.state.sload(self.key), .refcount = try self.state.sload(self.key +% 1) };
    }

    pub fn loadChecked(self: AccumulatorCell) anyerror!?RefCountedAccumulator {
        const acc = try self.load();
        if (acc.value == 0 and acc.refcount == 0) return null;
        return acc;
    }

    pub fn store(self: AccumulatorCell, value: RefCountedAccumulator) anyerror!void {
        try self.state.sstore(self.key, value.value);
        try self.state.sstore(self.key +% 1, value.refcount);
    }

    pub fn clear(self: AccumulatorCell) anyerror!void {
        try storage.clear(self.state, self.key, 2);
    }
};

const testing = std.testing;
const MemoryState = @import("memory_state.zig").MemoryState;

test "Monad staking: delegator epochs, list node and withdrawal layouts" {
    var mem = MemoryState.init(testing.allocator);
    defer mem.deinit();
    const s = mem.state();
    const del = Delegator.at(s, 1, Address.fromU256(0xbeef));
    try del.setDeltaEpoch(5);
    try del.setNextDeltaEpoch(6);
    try testing.expectEqual((@as(u256, 5) << 192) | (@as(u256, 6) << 128), mem.get(del.key + 5));

    const a = Address.fromU256(0x0102030405060708090a0b0c0d0e0f1011121314);
    const b = Address.fromU256(0xa1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4);
    try del.storeListNode(.{ .inext = 0x11, .iprev = 0x22, .anext = a, .aprev = b });
    const slot0 = (@as(u256, 0x11) << 192) | (@as(u256, 0x22) << 128) | (a.toU256() >> 32);
    try testing.expectEqual(slot0, mem.get(del.key + 6));
    const slot1 = ((a.toU256() & 0xffffffff) << 224) | (b.toU256() << 64);
    try testing.expectEqual(slot1, mem.get(del.key + 7));
    const node = try del.loadListNode();
    try testing.expect(node.anext.equals(a) and node.aprev.equals(b));

    const w = WithdrawalCell.at(s, 1, a, 3);
    try testing.expectEqual(@as(?WithdrawalRequest, null), try w.loadChecked());
    try w.store(.{ .amount = 10, .acc = 20, .epoch = 7 });
    try testing.expectEqual(@as(u256, 10), mem.get(w.key));
    try testing.expectEqual(@as(u256, 20), mem.get(w.key + 1));
    try testing.expectEqual(@as(u256, 7) << 192, mem.get(w.key + 2));
    try w.clear();
    try testing.expectEqual(@as(?WithdrawalRequest, null), try w.loadChecked());
}
