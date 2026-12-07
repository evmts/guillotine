//! Flat, allocation-free witness for one stateless EVM frame.
//!
//! A witness is the complete pre-image a fault-proof or zkVM guest needs to replay one
//! top-level frame: the frame's gas, code, calldata, block and transaction environment,
//! and every storage slot the frame reads or writes. The bytes are the pre-image of
//! `keccak256(witness)`, which `guest.zig` binds into its claim.
//!
//! Layout (all integers big-endian):
//!
//! ```
//!   0  magic "GFPW"        4  version u32        8  gas u64         16  chain_id u64
//!  24  number u64         32  timestamp u64     40  gas_limit u64
//!  48  address[20]        68  caller[20]        88  origin[20]     108  coinbase[20]
//! 128  value[32]         160  gas_price[32]    192  prevrandao[32]
//! 224  base_fee[32]      256  blob_base_fee[32]
//! 288  code_len u32      292  calldata_len u32
//! 296  block_hash_count u32   300  blob_hash_count u32   304  slot_count u32
//! 308  code | calldata | block_hashes[32 each] | blob_hashes[32 each] | slots[64 each]
//! ```
//!
//! `block_hashes[i]` is the hash of block `number - 1 - i`. Slots are `(key, value)` pairs
//! in strictly ascending key order, which makes the encoding canonical.
const std = @import("std");

pub const magic = [4]u8{ 'G', 'F', 'P', 'W' };
pub const version: u32 = 1;
pub const header_len: usize = 308;

/// EIP-170 deployed code size limit; the guest's jump-destination map is this large.
pub const max_code_len: usize = 0x6000;
/// Storage slots one frame witness may carry.
pub const max_slots: usize = 1024;
/// BLOCKHASH serves at most the 256 most recent ancestors.
pub const max_block_hashes: usize = 256;
/// Largest frame gas covered by the Lean fixed-capacity memory theorem
/// (`MemCapAnalysis.mainnetMaxGas`).
pub const max_gas: u64 = 538_443_775;

/// One pre-state storage slot, big-endian key and value.
pub const Slot = extern struct {
    key: [32]u8,
    value: [32]u8,
};

pub const DecodeError = error{
    Truncated,
    BadMagic,
    BadVersion,
    GasAboveProvenBound,
    CodeTooLarge,
    TooManySlots,
    TooManyBlockHashes,
    TrailingBytes,
    UnsortedSlots,
};

pub const EncodeError = error{
    BufferTooSmall,
    GasAboveProvenBound,
    CodeTooLarge,
    TooManySlots,
    TooManyBlockHashes,
    UnsortedSlots,
    LengthOverflow,
};

/// Decoded witness. Every slice borrows from the encoded bytes.
pub const Witness = struct {
    gas: u64,
    chain_id: u64 = 1,
    number: u64 = 0,
    timestamp: u64 = 0,
    gas_limit: u64 = 0,
    address: [20]u8 = @splat(0),
    caller: [20]u8 = @splat(0),
    origin: [20]u8 = @splat(0),
    coinbase: [20]u8 = @splat(0),
    value: u256 = 0,
    gas_price: u256 = 0,
    prevrandao: u256 = 0,
    base_fee: u256 = 0,
    blob_base_fee: u256 = 0,
    code: []const u8 = &.{},
    calldata: []const u8 = &.{},
    block_hashes: []const [32]u8 = &.{},
    blob_hashes: []const [32]u8 = &.{},
    slots: []const Slot = &.{},

    /// Bytes `encode` writes for this witness.
    pub fn encodedLen(self: Witness) EncodeError!usize {
        var total: usize = header_len;
        const lengths = [_]usize{
            self.code.len, // Byte buffers, followed by fixed-width arrays.
            self.calldata.len,
            self.block_hashes.len,
            self.blob_hashes.len,
            self.slots.len,
        };
        const widths = [_]usize{ 1, 1, 32, 32, 64 };
        for (lengths, widths) |length, width| {
            const part = std.math.mul(usize, length, width) catch return error.LengthOverflow;
            total = std.math.add(usize, total, part) catch return error.LengthOverflow;
        }
        return total;
    }
};

