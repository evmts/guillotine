//! Strict ABI decoding of `PBHEntryPoint.handleAggregatedOps` calldata.
//!
//! Source: `worldcoin/world-chain` `pkg/contracts/src/interfaces/IPBHEntryPoint.sol`
//! and `crates/pool/src/bindings.rs`:
//!
//! ```solidity
//! struct PackedUserOperation { address sender; uint256 nonce; bytes initCode; bytes callData;
//!     bytes32 accountGasLimits; uint256 preVerificationGas; bytes32 gasFees;
//!     bytes paymasterAndData; bytes signature; }
//! struct UserOpsPerAggregator { PackedUserOperation[] userOps; address aggregator; bytes signature; }
//! struct PBHPayload { uint256 root; uint256 pbhExternalNullifier; uint256 nullifierHash; uint256[8] proof; }
//! function handleAggregatedOps(UserOpsPerAggregator[] calldata, address payable) external;
//! ```
//!
//! `UserOpsPerAggregator.signature` is `abi.encode(PBHPayload[])`, one payload per UserOp.
//! Decoding borrows from the calldata and allocates nothing. Every offset and length
//! must lie inside the calldata and every address word must have zero upper bytes, so
//! calldata this decoder accepts also passes the contract's own ABI decoder.

const std = @import("std");
const primitives = @import("voltaire");
const nullifier = @import("pbh_nullifier.zig");

pub const Address = primitives.Address;

/// Selector of `handleAggregatedOps`; the canonical signature is hashed in the tests below.
pub const HANDLE_AGGREGATED_OPS_SELECTOR = [4]u8{ 0xdb, 0xed, 0x18, 0xe0 };
/// `spendNullifierHashes(uint256[])`.
pub const SPEND_NULLIFIER_HASHES_SELECTOR = [4]u8{ 0x62, 0x09, 0xdc, 0xcd };

/// ABI words of one `PackedUserOperation` head.
pub const USER_OP_HEAD_WORDS: usize = 9;
/// ABI words of one `PBHPayload` (static: 3 scalars and `uint256[8]`).
pub const PAYLOAD_WORDS: usize = 11;
pub const PAYLOAD_SIZE: usize = PAYLOAD_WORDS * 32;

pub const Error = error{
    /// Calldata shorter than 4 bytes or not `handleAggregatedOps`.
    WrongSelector,
    /// An offset, length or element lies outside the calldata.
    OutOfBounds,
    /// An address word has non-zero upper 12 bytes.
    DirtyAddress,
};

/// `IPBHEntryPoint.PBHPayload`.
pub const PbhPayload = struct {
    root: u256,
    external_nullifier: u256,
    nullifier_hash: u256,
    proof: [8]u256,
};

fn readWord(data: []const u8, at: usize) Error!u256 {
    if (at > data.len or data.len - at < 32) return error.OutOfBounds;
    return std.mem.readInt(u256, data[at..][0..32], .big);
}

/// A length or offset word; anything that cannot index the calldata is out of bounds.
fn readIndex(data: []const u8, at: usize) Error!usize {
    const word = try readWord(data, at);
    if (word > data.len) return error.OutOfBounds;
    return @intCast(word);
}

fn readAddress(data: []const u8, at: usize) Error!Address {
    const word = try readWord(data, at);
    if ((word >> 160) != 0) return error.DirtyAddress;
    return Address.fromU256(word);
}

/// `bytes` at `at`: a length word followed by that many bytes.
fn readBytes(data: []const u8, at: usize) Error![]const u8 {
    const len = try readIndex(data, at);
    const start = at + 32;
    if (data.len - start < len) return error.OutOfBounds;
    return data[start .. start + len];
}

fn addOffset(base: usize, offset: usize, len: usize) Error!usize {
    const at = std.math.add(usize, base, offset) catch return error.OutOfBounds;
    if (at > len) return error.OutOfBounds;
    return at;
}

/// Location of a dynamic array: `count` elements whose offset table starts at `table`.
const DynArray = struct {
    table: usize,
    count: usize,

    fn at(data: []const u8, base: usize) Error!DynArray {
        const count = try readIndex(data, base);
        const table = base + 32;
        if ((data.len - table) / 32 < count) return error.OutOfBounds;
        return .{ .table = table, .count = count };
    }

    /// Start of element `i`: its offset is relative to the offset table.
    fn element(self: DynArray, data: []const u8, i: usize) Error!usize {
        const offset = try readIndex(data, self.table + 32 * i);
        return addOffset(self.table, offset, data.len);
    }
};

