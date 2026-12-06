//! Storage keys of `StakingContract::Variables`.
//!
//! Mirrors `class Variables` in `category/execution/monad/staking/staking_contract.hpp`.
//! Each mapping key is the `std::bit_cast<bytes32_t>` of a packed struct whose first
//! byte is the namespace; the key is read as a big-endian `uint256_t`.

const std = @import("std");
const storage = @import("storage.zig");

pub const Address = storage.Address;
pub const State = storage.State;
pub const U64Cell = storage.U64;

/// Single-slot constants under namespace 0x0.
pub const ADDRESS_EPOCH: u256 = 1;
pub const ADDRESS_IN_BOUNDARY: u256 = 2;
pub const ADDRESS_LAST_VAL_ID: u256 = 3;
pub const ADDRESS_PROPOSER_VAL_ID: u256 = 4;

/// Working valsets get namespaces 0x1, 0x2, 0x3.
pub const ADDRESS_VALSET_EXECUTION: u256 = @as(u256, 0x01) << 248;
pub const ADDRESS_VALSET_CONSENSUS: u256 = @as(u256, 0x02) << 248;
pub const ADDRESS_VALSET_SNAPSHOT: u256 = @as(u256, 0x03) << 248;

/// `Variables::Namespace`.
pub const ns = struct {
    pub const consensus_stake: u8 = 0x04;
    pub const snapshot_stake: u8 = 0x05;
    pub const val_id_secp: u8 = 0x06;
    pub const val_id_bls: u8 = 0x07;
    pub const val_bitset: u8 = 0x08;
    pub const val_execution: u8 = 0x09;
    pub const accumulator: u8 = 0x0A;
    pub const delegator: u8 = 0x0B;
    pub const withdrawal_request: u8 = 0x0C;
};

fn toKey(bytes: [32]u8) u256 {
    return std.mem.readInt(u256, &bytes, .big);
}

/// `{u8_be ns; Address address; uint8_t slots[11];}`.
fn nsAddress(namespace: u8, address: Address) u256 {
    var b: [32]u8 = @splat(0);
    b[0] = namespace;
    b[1..21].* = address.bytes;
    return toKey(b);
}

/// `{u8_be ns; u64_be id; uint8_t slots[23];}`.
fn nsU64(namespace: u8, id: u64) u256 {
    var b: [32]u8 = @splat(0);
    b[0] = namespace;
    std.mem.writeInt(u64, b[1..9], id, .big);
    return toKey(b);
}

/// `val_id(secp_eth_address)`.
pub fn valId(secp_eth_address: Address) u256 {
    return nsAddress(ns.val_id_secp, secp_eth_address);
}

/// `val_id_bls(bls_eth_address)`.
pub fn valIdBls(bls_eth_address: Address) u256 {
    return nsAddress(ns.val_id_bls, bls_eth_address);
}

/// `val_bitset_bucket(val_id)`: bucket is `val_id >> 8`.
pub fn valBitsetBucket(val_id: u64) u256 {
    return nsU64(ns.val_bitset, val_id >> 8);
}

/// `val_execution(id)`.
pub fn valExecution(id: u64) u256 {
    return nsU64(ns.val_execution, id);
}

/// `consensus_view(id)`.
pub fn consensusView(id: u64) u256 {
    return nsU64(ns.consensus_stake, id);
}

/// `snapshot_view(id)`.
pub fn snapshotView(id: u64) u256 {
    return nsU64(ns.snapshot_stake, id);
}

/// `delegator(val_id, address)`: `{ns; u64_be val_id; Address address; uint8_t slots[3];}`.
pub fn delegator(val_id: u64, address: Address) u256 {
    var b: [32]u8 = @splat(0);
    b[0] = ns.delegator;
    std.mem.writeInt(u64, b[1..9], val_id, .big);
    b[9..29].* = address.bytes;
    return toKey(b);
}

