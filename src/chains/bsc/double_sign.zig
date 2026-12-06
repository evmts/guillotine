//! BSC precompile `0x68`: verify Parlia double-sign evidence (BEP-131 slashing).
//!
//! Mirrors `bnb-chain/bsc` `core/vm/contracts.go` `verifyDoubleSignEvidence.Run` and
//! `core/types/block.go` `SealHash`. Input is `rlp([chainId, headerBytes1, headerBytes2])`.
//! Output is `signer (20 bytes) || evidence height (32 bytes, big-endian)`.
//!
//! Exit classes follow geth: RLP decoding and public key recovery failures return
//! `ErrExecutionReverted` (only `10000` gas is charged); a structurally valid but
//! non-conflicting header pair returns `errInvalidEvidence` (all gas is burned).

const std = @import("std");
const rlp = @import("rlp_view.zig");
const secp256k1 = @import("secp256k1.zig");
const outcome_mod = @import("outcome.zig");

pub const Outcome = outcome_mod.Outcome;

/// `params.DoubleSignEvidenceVerifyGas`.
pub const GAS: u64 = 10_000;
/// Length of the secp256k1 seal at the end of `Header.Extra`.
pub const EXTRA_SEAL: usize = 65;
/// Output length: 20-byte signer plus 32-byte height.
pub const OUTPUT_LENGTH: usize = 52;

const REQUIRED_FIELDS: usize = 15;
const MAX_FIELDS: usize = 23;
const EXTRA_INDEX: usize = 12;
const NUMBER_INDEX: usize = 8;

const Header = struct {
    items: [MAX_FIELDS]rlp.Item,
    count: usize,
    number: []const u8,
    parent_hash: *const [32]u8,
    extra: []const u8,
};

fn decodeOptional(index: usize, item: rlp.Item) rlp.Error!void {
    switch (index) {
        15 => _ = try item.bigInt(), // BaseFee
        16, 19, 20, 21 => _ = try item.fixed(32), // WithdrawalsHash, ParentBeaconRoot, RequestsHash, BAL hash
        else => _ = try item.uint64(), // BlobGasUsed, ExcessBlobGas, SlotNumber
    }
}

fn decodeHeader(encoded: []const u8) rlp.Error!Header {
    var header: Header = undefined;
    header.count = try rlp.listItems(try rlp.decodeExact(encoded), &header.items);
    if (header.count < REQUIRED_FIELDS) return error.InvalidRlp;
    const items = &header.items;
    header.parent_hash = try items[0].fixed(32);
    _ = try items[1].fixed(32); // UncleHash
    _ = try items[2].fixed(20); // Coinbase
    _ = try items[3].fixed(32); // Root
    _ = try items[4].fixed(32); // TxHash
    _ = try items[5].fixed(32); // ReceiptHash
    _ = try items[6].fixed(256); // Bloom
    _ = try items[7].bigInt(); // Difficulty
    header.number = try items[NUMBER_INDEX].bigInt();
    _ = try items[9].uint64(); // GasLimit
    _ = try items[10].uint64(); // GasUsed
    _ = try items[11].uint64(); // Time
    header.extra = try items[EXTRA_INDEX].bytes();
    _ = try items[13].fixed(32); // MixDigest
    _ = try items[14].fixed(8); // Nonce
    for (items[REQUIRED_FIELDS..header.count], REQUIRED_FIELDS..) |item, index| try decodeOptional(index, item);
    return header;
}

/// Number of header fields `EncodeSigHeader` hashes after the 15 required ones.
fn sealedOptionalCount(count: usize) usize {
    if (count >= 21) return 6; // ... ParentBeaconRoot, RequestsHash
    if (count >= 20) return 5; // BaseFee, WithdrawalsHash, BlobGasUsed, ExcessBlobGas, ParentBeaconRoot
    return 0;
}

fn extraEncodedLen(unsealed: []const u8) usize {
    if (unsealed.len == 1 and unsealed[0] < 0x80) return 1;
    return rlp.headerLen(unsealed.len) + unsealed.len;
}