fn slotsAscend(slots: []const Slot) bool {
    var i: usize = 1;
    while (i < slots.len) : (i += 1) {
        if (std.mem.order(u8, &slots[i - 1].key, &slots[i].key) != .lt) return false;
    }
    return true;
}

fn putWord(out: []u8, offset: usize, value: u256) void {
    std.mem.writeInt(u256, out[offset..][0..32], value, .big);
}

fn putHeader(w: Witness, out: []u8) void {
    @memcpy(out[0..4], &magic);
    std.mem.writeInt(u32, out[4..8], version, .big);
    std.mem.writeInt(u64, out[8..16], w.gas, .big);
    std.mem.writeInt(u64, out[16..24], w.chain_id, .big);
    std.mem.writeInt(u64, out[24..32], w.number, .big);
    std.mem.writeInt(u64, out[32..40], w.timestamp, .big);
    std.mem.writeInt(u64, out[40..48], w.gas_limit, .big);
    @memcpy(out[48..68], &w.address);
    @memcpy(out[68..88], &w.caller);
    @memcpy(out[88..108], &w.origin);
    @memcpy(out[108..128], &w.coinbase);
    putWord(out, 128, w.value);
    putWord(out, 160, w.gas_price);
    putWord(out, 192, w.prevrandao);
    putWord(out, 224, w.base_fee);
    putWord(out, 256, w.blob_base_fee);
    std.mem.writeInt(u32, out[288..292], @intCast(w.code.len), .big);
    std.mem.writeInt(u32, out[292..296], @intCast(w.calldata.len), .big);
    std.mem.writeInt(u32, out[296..300], @intCast(w.block_hashes.len), .big);
    std.mem.writeInt(u32, out[300..304], @intCast(w.blob_hashes.len), .big);
    std.mem.writeInt(u32, out[304..308], @intCast(w.slots.len), .big);
}

/// Encode `w` into `out` and return the number of bytes written.
pub fn encode(w: Witness, out: []u8) EncodeError!usize {
    if (w.gas > max_gas) return error.GasAboveProvenBound;
    if (w.code.len > max_code_len) return error.CodeTooLarge;
    if (w.slots.len > max_slots) return error.TooManySlots;
    if (w.block_hashes.len > max_block_hashes) return error.TooManyBlockHashes;
    if (w.calldata.len > std.math.maxInt(u32)) return error.LengthOverflow;
    if (w.blob_hashes.len > std.math.maxInt(u32) / 32) return error.LengthOverflow;
    if (!slotsAscend(w.slots)) return error.UnsortedSlots;
    const total = try w.encodedLen();
    if (out.len < total) return error.BufferTooSmall;
    putHeader(w, out);
    var at: usize = header_len;
    const parts = [_][]const u8{
        w.code,
        w.calldata,
        std.mem.sliceAsBytes(w.block_hashes),
        std.mem.sliceAsBytes(w.blob_hashes),
        std.mem.sliceAsBytes(w.slots),
    };
    for (parts) |part| {
        @memcpy(out[at..][0..part.len], part);
        at += part.len;
    }
    return total;
}

fn getWord(bytes: []const u8, offset: usize) u256 {
    return std.mem.readInt(u256, bytes[offset..][0..32], .big);
}

const Lengths = struct { code: usize, calldata: usize, block_hashes: usize, blob_hashes: usize, slots: usize };