/// The fields of a `PackedUserOperation` PBH validation reads.
pub const UserOp = struct {
    sender: Address,
    nonce: u256,
    call_data: []const u8,

    /// `abi.encodePacked(sender, nonce, callData).hashToField()`.
    pub fn signalHash(self: UserOp) u256 {
        return nullifier.userOpSignalHash(self.sender.bytes, self.nonce, self.call_data);
    }

    fn decode(data: []const u8, start: usize) Error!UserOp {
        if (data.len - start < USER_OP_HEAD_WORDS * 32) return error.OutOfBounds;
        const sender = try readAddress(data, start);
        const nonce = try readWord(data, start + 32);
        // initCode, paymasterAndData and signature are not read by PBH validation but
        // must decode: the contract and the pool both decode the whole UserOp.
        _ = try readBytes(data, try addOffset(start, try readIndex(data, start + 2 * 32), data.len));
        const call_data = try readBytes(data, try addOffset(start, try readIndex(data, start + 3 * 32), data.len));
        _ = try readBytes(data, try addOffset(start, try readIndex(data, start + 7 * 32), data.len));
        _ = try readBytes(data, try addOffset(start, try readIndex(data, start + 8 * 32), data.len));
        return .{ .sender = sender, .nonce = nonce, .call_data = call_data };
    }
};

/// `abi.decode(signature, (PBHPayload[]))` over an aggregated signature.
pub const PayloadArray = struct {
    data: []const u8,
    first: usize,
    count: usize,

    pub fn decode(signature: []const u8) Error!PayloadArray {
        const offset = try readIndex(signature, 0);
        const count = try readIndex(signature, offset);
        const first = offset + 32;
        if ((signature.len - first) / PAYLOAD_SIZE < count) return error.OutOfBounds;
        return .{ .data = signature, .first = first, .count = count };
    }

    /// Payload `i`; `i` must be below `count`.
    pub fn get(self: PayloadArray, i: usize) Error!PbhPayload {
        if (i >= self.count) return error.OutOfBounds;
        const base = self.first + i * PAYLOAD_SIZE;
        var payload = PbhPayload{
            .root = try readWord(self.data, base),
            .external_nullifier = try readWord(self.data, base + 32),
            .nullifier_hash = try readWord(self.data, base + 64),
            .proof = undefined,
        };
        for (&payload.proof, 0..) |*word, k| {
            word.* = try readWord(self.data, base + 96 + 32 * k);
        }
        return payload;
    }
};

/// One decoded `UserOpsPerAggregator`.
pub const Group = struct {
    data: []const u8,
    ops: DynArray,
    aggregator: Address,
    /// `abi.encode(PBHPayload[])`; decode with `PayloadArray.decode`.
    signature: []const u8,

    pub fn opCount(self: Group) usize {
        return self.ops.count;
    }

    /// UserOp `i`; `i` must be below `opCount()`.
    pub fn userOp(self: Group, i: usize) Error!UserOp {
        if (i >= self.ops.count) return error.OutOfBounds;
        return UserOp.decode(self.data, try self.ops.element(self.data, i));
    }

    fn decode(data: []const u8, start: usize) Error!Group {
        if (data.len - start < 3 * 32) return error.OutOfBounds;
        const ops_base = try addOffset(start, try readIndex(data, start), data.len);
        const aggregator = try readAddress(data, start + 32);
        const signature = try readBytes(data, try addOffset(start, try readIndex(data, start + 64), data.len));
        const group = Group{
            .data = data,
            .ops = try DynArray.at(data, ops_base),
            .aggregator = aggregator,
            .signature = signature,
        };
        for (0..group.ops.count) |i| _ = try group.userOp(i);
        return group;
    }
};

/// Decoded `handleAggregatedOps` arguments.
pub const Bundle = struct {
    args: []const u8,
    groups: DynArray,
    beneficiary: Address,

    pub fn groupCount(self: Bundle) usize {
        return self.groups.count;
    }

    /// Group `i`; `i` must be below `groupCount()`.
    pub fn group(self: Bundle, i: usize) Error!Group {
        if (i >= self.groups.count) return error.OutOfBounds;
        return Group.decode(self.args, try self.groups.element(self.args, i));
    }

    /// Total UserOps across all groups.
    pub fn opCount(self: Bundle) Error!usize {
        var total: usize = 0;
        for (0..self.groups.count) |i| {
            total = std.math.add(usize, total, (try self.group(i)).opCount()) catch return error.OutOfBounds;
        }
        return total;
    }
};

