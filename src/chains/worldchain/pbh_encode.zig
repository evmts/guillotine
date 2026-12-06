//! Canonical ABI encoding of PBH calldata into caller-provided buffers.
//!
//! - `encodeBundle`: `PBHEntryPoint.handleAggregatedOps(UserOpsPerAggregator[], address)`
//!   as a bundler submits it, with `signature = abi.encode(PBHPayload[])`.
//! - `encodeSpendNullifierHashes`: `PBHEntryPoint.spendNullifierHashes(uint256[])`, the
//!   transaction the World Chain builder appends to every block that includes PBH
//!   transactions (`crates/builder/src/execution_context.rs` `spend_nullifiers_tx`).
//!
//! No allocation: the caller sizes the buffer with `bundleLen` / `spendNullifierHashesLen`.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("pbh_abi.zig");

pub const Address = primitives.Address;
pub const PbhPayload = abi.PbhPayload;

pub const Error = error{
    /// The output buffer is smaller than the encoding.
    BufferTooSmall,
    /// The encoded length does not fit in `usize`.
    LengthOverflow,
};

/// One `PackedUserOperation` to encode.
pub const UserOpSpec = struct {
    sender: Address,
    nonce: u256 = 0,
    init_code: []const u8 = &.{},
    call_data: []const u8 = &.{},
    account_gas_limits: u256 = 0,
    pre_verification_gas: u256 = 0,
    gas_fees: u256 = 0,
    paymaster_and_data: []const u8 = &.{},
    signature: []const u8 = &.{},
};

/// One `UserOpsPerAggregator` to encode; `payloads` become the aggregated signature.
pub const GroupSpec = struct {
    ops: []const UserOpSpec,
    aggregator: Address,
    payloads: []const PbhPayload,
};

fn padded(len: usize) Error!usize {
    const rounded = std.math.add(usize, len, 31) catch return error.LengthOverflow;
    return rounded / 32 * 32;
}

fn sum(a: usize, b: usize) Error!usize {
    return std.math.add(usize, a, b) catch error.LengthOverflow;
}

fn bytesLen(len: usize) Error!usize {
    return sum(32, try padded(len));
}

fn userOpLen(op: UserOpSpec) Error!usize {
    var total: usize = abi.USER_OP_HEAD_WORDS * 32;
    for ([_][]const u8{ op.init_code, op.call_data, op.paymaster_and_data, op.signature }) |field| {
        total = try sum(total, try bytesLen(field.len));
    }
    return total;
}

fn opsArrayLen(ops: []const UserOpSpec) Error!usize {
    var total = try sum(32, std.math.mul(usize, ops.len, 32) catch return error.LengthOverflow);
    for (ops) |op| total = try sum(total, try userOpLen(op));
    return total;
}

/// Length of `abi.encode(PBHPayload[])` for `count` payloads.
pub fn payloadArrayLen(count: usize) Error!usize {
    return sum(64, std.math.mul(usize, count, abi.PAYLOAD_SIZE) catch return error.LengthOverflow);
}

fn groupLen(group: GroupSpec) Error!usize {
    const signature = try bytesLen(try payloadArrayLen(group.payloads.len));
    return sum(try sum(3 * 32, try opsArrayLen(group.ops)), signature);
}

/// Encoded length of `handleAggregatedOps` calldata for `groups`, selector included.
pub fn bundleLen(groups: []const GroupSpec) Error!usize {
    var total = try sum(4 + 64 + 32, std.math.mul(usize, groups.len, 32) catch return error.LengthOverflow);
    for (groups) |group| total = try sum(total, try groupLen(group));
    return total;
}

/// Sequential big-endian word writer over a fixed buffer.
const Writer = struct {
    out: []u8,
    pos: usize = 0,

    fn word(self: *Writer, value: u256) void {
        std.mem.writeInt(u256, self.out[self.pos..][0..32], value, .big);
        self.pos += 32;
    }

    fn address(self: *Writer, value: Address) void {
        self.word(value.toU256());
    }

    fn bytes(self: *Writer, value: []const u8) void {
        self.word(value.len);
        const span = (value.len + 31) / 32 * 32;
        @memset(self.out[self.pos .. self.pos + span], 0);
        @memcpy(self.out[self.pos .. self.pos + value.len], value);
        self.pos += span;
    }
};

fn writeUserOp(w: *Writer, op: UserOpSpec) Error!void {
    const head = abi.USER_OP_HEAD_WORDS * 32;
    const init_at = head;
    const call_at = try sum(init_at, try bytesLen(op.init_code.len));
    const paymaster_at = try sum(call_at, try bytesLen(op.call_data.len));
    const signature_at = try sum(paymaster_at, try bytesLen(op.paymaster_and_data.len));
    w.address(op.sender);
    w.word(op.nonce);
    w.word(init_at);
    w.word(call_at);
    w.word(op.account_gas_limits);
    w.word(op.pre_verification_gas);
    w.word(op.gas_fees);
    w.word(paymaster_at);
    w.word(signature_at);
    w.bytes(op.init_code);
    w.bytes(op.call_data);
    w.bytes(op.paymaster_and_data);
    w.bytes(op.signature);
}

fn writePayloadArray(w: *Writer, payloads: []const PbhPayload) void {
    w.word(0x20);
    w.word(payloads.len);
    for (payloads) |payload| {
        w.word(payload.root);
        w.word(payload.external_nullifier);
        w.word(payload.nullifier_hash);
        for (payload.proof) |proof_word| w.word(proof_word);
    }
}