fn getLengths(bytes: []const u8) DecodeError!Lengths {
    const lengths = Lengths{
        .code = std.mem.readInt(u32, bytes[288..292], .big),
        .calldata = std.mem.readInt(u32, bytes[292..296], .big),
        .block_hashes = std.mem.readInt(u32, bytes[296..300], .big),
        .blob_hashes = std.mem.readInt(u32, bytes[300..304], .big),
        .slots = std.mem.readInt(u32, bytes[304..308], .big),
    };
    if (lengths.code > max_code_len) return error.CodeTooLarge;
    if (lengths.slots > max_slots) return error.TooManySlots;
    if (lengths.block_hashes > max_block_hashes) return error.TooManyBlockHashes;
    // Every count is below 2^32, so this sum cannot overflow a u64.
    const body: u64 = @as(u64, lengths.code) + lengths.calldata +
        32 * (@as(u64, lengths.block_hashes) + lengths.blob_hashes) + 64 * @as(u64, lengths.slots);
    const have: u64 = bytes.len - header_len;
    if (body > have) return error.Truncated;
    if (body < have) return error.TrailingBytes;
    return lengths;
}

/// Decode and validate an encoded witness. The result borrows from `bytes`.
pub fn decode(bytes: []const u8) DecodeError!Witness {
    if (bytes.len < header_len) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.BadMagic;
    if (std.mem.readInt(u32, bytes[4..8], .big) != version) return error.BadVersion;
    const gas = std.mem.readInt(u64, bytes[8..16], .big);
    if (gas > max_gas) return error.GasAboveProvenBound;
    const lengths = try getLengths(bytes);
    var at: usize = header_len;
    const code = bytes[at..][0..lengths.code];
    at += lengths.code;
    const calldata = bytes[at..][0..lengths.calldata];
    at += lengths.calldata;
    const block_hashes = std.mem.bytesAsSlice([32]u8, bytes[at..][0 .. 32 * lengths.block_hashes]);
    at += 32 * lengths.block_hashes;
    const blob_hashes = std.mem.bytesAsSlice([32]u8, bytes[at..][0 .. 32 * lengths.blob_hashes]);
    at += 32 * lengths.blob_hashes;
    const slots = std.mem.bytesAsSlice(Slot, bytes[at..][0 .. 64 * lengths.slots]);
    if (!slotsAscend(slots)) return error.UnsortedSlots;
    return .{
        .gas = gas,
        .chain_id = std.mem.readInt(u64, bytes[16..24], .big),
        .number = std.mem.readInt(u64, bytes[24..32], .big),
        .timestamp = std.mem.readInt(u64, bytes[32..40], .big),
        .gas_limit = std.mem.readInt(u64, bytes[40..48], .big),
        .address = bytes[48..68].*,
        .caller = bytes[68..88].*,
        .origin = bytes[88..108].*,
        .coinbase = bytes[108..128].*,
        .value = getWord(bytes, 128),
        .gas_price = getWord(bytes, 160),
        .prevrandao = getWord(bytes, 192),
        .base_fee = getWord(bytes, 224),
        .blob_base_fee = getWord(bytes, 256),
        .code = code,
        .calldata = calldata,
        .block_hashes = block_hashes,
        .blob_hashes = blob_hashes,
        .slots = slots,
    };
}