/// True when `input` starts with the `handleAggregatedOps` selector.
pub fn isHandleAggregatedOps(input: []const u8) bool {
    return input.len >= 4 and std.mem.eql(u8, input[0..4], &HANDLE_AGGREGATED_OPS_SELECTOR);
}

/// Decode and fully validate `handleAggregatedOps` calldata (selector included).
pub fn decodeBundle(input: []const u8) Error!Bundle {
    if (!isHandleAggregatedOps(input)) return error.WrongSelector;
    const args = input[4..];
    if (args.len < 64) return error.OutOfBounds;
    const groups_base = try readIndex(args, 0);
    const bundle = Bundle{
        .args = args,
        .groups = try DynArray.at(args, groups_base),
        .beneficiary = try readAddress(args, 32),
    };
    for (0..bundle.groups.count) |i| _ = try bundle.group(i);
    return bundle;
}

const testing = std.testing;
const encode = @import("pbh_encode.zig");

const SENDER = Address.fromU256(0xA11CE);
const AGGREGATOR = Address.fromU256(0xd21306C75C956142c73c0C3BAb282Be68595081E);
const BENEFICIARY = Address.fromU256(0xBEEF);

fn samplePayload(seed: u256) PbhPayload {
    return .{
        .root = seed,
        .external_nullifier = 0x07ea05000001 + (seed << 8),
        .nullifier_hash = seed + 100,
        .proof = .{ seed + 1, seed + 2, seed + 3, seed + 4, seed + 5, seed + 6, seed + 7, seed + 8 },
    };
}

test "PBH selectors are the keccak256 prefixes of the canonical signatures" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(
        "handleAggregatedOps(((address,uint256,bytes,bytes,bytes32,uint256,bytes32,bytes,bytes)[]," ++
            "address,bytes)[],address)",
        &digest,
        .{},
    );
    try testing.expectEqualSlices(u8, &HANDLE_AGGREGATED_OPS_SELECTOR, digest[0..4]);
    std.crypto.hash.sha3.Keccak256.hash("spendNullifierHashes(uint256[])", &digest, .{});
    try testing.expectEqualSlices(u8, &SPEND_NULLIFIER_HASHES_SELECTOR, digest[0..4]);
}

test "PBH bundle decodes groups, UserOps and payloads from canonical calldata" {
    const ops_a = [_]encode.UserOpSpec{
        .{ .sender = SENDER, .nonce = 7, .call_data = &.{ 0xde, 0xad, 0xbe, 0xef }, .signature = &.{0x01} },
        .{ .sender = SENDER, .nonce = 8, .call_data = &.{ 0xca, 0xfe }, .init_code = &.{ 1, 2, 3 } },
    };
    const paymaster: [40]u8 = @splat(9);
    const ops_b = [_]encode.UserOpSpec{.{ .sender = BENEFICIARY, .nonce = 1, .paymaster_and_data = &paymaster }};
    const payloads_a = [_]PbhPayload{ samplePayload(1), samplePayload(2) };
    const payloads_b = [_]PbhPayload{samplePayload(3)};
    const groups = [_]encode.GroupSpec{
        .{ .ops = &ops_a, .aggregator = AGGREGATOR, .payloads = &payloads_a },
        .{ .ops = &ops_b, .aggregator = AGGREGATOR, .payloads = &payloads_b },
    };
    var buf: [4096]u8 = undefined;
    const calldata = try encode.encodeBundle(&buf, &groups, BENEFICIARY);
    try testing.expectEqual(@as(usize, 4), calldata.len % 32);

    const bundle = try decodeBundle(calldata);
    try testing.expectEqual(@as(usize, 2), bundle.groupCount());
    try testing.expectEqual(@as(usize, 3), try bundle.opCount());
    try testing.expect(bundle.beneficiary.equals(BENEFICIARY));

    const first = try bundle.group(0);
    try testing.expect(first.aggregator.equals(AGGREGATOR));
    try testing.expectEqual(@as(usize, 2), first.opCount());
    const op0 = try first.userOp(0);
    try testing.expect(op0.sender.equals(SENDER));
    try testing.expectEqual(@as(u256, 7), op0.nonce);
    try testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, op0.call_data);
    try testing.expectEqual(
        @as(u256, 0x00714c1c6e6361f46cb2705e1f05844c08ac60368b924c0ec5e05ca1231202c0),
        op0.signalHash(),
    );
    try testing.expectEqualSlices(u8, &.{ 0xca, 0xfe }, (try first.userOp(1)).call_data);
    const decoded_a = try PayloadArray.decode(first.signature);
    try testing.expectEqual(@as(usize, 2), decoded_a.count);
    try testing.expectEqual(samplePayload(1), try decoded_a.get(0));
    try testing.expectEqual(samplePayload(2), try decoded_a.get(1));
    try testing.expectError(error.OutOfBounds, decoded_a.get(2));

    const second = try bundle.group(1);
    try testing.expectEqual(@as(usize, 1), second.opCount());
    try testing.expectEqual(@as(usize, 0), (try second.userOp(0)).call_data.len);
    try testing.expectEqual(samplePayload(3), try (try PayloadArray.decode(second.signature)).get(0));
    try testing.expectError(error.OutOfBounds, bundle.group(2));
    try testing.expectError(error.OutOfBounds, second.userOp(1));
}