/// `types.SealHash(header, chainId)`; the caller guarantees `header.extra.len >= EXTRA_SEAL`.
fn sealHash(header: *const Header, chain_id: rlp.Item) [32]u8 {
    const unsealed = header.extra[0 .. header.extra.len - EXTRA_SEAL];
    const sealed_end = REQUIRED_FIELDS + sealedOptionalCount(header.count);
    var payload: usize = chain_id.raw.len + extraEncodedLen(unsealed);
    for (header.items[0..sealed_end], 0..) |item, index| {
        if (index != EXTRA_INDEX) payload += item.raw.len;
    }
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    var scratch: [9]u8 = undefined;
    hasher.update(rlp.writeHeader(&scratch, payload, true));
    hasher.update(chain_id.raw);
    for (header.items[0..sealed_end], 0..) |item, index| {
        if (index != EXTRA_INDEX) {
            hasher.update(item.raw);
            continue;
        }
        if (!(unsealed.len == 1 and unsealed[0] < 0x80)) {
            hasher.update(rlp.writeHeader(&scratch, unsealed.len, false));
        }
        hasher.update(unsealed);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn recoverSigner(hash: *const [32]u8, seal: []const u8) ?[64]u8 {
    const r = std.mem.readInt(u256, seal[0..32], .big);
    const s = std.mem.readInt(u256, seal[32..64], .big);
    return secp256k1.recoverPublicKey(hash, r, s, seal[64]);
}

const Verdict = union(enum) {
    /// `signer || height` output.
    valid: [OUTPUT_LENGTH]u8,
    /// `ErrExecutionReverted`.
    revert,
    /// `errInvalidEvidence`.
    invalid,
};

/// Decode and check `input`, returning the precompile verdict without gas accounting.
pub fn verifyEvidence(input: []const u8) Verdict {
    const evidence = rlp.decodeExact(input) catch return .revert;
    var fields: [3]rlp.Item = undefined;
    const count = rlp.listItems(evidence, &fields) catch return .revert;
    if (count != 3) return .revert;
    _ = fields[0].bigInt() catch return .revert;
    const first = decodeHeader(fields[1].bytes() catch return .revert) catch return .revert;
    const second = decodeHeader(fields[2].bytes() catch return .revert) catch return .revert;

    if (first.number.len > 32 or second.number.len > 32) return .invalid;
    if (!std.mem.eql(u8, first.number, second.number)) return .invalid;
    if (!std.mem.eql(u8, first.parent_hash, second.parent_hash)) return .invalid;
    if (first.extra.len < EXTRA_SEAL or second.extra.len < EXTRA_SEAL) return .invalid;
    const seal1 = first.extra[first.extra.len - EXTRA_SEAL ..];
    const seal2 = second.extra[second.extra.len - EXTRA_SEAL ..];
    if (std.mem.eql(u8, seal1, seal2)) return .invalid;

    const hash1 = sealHash(&first, fields[0]);
    const hash2 = sealHash(&second, fields[0]);
    if (std.mem.eql(u8, &hash1, &hash2)) return .invalid;
    const key1 = recoverSigner(&hash1, seal1) orelse return .revert;
    const key2 = recoverSigner(&hash2, seal2) orelse return .revert;
    if (!std.mem.eql(u8, &key1, &key2)) return .invalid;

    var out: [OUTPUT_LENGTH]u8 = @splat(0);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&key1, &digest, .{});
    @memcpy(out[0..20], digest[12..32]);
    @memcpy(out[OUTPUT_LENGTH - first.number.len ..], first.number);
    return .{ .valid = out };
}

/// Run the precompile with a flat gas price of `required_gas`.
pub fn runWithGas(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
    required_gas: u64,
) std.mem.Allocator.Error!Outcome {
    if (gas_limit < required_gas) return Outcome.halted(gas_limit);
    switch (verifyEvidence(input)) {
        .revert => return Outcome.reverted(required_gas),
        .invalid => return Outcome.halted(gas_limit),
        .valid => |bytes| return Outcome.ok(required_gas, try allocator.dupe(u8, &bytes)),
    }
}

/// `verifyDoubleSignEvidence` (flat `10000` gas, Pascal through Pasteur).
pub fn run(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) std.mem.Allocator.Error!Outcome {
    return runWithGas(allocator, input, gas_limit, GAS);
}

/// Stateless precompile ABI adapter (every failure burns all gas; see `outcome.toRaw`).
pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) outcome_mod.PrecompileError!outcome_mod.PrecompileResult {
    return outcome_mod.toRaw(try run(allocator, input, gas_limit));
}