test "witness round-trips every field" {
    const slots = [_]Slot{
        .{ .key = @splat(0), .value = @splat(7) },
        .{ .key = @splat(1), .value = @splat(9) },
    };
    const hashes = [_][32]u8{ @splat(0xaa), @splat(0xbb) };
    const blobs = [_][32]u8{@splat(0x01)};
    const original = Witness{
        .gas = 123_456,
        .chain_id = 10,
        .number = 99,
        .timestamp = 1_700_000_000,
        .gas_limit = 30_000_000,
        .address = @splat(0xc0),
        .caller = @splat(0xca),
        .origin = @splat(0x0a),
        .coinbase = @splat(0xcb),
        .value = 5,
        .gas_price = 6,
        .prevrandao = 7,
        .base_fee = 8,
        .blob_base_fee = 9,
        .code = &.{ 0x60, 0x01, 0x00 },
        .calldata = &.{ 0xde, 0xad },
        .block_hashes = &hashes,
        .blob_hashes = &blobs,
        .slots = &slots,
    };
    var buffer: [1024]u8 = undefined;
    const written = try encode(original, &buffer);
    try std.testing.expectEqual(try original.encodedLen(), written);
    const decoded = try decode(buffer[0..written]);
    try std.testing.expectEqual(original.gas, decoded.gas);
    try std.testing.expectEqual(original.chain_id, decoded.chain_id);
    try std.testing.expectEqual(original.number, decoded.number);
    try std.testing.expectEqual(original.timestamp, decoded.timestamp);
    try std.testing.expectEqual(original.gas_limit, decoded.gas_limit);
    try std.testing.expectEqualSlices(u8, &original.address, &decoded.address);
    try std.testing.expectEqualSlices(u8, &original.caller, &decoded.caller);
    try std.testing.expectEqualSlices(u8, &original.origin, &decoded.origin);
    try std.testing.expectEqualSlices(u8, &original.coinbase, &decoded.coinbase);
    try std.testing.expectEqual(original.value, decoded.value);
    try std.testing.expectEqual(original.gas_price, decoded.gas_price);
    try std.testing.expectEqual(original.prevrandao, decoded.prevrandao);
    try std.testing.expectEqual(original.base_fee, decoded.base_fee);
    try std.testing.expectEqual(original.blob_base_fee, decoded.blob_base_fee);
    try std.testing.expectEqualSlices(u8, original.code, decoded.code);
    try std.testing.expectEqualSlices(u8, original.calldata, decoded.calldata);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&hashes), std.mem.sliceAsBytes(decoded.block_hashes));
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&blobs), std.mem.sliceAsBytes(decoded.blob_hashes));
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&slots), std.mem.sliceAsBytes(decoded.slots));
}

test "witness decode rejects malformed input fail-closed" {
    var buffer: [512]u8 = undefined;
    const slots = [_]Slot{.{ .key = @splat(3), .value = @splat(1) }};
    const written = try encode(.{ .gas = 1000, .code = &.{0x00}, .slots = &slots }, &buffer);
    const good = buffer[0..written];
    try std.testing.expectError(error.Truncated, decode(good[0 .. header_len - 1]));
    try std.testing.expectError(error.Truncated, decode(good[0 .. written - 1]));
    try std.testing.expectError(error.TrailingBytes, decode(buffer[0 .. written + 1]));

    var bad: [512]u8 = undefined;
    @memcpy(bad[0..written], good);
    bad[0] = 'X';
    try std.testing.expectError(error.BadMagic, decode(bad[0..written]));
    @memcpy(bad[0..written], good);
    bad[7] = 2;
    try std.testing.expectError(error.BadVersion, decode(bad[0..written]));
    @memcpy(bad[0..written], good);
    std.mem.writeInt(u64, bad[8..16], max_gas + 1, .big);
    try std.testing.expectError(error.GasAboveProvenBound, decode(bad[0..written]));
    @memcpy(bad[0..written], good);
    std.mem.writeInt(u32, bad[288..292], max_code_len + 1, .big);
    try std.testing.expectError(error.CodeTooLarge, decode(bad[0..written]));
}

test "witness rejects duplicate or descending slots" {
    var buffer: [512]u8 = undefined;
    const duplicate = [_]Slot{
        .{ .key = @splat(3), .value = @splat(1) },
        .{ .key = @splat(3), .value = @splat(2) },
    };
    try std.testing.expectError(error.UnsortedSlots, encode(.{ .gas = 1, .slots = &duplicate }, &buffer));
    const ascending = [_]Slot{
        .{ .key = @splat(3), .value = @splat(1) },
        .{ .key = @splat(4), .value = @splat(2) },
    };
    const written = try encode(.{ .gas = 1, .slots = &ascending }, &buffer);
    // Swap the two keys in place: the decoder must notice the descending order.
    buffer[header_len] = 5;
    try std.testing.expectError(error.UnsortedSlots, decode(buffer[0..written]));
}