test "PBH bundle decoder rejects wrong selectors, truncation and dirty addresses" {
    const call_data = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const ops = [_]encode.UserOpSpec{.{ .sender = SENDER, .nonce = 7, .call_data = &call_data }};
    const payloads = [_]PbhPayload{samplePayload(1)};
    const groups = [_]encode.GroupSpec{.{ .ops = &ops, .aggregator = AGGREGATOR, .payloads = &payloads }};
    var buf: [2048]u8 = undefined;
    const calldata = try encode.encodeBundle(&buf, &groups, BENEFICIARY);
    _ = try decodeBundle(calldata);

    try testing.expectError(error.WrongSelector, decodeBundle(&.{}));
    try testing.expectError(error.WrongSelector, decodeBundle(&.{ 0xdb, 0xed, 0x18 }));
    try testing.expectError(error.WrongSelector, decodeBundle(&SPEND_NULLIFIER_HASHES_SELECTOR));
    try testing.expectError(error.OutOfBounds, decodeBundle(&HANDLE_AGGREGATED_OPS_SELECTOR));
    // Every proper prefix is malformed: some offset or length points past the end.
    var cut: usize = 4;
    while (cut < calldata.len) : (cut += 1) {
        try testing.expectError(error.OutOfBounds, decodeBundle(calldata[0..cut]));
    }

    var scratch: [2048]u8 = undefined;
    const copy = scratch[0..calldata.len];
    // Beneficiary (args word 1), aggregator and sender with a dirty upper byte.
    @memcpy(copy, calldata);
    copy[4 + 32] = 0x01;
    try testing.expectError(error.DirtyAddress, decodeBundle(copy));
    @memcpy(copy, calldata);
    const group_start = 4 + 64 + 32 + 32;
    copy[group_start + 32] = 0x80;
    try testing.expectError(error.DirtyAddress, decodeBundle(copy));
    @memcpy(copy, calldata);
    const op_start = group_start + 96 + 32 + 32;
    try testing.expect(std.mem.eql(u8, copy[op_start + 12 ..][0..20], &SENDER.bytes));
    copy[op_start] = 0xff;
    try testing.expectError(error.DirtyAddress, decodeBundle(copy));
    // An array length larger than the calldata can hold.
    @memcpy(copy, calldata);
    copy[4 + 64 + 31] = 0xff;
    try testing.expectError(error.OutOfBounds, decodeBundle(copy));
    // An offset word that does not fit the calldata.
    @memcpy(copy, calldata);
    copy[4] = 0x01;
    try testing.expectError(error.OutOfBounds, decodeBundle(copy));
}

test "PBH payload array decoder bounds the count by the signature length" {
    var sig: [64 + PAYLOAD_SIZE]u8 = @splat(0);
    sig[31] = 0x20;
    sig[63] = 1;
    sig[64 + 31] = 0x2a;
    const one = try PayloadArray.decode(&sig);
    try testing.expectEqual(@as(usize, 1), one.count);
    try testing.expectEqual(@as(u256, 0x2a), (try one.get(0)).root);
    sig[63] = 2;
    try testing.expectError(error.OutOfBounds, PayloadArray.decode(&sig));
    sig[63] = 0;
    try testing.expectEqual(@as(usize, 0), (try PayloadArray.decode(&sig)).count);
    try testing.expectError(error.OutOfBounds, PayloadArray.decode(sig[0..31]));
    try testing.expectError(error.OutOfBounds, PayloadArray.decode(&.{}));
    sig[0] = 0x01;
    try testing.expectError(error.OutOfBounds, PayloadArray.decode(&sig));
}