/// `withdrawal_request(val_id, delegator, withdrawal_id)`:
/// `{ns; u64_be val_id; Address address; u8_be withdrawal_id; uint8_t slots[2];}`.
pub fn withdrawalRequest(val_id: u64, address: Address, withdrawal_id: u8) u256 {
    var b: [32]u8 = @splat(0);
    b[0] = ns.withdrawal_request;
    std.mem.writeInt(u64, b[1..9], val_id, .big);
    b[9..29].* = address.bytes;
    b[29] = withdrawal_id;
    return toKey(b);
}

/// `accumulated_reward_per_token(epoch, val_id)`:
/// `{ns; u64_be epoch; u64_be val_id; uint8_t slots[15];}`.
pub fn accumulator(epoch_number: u64, val_id: u64) u256 {
    var b: [32]u8 = @splat(0);
    b[0] = ns.accumulator;
    std.mem.writeInt(u64, b[1..9], epoch_number, .big);
    std.mem.writeInt(u64, b[9..17], val_id, .big);
    return toKey(b);
}

/// The singleton cells and arrays of `Variables`.
pub fn epoch(state: State) storage.U64 {
    return .{ .state = state, .key = ADDRESS_EPOCH };
}

pub fn inEpochDelayPeriod(state: State) storage.Bool {
    return .{ .state = state, .key = ADDRESS_IN_BOUNDARY };
}

pub fn lastValId(state: State) storage.U64 {
    return .{ .state = state, .key = ADDRESS_LAST_VAL_ID };
}

pub fn proposerValId(state: State) storage.U64 {
    return .{ .state = state, .key = ADDRESS_PROPOSER_VAL_ID };
}

pub fn valsetExecution(state: State) storage.U64Array {
    return .{ .state = state, .key = ADDRESS_VALSET_EXECUTION };
}

pub fn valsetConsensus(state: State) storage.U64Array {
    return .{ .state = state, .key = ADDRESS_VALSET_CONSENSUS };
}

pub fn valsetSnapshot(state: State) storage.U64Array {
    return .{ .state = state, .key = ADDRESS_VALSET_SNAPSHOT };
}

pub fn valBitset(state: State, val_id: u64) storage.Word {
    return .{ .state = state, .key = valBitsetBucket(val_id) };
}

const testing = std.testing;

fn hexKey(comptime hex: []const u8) u256 {
    @setEvalBranchQuota(100_000);
    return std.fmt.parseInt(u256, hex, 16) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => @compileError("bad hex key"),
    };
}

test "Monad staking: storage key layouts are byte-exact" {
    const a = Address.fromU256(0x1111111111111111111111111111111111111122);
    try testing.expectEqual(
        comptime hexKey("0611111111111111111111111111111111111111220000000000000000000000"),
        valId(a),
    );
    try testing.expectEqual(
        comptime hexKey("0711111111111111111111111111111111111111220000000000000000000000"),
        valIdBls(a),
    );
    try testing.expectEqual(
        comptime hexKey("0800000000000000010000000000000000000000000000000000000000000000"),
        valBitsetBucket(0x1ff),
    );
    try testing.expectEqual(
        comptime hexKey("0901020304050607080000000000000000000000000000000000000000000000"),
        valExecution(0x0102030405060708),
    );
    try testing.expectEqual(
        comptime hexKey("0400000000000000050000000000000000000000000000000000000000000000"),
        consensusView(5),
    );
    try testing.expectEqual(
        comptime hexKey("0500000000000000050000000000000000000000000000000000000000000000"),
        snapshotView(5),
    );
    try testing.expectEqual(
        comptime hexKey("0b00000000000000071111111111111111111111111111111111111122000000"),
        delegator(7, a),
    );
    try testing.expectEqual(
        comptime hexKey("0c00000000000000071111111111111111111111111111111111111122ff0000"),
        withdrawalRequest(7, a, 0xff),
    );
    try testing.expectEqual(
        comptime hexKey("0a00000000000000030000000000000007000000000000000000000000000000"),
        accumulator(3, 7),
    );
    try testing.expectEqual(@as(u256, 1) << 248, ADDRESS_VALSET_EXECUTION);
    try testing.expectEqual(@as(u256, 3) << 248, ADDRESS_VALSET_SNAPSHOT);
}
