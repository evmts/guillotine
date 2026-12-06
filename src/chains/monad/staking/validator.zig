//! Validator records in state.
//!
//! Mirrors `category/execution/monad/staking/util/val_execution.hpp` (`ValExecution`,
//! `KeysPacked`, `AddressFlags`) and `util/consensus_view.hpp` (`ConsensusView`,
//! `SnapshotView`). Slot offsets from the record key:
//! `ValExecution` = stake 0, accumulated_reward_per_token 1, commission 2, keys 3..5,
//! address_flags 6, unclaimed_rewards 7. `ConsensusView` = stake 0, commission 1.

const std = @import("std");
const storage = @import("storage.zig");
const keys = @import("keys.zig");

pub const Address = storage.Address;
pub const State = storage.State;

/// `KeysPacked`: 33-byte compressed secp pubkey then 48-byte compressed BLS pubkey,
/// 81 bytes over 3 slots.
pub const KeysPacked = struct {
    secp_pubkey: [33]u8,
    bls_pubkey: [48]u8,
};

/// `AddressFlags`: 20-byte auth address then `u64_be` flags, 28 bytes in one slot.
pub const AddressFlags = struct {
    auth_address: Address,
    flags: u64,
};

pub const ValExecution = struct {
    state: State,
    key: u256,

    pub fn at(state: State, id: u64) ValExecution {
        return .{ .state = state, .key = keys.valExecution(id) };
    }

    pub fn stake(self: ValExecution) storage.Word {
        return .{ .state = self.state, .key = self.key +% 0 };
    }

    pub fn accumulatedRewardPerToken(self: ValExecution) storage.Word {
        return .{ .state = self.state, .key = self.key +% 1 };
    }

    pub fn commission(self: ValExecution) storage.Word {
        return .{ .state = self.state, .key = self.key +% 2 };
    }

    pub fn unclaimedRewards(self: ValExecution) storage.Word {
        return .{ .state = self.state, .key = self.key +% 7 };
    }

    pub fn loadKeys(self: ValExecution) anyerror!KeysPacked {
        const b = try storage.read(self.state, self.key +% 3, 3);
        return .{ .secp_pubkey = b[0..33].*, .bls_pubkey = b[33..81].* };
    }

    pub fn storeKeys(self: ValExecution, value: KeysPacked) anyerror!void {
        var b: [96]u8 = @splat(0);
        b[0..33].* = value.secp_pubkey;
        b[33..81].* = value.bls_pubkey;
        try storage.write(self.state, self.key +% 3, 3, &b);
    }

    pub fn loadAddressFlags(self: ValExecution) anyerror!AddressFlags {
        const b = try storage.read(self.state, self.key +% 6, 1);
        return .{ .auth_address = storage.getAddress(&b, 0), .flags = storage.getU64(&b, 20) };
    }

    pub fn storeAddressFlags(self: ValExecution, value: AddressFlags) anyerror!void {
        var b: [32]u8 = @splat(0);
        storage.putAddress(&b, 0, value.auth_address);
        storage.putU64(&b, 20, value.flags);
        try storage.write(self.state, self.key +% 6, 1, &b);
    }

    /// `auth_address()`.
    pub fn authAddress(self: ValExecution) anyerror!Address {
        return (try self.loadAddressFlags()).auth_address;
    }

    /// `get_flags()`.
    pub fn getFlags(self: ValExecution) anyerror!u64 {
        return (try self.loadAddressFlags()).flags;
    }

    /// `set_flag(flag)`: `flags |= flag`, rewriting the packed slot.
    pub fn setFlag(self: ValExecution, flag: u64) anyerror!void {
        var af = try self.loadAddressFlags();
        af.flags |= flag;
        try self.storeAddressFlags(af);
    }

    /// `clear_flag(flag)`: `flags &= ~flag`, rewriting the packed slot.
    pub fn clearFlag(self: ValExecution, flag: u64) anyerror!void {
        var af = try self.loadAddressFlags();
        af.flags &= ~flag;
        try self.storeAddressFlags(af);
    }

    /// `exists()`: the auth address is nonzero.
    pub fn exists(self: ValExecution) anyerror!bool {
        return !(try self.authAddress()).isZero();
    }
};

/// `ConsensusView` / `SnapshotView`.
pub const ConsensusView = struct {
    state: State,
    key: u256,

    pub fn consensus(state: State, id: u64) ConsensusView {
        return .{ .state = state, .key = keys.consensusView(id) };
    }

    pub fn snapshot(state: State, id: u64) ConsensusView {
        return .{ .state = state, .key = keys.snapshotView(id) };
    }

    /// `this_epoch_view(id)`: the snapshot view while in the epoch delay period
    /// (`in_epoch_delay_period.load_checked().has_value()`), else the consensus view.
    pub fn thisEpoch(state: State, id: u64) anyerror!ConsensusView {
        if (try keys.inEpochDelayPeriod(state).loadChecked()) return snapshot(state, id);
        return consensus(state, id);
    }

    pub fn stake(self: ConsensusView) storage.Word {
        return .{ .state = self.state, .key = self.key +% 0 };
    }

    pub fn commission(self: ConsensusView) storage.Word {
        return .{ .state = self.state, .key = self.key +% 1 };
    }
};

const testing = std.testing;
const MemoryState = @import("memory_state.zig").MemoryState;

test "Monad staking: ValExecution packs keys and address flags" {
    var mem = MemoryState.init(testing.allocator);
    defer mem.deinit();
    const s = mem.state();
    const val = ValExecution.at(s, 1);
    var packed_keys: KeysPacked = undefined;
    for (&packed_keys.secp_pubkey, 0..) |*b, i| b.* = @intCast(i + 1);
    for (&packed_keys.bls_pubkey, 0..) |*b, i| b.* = @intCast(i + 0x80);
    try val.storeKeys(packed_keys);
    try testing.expectEqual(@as(u256, 0x01) << 248, mem.get(val.key + 3) & (@as(u256, 0xff) << 248));
    // byte 33 (first BLS byte) is byte 1 of slot 1.
    try testing.expectEqual(@as(u256, 0x80), (mem.get(val.key + 4) >> 240) & 0xff);
    // 81 bytes: slot 2 holds bytes 64..80 then 15 zero bytes.
    try testing.expectEqual(@as(u256, 0), mem.get(val.key + 5) & ((@as(u256, 1) << 120) - 1));
    const loaded = try val.loadKeys();
    try testing.expectEqualSlices(u8, &packed_keys.secp_pubkey, &loaded.secp_pubkey);
    try testing.expectEqualSlices(u8, &packed_keys.bls_pubkey, &loaded.bls_pubkey);

    const auth = Address.fromU256(0xdeadbeef);
    try val.storeAddressFlags(.{ .auth_address = auth, .flags = 3 });
    const expected = (auth.toU256() << 96) | (@as(u256, 3) << 32);
    try testing.expectEqual(expected, mem.get(val.key + 6));
    try val.clearFlag(1);
    try testing.expectEqual(@as(u64, 2), try val.getFlags());
    try val.setFlag(4);
    try testing.expectEqual(@as(u64, 6), try val.getFlags());
    try testing.expect(try val.exists());
    try testing.expect(!(try ValExecution.at(s, 2).exists()));
}