const testing = std.testing;

// go-ethereum-compatible Parlia headers signed in `core/vm/contracts_test.go`
// `TestDoubleSignSlash` use a random key, so the vectors below are built here from the
// secp256k1 generator key (private key 1) with a deterministic nonce.
const TestHeader = struct {
    bytes: [820]u8,
    len: usize,
};

fn appendString(buf: []u8, pos: *usize, data: []const u8) void {
    if (data.len == 1 and data[0] < 0x80) {
        buf[pos.*] = data[0];
        pos.* += 1;
        return;
    }
    var scratch: [9]u8 = undefined;
    const head = rlp.writeHeader(&scratch, data.len, false);
    @memcpy(buf[pos.*..][0..head.len], head);
    pos.* += head.len;
    @memcpy(buf[pos.*..][0..data.len], data);
    pos.* += data.len;
}

fn wrapList(out: []u8, payload: []const u8) usize {
    var scratch: [9]u8 = undefined;
    const head = rlp.writeHeader(&scratch, payload.len, true);
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..][0..payload.len], payload);
    return head.len + payload.len;
}

/// Sign `hash` with private key `1` and nonce `k`: `r = (kG).x`, `s = k^-1 (e + r)`.
fn signWithKeyOne(hash: *const [32]u8, k: u256) [EXTRA_SEAL]u8 {
    const curve = @import("crypto").secp256k1;
    const n = curve.SECP256K1_N;
    const point = curve.AffinePoint.generator().scalarMul(k);
    const r = point.x % n;
    const e = std.mem.readInt(u256, hash, .big) % n;
    const k_inv = curve.unauditedInvmod(k, n).?;
    const s = curve.unauditedMulmod(k_inv, curve.unauditedAddmod(e, r, n), n);
    var seal: [EXTRA_SEAL]u8 = undefined;
    std.mem.writeInt(u256, seal[0..32], r, .big);
    std.mem.writeInt(u256, seal[32..64], s, .big);
    seal[64] = @intCast(point.y & 1);
    return seal;
}

fn buildHeader(root_fill: u8, number: []const u8, optional_fields: usize, seal: ?[EXTRA_SEAL]u8) TestHeader {
    var payload: [800]u8 = undefined;
    var pos: usize = 0;
    const parent: [32]u8 = @splat(0xaa);
    const root: [32]u8 = @splat(root_fill);
    const zero32: [32]u8 = @splat(0);
    const bloom: [256]u8 = @splat(0);
    var extra: [32 + EXTRA_SEAL]u8 = @splat(0x01);
    if (seal) |sig| @memcpy(extra[32..], &sig);
    appendString(&payload, &pos, &parent);
    appendString(&payload, &pos, &zero32);
    appendString(&payload, &pos, &@as([20]u8, @splat(0x22)));
    appendString(&payload, &pos, &root);
    appendString(&payload, &pos, &zero32);
    appendString(&payload, &pos, &zero32);
    appendString(&payload, &pos, &bloom);
    appendString(&payload, &pos, &.{0x02}); // Difficulty
    appendString(&payload, &pos, number);
    appendString(&payload, &pos, &.{ 0x08, 0x58, 0x3b, 0x00 }); // GasLimit 140M
    appendString(&payload, &pos, &.{}); // GasUsed 0
    appendString(&payload, &pos, &.{ 0x69, 0x00, 0x00, 0x00 }); // Time
    appendString(&payload, &pos, &extra);
    appendString(&payload, &pos, &zero32);
    appendString(&payload, &pos, &@as([8]u8, @splat(0)));
    const optional = [_][]const u8{ &.{}, &zero32, &.{}, &.{}, &zero32, &zero32, &zero32, &.{} };
    for (optional[0..optional_fields]) |field| appendString(&payload, &pos, field);
    var out: TestHeader = undefined;
    out.len = wrapList(&out.bytes, payload[0..pos]);
    return out;
}