fn writeGroup(w: *Writer, group: GroupSpec) Error!void {
    const ops_len = try opsArrayLen(group.ops);
    w.word(3 * 32);
    w.address(group.aggregator);
    w.word(try sum(3 * 32, ops_len));
    w.word(group.ops.len);
    var offset: usize = group.ops.len * 32;
    for (group.ops) |op| {
        w.word(offset);
        offset = try sum(offset, try userOpLen(op));
    }
    for (group.ops) |op| try writeUserOp(w, op);
    // `bytes signature` holding `abi.encode(PBHPayload[])` (a multiple of 32 bytes).
    w.word(try payloadArrayLen(group.payloads.len));
    writePayloadArray(w, group.payloads);
}

/// Encode `handleAggregatedOps(groups, beneficiary)` into `out`; returns the used prefix.
pub fn encodeBundle(out: []u8, groups: []const GroupSpec, beneficiary: Address) Error![]const u8 {
    const total = try bundleLen(groups);
    if (out.len < total) return error.BufferTooSmall;
    @memcpy(out[0..4], &abi.HANDLE_AGGREGATED_OPS_SELECTOR);
    var w = Writer{ .out = out[0..total], .pos = 4 };
    w.word(0x40);
    w.address(beneficiary);
    w.word(groups.len);
    var offset: usize = groups.len * 32;
    for (groups) |group| {
        w.word(offset);
        offset = try sum(offset, try groupLen(group));
    }
    for (groups) |group| try writeGroup(&w, group);
    return out[0..total];
}

/// Encoded length of `spendNullifierHashes` calldata for `count` hashes.
pub fn spendNullifierHashesLen(count: usize) Error!usize {
    return sum(4 + 64, std.math.mul(usize, count, 32) catch return error.LengthOverflow);
}

/// Encode `spendNullifierHashes(hashes)` into `out`; returns the used prefix.
pub fn encodeSpendNullifierHashes(out: []u8, hashes: []const u256) Error![]const u8 {
    const total = try spendNullifierHashesLen(hashes.len);
    if (out.len < total) return error.BufferTooSmall;
    @memcpy(out[0..4], &abi.SPEND_NULLIFIER_HASHES_SELECTOR);
    var w = Writer{ .out = out[0..total], .pos = 4 };
    w.word(0x20);
    w.word(hashes.len);
    for (hashes) |hash| w.word(hash);
    return out[0..total];
}

const testing = std.testing;

test "PBH bundle encoding has the documented length and survives a decode roundtrip" {
    const sender = Address.fromU256(0xA11CE);
    const ops = [_]UserOpSpec{
        .{ .sender = sender, .nonce = 7, .call_data = &.{ 0xde, 0xad, 0xbe, 0xef } },
        .{ .sender = sender, .nonce = 8, .call_data = &@as([33]u8, @splat(0x5a)), .signature = &.{0x01} },
    };
    const payloads = [_]PbhPayload{
        .{ .root = 1, .external_nullifier = 2, .nullifier_hash = 3, .proof = @splat(4) },
        .{ .root = 5, .external_nullifier = 6, .nullifier_hash = 7, .proof = @splat(8) },
    };
    const groups = [_]GroupSpec{.{ .ops = &ops, .aggregator = Address.fromU256(0xA66), .payloads = &payloads }};
    // args: 2 head words, group array (len + 1 offset), group head 3 words, ops array
    // (len + 2 offsets), op0 = 9 + 1 + 2 + 1 + 1 words, op1 = 9 + 1 + 3 + 1 + 2 words,
    // signature = 1 length word + (2 + 2 * 11) words.
    const words = 2 + 2 + 3 + 3 + 14 + 16 + 1 + 24;
    try testing.expectEqual(@as(usize, 4 + 32 * words), try bundleLen(&groups));

    var buf: [4 + 32 * words]u8 = undefined;
    const calldata = try encodeBundle(&buf, &groups, Address.fromU256(0xBEEF));
    try testing.expectEqual(buf.len, calldata.len);
    const bundle = try abi.decodeBundle(calldata);
    const group = try bundle.group(0);
    try testing.expectEqual(@as(usize, 2), group.opCount());
    try testing.expectEqual(@as(usize, 33), (try group.userOp(1)).call_data.len);
    const decoded = try abi.PayloadArray.decode(group.signature);
    try testing.expectEqual(payloads[1], try decoded.get(1));

    var small: [4 + 32 * words - 1]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, encodeBundle(&small, &groups, sender));
    // An empty bundle is two head words and an empty array.
    try testing.expectEqual(@as(usize, 4 + 96), try bundleLen(&.{}));
}

test "spendNullifierHashes calldata is selector, offset, length and the hashes" {
    var buf: [4 + 64 + 64]u8 = undefined;
    const calldata = try encodeSpendNullifierHashes(&buf, &.{ 0x11, 0x22 });
    try testing.expectEqualSlices(u8, &abi.SPEND_NULLIFIER_HASHES_SELECTOR, calldata[0..4]);
    try testing.expectEqual(@as(u256, 0x20), std.mem.readInt(u256, calldata[4..36], .big));
    try testing.expectEqual(@as(u256, 2), std.mem.readInt(u256, calldata[36..68], .big));
    try testing.expectEqual(@as(u256, 0x11), std.mem.readInt(u256, calldata[68..100], .big));
    try testing.expectEqual(@as(u256, 0x22), std.mem.readInt(u256, calldata[100..132], .big));
    try testing.expectEqual(@as(usize, 68), try spendNullifierHashesLen(0));
    var small: [131]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, encodeSpendNullifierHashes(&small, &.{ 0x11, 0x22 }));
    try testing.expectError(error.LengthOverflow, spendNullifierHashesLen(std.math.maxInt(usize)));
}