fn signedHeader(root_fill: u8, number: []const u8, optional_fields: usize, chain_id: []const u8, k: u256) TestHeader {
    const unsigned = buildHeader(root_fill, number, optional_fields, null);
    const header = decodeHeader(unsigned.bytes[0..unsigned.len]) catch return unsigned;
    var chain_buf: [12]u8 = undefined;
    var chain_pos: usize = 0;
    appendString(&chain_buf, &chain_pos, chain_id);
    const chain_item = rlp.decodeExact(chain_buf[0..chain_pos]) catch return unsigned;
    const hash = sealHash(&header, chain_item);
    return buildHeader(root_fill, number, optional_fields, signWithKeyOne(&hash, k));
}

fn buildEvidence(out: []u8, chain_id: []const u8, first: TestHeader, second: TestHeader) usize {
    var payload: [1700]u8 = undefined;
    var pos: usize = 0;
    appendString(&payload, &pos, chain_id);
    appendString(&payload, &pos, first.bytes[0..first.len]);
    appendString(&payload, &pos, second.bytes[0..second.len]);
    return wrapList(out, payload[0..pos]);
}

// keccak256(uncompressed generator)[12..]: the address of private key 1.
const KEY_ONE_ADDRESS = [20]u8{
    0x7e, 0x5f, 0x45, 0x52, 0x09, 0x1a, 0x69, 0x12, 0x5d, 0x5d,
    0xfc, 0xb7, 0xb8, 0xc2, 0x65, 0x90, 0x29, 0x39, 0x5b, 0xdf,
};

test "verifyDoubleSignEvidence returns signer and height for conflicting sealed headers" {
    const chain_id = [_]u8{0x38};
    const number = [_]u8{ 0x03, 0xe8, 0x00 };
    inline for ([_]usize{ 0, 5, 6, 8 }) |optional_fields| {
        const first = signedHeader(0x01, &number, optional_fields, &chain_id, 0x1234567);
        const second = signedHeader(0x02, &number, optional_fields, &chain_id, 0x7654321);
        var input: [1800]u8 = undefined;
        const len = buildEvidence(&input, &chain_id, first, second);

        const result = try run(testing.allocator, input[0..len], 20_000);
        defer testing.allocator.free(result.output);
        try testing.expectEqual(outcome_mod.Status.success, result.status);
        try testing.expectEqual(GAS, result.gas_used);
        try testing.expectEqual(OUTPUT_LENGTH, result.output.len);
        try testing.expectEqualSlices(u8, &KEY_ONE_ADDRESS, result.output[0..20]);
        try testing.expectEqualSlices(u8, &number, result.output[49..52]);
        for (result.output[20..49]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    }
}

test "verifyDoubleSignEvidence binds the seal hash to the chain id" {
    const number = [_]u8{0x07};
    const first = signedHeader(0x01, &number, 5, &.{0x38}, 11);
    const second = signedHeader(0x02, &number, 5, &.{0x38}, 13);
    var input: [1800]u8 = undefined;
    // Evidence claims chain id 97, the headers were sealed for 56: the two recovered keys differ.
    const len = buildEvidence(&input, &.{0x61}, first, second);
    const verdict = verifyEvidence(input[0..len]);
    try testing.expect(verdict == .invalid);
}

test "verifyDoubleSignEvidence separates reverts from invalid evidence" {
    const chain_id = [_]u8{0x38};
    const number = [_]u8{0x09};
    const first = signedHeader(0x01, &number, 5, &chain_id, 21);
    const second = signedHeader(0x02, &number, 5, &chain_id, 23);
    var input: [1800]u8 = undefined;
    const len = buildEvidence(&input, &chain_id, first, second);

    // Out of gas burns everything.
    const oog = try run(testing.allocator, input[0..len], GAS - 1);
    try testing.expectEqual(outcome_mod.Status.halt, oog.status);
    try testing.expectEqual(GAS - 1, oog.gas_used);

    // Trailing byte, truncation, and empty input are RLP errors: revert, charge 10000 only.
    var padded: [1801]u8 = undefined;
    @memcpy(padded[0..len], input[0..len]);
    padded[len] = 0;
    for ([_][]const u8{ padded[0 .. len + 1], input[0 .. len - 1], &.{}, &.{0xc0} }) |bad| {
        const r = try run(testing.allocator, bad, 50_000);
        try testing.expectEqual(outcome_mod.Status.revert, r.status);
        try testing.expectEqual(GAS, r.gas_used);
        try testing.expectError(error.InvalidInput, execute(testing.allocator, bad, 50_000));
    }

    // Same header twice: identical seals are not a double sign. Burns all gas.
    const same_len = buildEvidence(&input, &chain_id, first, first);
    const same = try run(testing.allocator, input[0..same_len], 50_000);
    try testing.expectEqual(outcome_mod.Status.halt, same.status);
    try testing.expectEqual(@as(u64, 50_000), same.gas_used);

    // Different heights are not a double sign.
    const other = signedHeader(0x02, &.{0x0a}, 5, &chain_id, 23);
    const diff_len = buildEvidence(&input, &chain_id, first, other);
    try testing.expect(verifyEvidence(input[0..diff_len]) == .invalid);

    // Two different signers on the same height are not a double sign either.
    var forged = second;
    const seal_at = blk: {
        const header = try decodeHeader(forged.bytes[0..forged.len]);
        break :blk @intFromPtr(header.extra.ptr) - @intFromPtr(&forged.bytes) + header.extra.len - EXTRA_SEAL;
    };
    forged.bytes[seal_at + 40] ^= 0x01;
    const forged_len = buildEvidence(&input, &chain_id, first, forged);
    const forged_verdict = verifyEvidence(input[0..forged_len]);
    try testing.expect(forged_verdict == .invalid or forged_verdict == .revert);

    // A recovery id above 3 makes libsecp256k1 fail: revert.
    var bad_id = second;
    bad_id.bytes[seal_at + 64] = 4;
    const bad_id_len = buildEvidence(&input, &chain_id, first, bad_id);
    try testing.expect(verifyEvidence(input[0..bad_id_len]) == .revert);
}

test "decodeHeader enforces field count, sizes, and canonical integers" {
    const number = [_]u8{0x05};
    const good = buildHeader(0x01, &number, 8, null);
    const header = try decodeHeader(good.bytes[0..good.len]);
    try testing.expectEqual(@as(usize, 23), header.count);
    try testing.expectEqual(@as(usize, 6), sealedOptionalCount(23));
    try testing.expectEqual(@as(usize, 0), sealedOptionalCount(19));
    try testing.expectEqual(@as(usize, 5), sealedOptionalCount(20));

    // A leading zero in Number is non-canonical.
    const padded = buildHeader(0x01, &.{ 0x00, 0x05 }, 0, null);
    try testing.expectError(error.InvalidRlp, decodeHeader(padded.bytes[0..padded.len]));
    // Not a list.
    try testing.expectError(error.InvalidRlp, decodeHeader(&.{0x80}));
    // Too few fields.
    try testing.expectError(error.InvalidRlp, decodeHeader(&.{ 0xc2, 0x01, 0x02 }));
}
