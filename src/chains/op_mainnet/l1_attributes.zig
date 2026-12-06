//! L1 attributes deposited transaction and the `L1Block` predeploy (`0x4200...0015`) storage it writes.
//!
//! Owned by the `chains` package module. Sources:
//! - ethereum-optimism/optimism `op-node/rollup/derive/l1_block_info.go` (calldata formats)
//! - `packages/contracts-bedrock/src/L2/L1Block.sol` v1.9.0 (storage writes)
//!
//! | Format  | Selector of                  | Length | Active from                          |
//! |---------|------------------------------|-------:|--------------------------------------|
//! | bedrock | `setL1BlockValues(...)`      |    260 | Bedrock; also the Ecotone activation block |
//! | ecotone | `setL1BlockValuesEcotone()`  |    164 | second Ecotone block                 |
//! | isthmus | `setL1BlockValuesIsthmus()`  |    176 | second Isthmus block                 |
//! | jovian  | `setL1BlockValuesJovian()`   |    178 | second Jovian block                  |
//!
//! `apply` writes the slots exactly as `L1Block.sol` does, so a host without the
//! predeploy bytecode can still feed `L1BlockInfo.tryFetch`. A replay that has the
//! bytecode executes `depositTransaction` through the host instead.

const std = @import("std");
const evm = @import("evm");

const op = evm.chains.op_mainnet;
const optimism = evm.layer2.optimism;
const executor = evm.layer2.executor;

pub const Address = @import("voltaire").Address;
pub const OpFork = op.OpFork;

pub const BEDROCK_SIGNATURE = "setL1BlockValues(uint64,uint64,uint256,bytes32,uint64,bytes32,uint256,uint256)";
pub const ECOTONE_SIGNATURE = "setL1BlockValuesEcotone()";
pub const ISTHMUS_SIGNATURE = "setL1BlockValuesIsthmus()";
pub const JOVIAN_SIGNATURE = "setL1BlockValuesJovian()";

pub const BEDROCK_LEN: usize = 4 + 32 * 8;
pub const ECOTONE_LEN: usize = 4 + 32 * 5;
pub const ISTHMUS_LEN: usize = ECOTONE_LEN + 4 + 8;
pub const JOVIAN_LEN: usize = ISTHMUS_LEN + 2;
pub const MAX_LEN: usize = BEDROCK_LEN;

/// Gas limit of the L1 attributes deposit from Regolith on.
pub const REGOLITH_SYSTEM_TX_GAS: u64 = 1_000_000;
/// Gas limit of the L1 attributes system transaction before Regolith.
pub const BEDROCK_SYSTEM_TX_GAS: u64 = 150_000_000;

/// `L1Block.sol` storage slots.
pub const SLOT_NUMBER_TIMESTAMP: u256 = 0;
pub const SLOT_BASE_FEE: u256 = 1;
pub const SLOT_HASH: u256 = 2;
pub const SLOT_SEQUENCE_AND_SCALARS: u256 = 3;
pub const SLOT_BATCHER_HASH: u256 = 4;
pub const SLOT_L1_FEE_OVERHEAD: u256 = 5;
pub const SLOT_L1_FEE_SCALAR: u256 = 6;
pub const SLOT_BLOB_BASE_FEE: u256 = 7;
pub const SLOT_OPERATOR_AND_DA: u256 = 8;

pub const Error = error{
    /// Calldata length matches no format.
    InvalidLength,
    /// Selector does not match the format the length selects.
    InvalidSelector,
    /// A Bedrock `uint64` argument has non-zero high bytes.
    ValueOutOfRange,
};

pub const Format = enum {
    bedrock,
    ecotone,
    isthmus,
    jovian,

    /// Format of every block of `fork` after its activation block.
    pub fn forFork(fork: OpFork) Format {
        if (fork.isAtLeast(.JOVIAN)) return .jovian;
        if (fork.isAtLeast(.ISTHMUS)) return .isthmus;
        if (fork.isAtLeast(.ECOTONE)) return .ecotone;
        return .bedrock;
    }

    pub fn len(self: Format) usize {
        return switch (self) {
            .bedrock => BEDROCK_LEN,
            .ecotone => ECOTONE_LEN,
            .isthmus => ISTHMUS_LEN,
            .jovian => JOVIAN_LEN,
        };
    }

    pub fn signature(self: Format) []const u8 {
        return switch (self) {
            .bedrock => BEDROCK_SIGNATURE,
            .ecotone => ECOTONE_SIGNATURE,
            .isthmus => ISTHMUS_SIGNATURE,
            .jovian => JOVIAN_SIGNATURE,
        };
    }

    /// First four bytes of `keccak256(signature)`.
    pub fn selector(self: Format) [4]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(self.signature(), &digest, .{});
        return digest[0..4].*;
    }

    fn fromLen(length: usize) ?Format {
        return switch (length) {
            BEDROCK_LEN => .bedrock,
            ECOTONE_LEN => .ecotone,
            ISTHMUS_LEN => .isthmus,
            JOVIAN_LEN => .jovian,
            else => null,
        };
    }
};

/// L1 attributes of one L2 block. A format ignores the fields it does not carry.
pub const L1Attributes = struct {
    number: u64 = 0,
    timestamp: u64 = 0,
    base_fee: u256 = 0,
    hash: [32]u8 = @splat(0),
    sequence_number: u64 = 0,
    batcher_hash: [32]u8 = @splat(0),
    /// Bedrock format only.
    l1_fee_overhead: u256 = 0,
    /// Bedrock format only.
    l1_fee_scalar: u256 = 0,
    /// Ecotone format on.
    blob_base_fee: u256 = 0,
    base_fee_scalar: u32 = 0,
    blob_base_fee_scalar: u32 = 0,
    /// Isthmus format on.
    operator_fee_scalar: u32 = 0,
    operator_fee_constant: u64 = 0,
    /// Jovian format.
    da_footprint_gas_scalar: u16 = 0,
};

pub const Decoded = struct {
    format: Format,
    attributes: L1Attributes,
};

fn writeWord(out: []u8, offset: usize, value: u256) void {
    std.mem.writeInt(u256, out[offset..][0..32], value, .big);
}

fn readWord(data: []const u8, offset: usize) u256 {
    return std.mem.readInt(u256, data[offset..][0..32], .big);
}

fn readWordU64(data: []const u8, offset: usize) Error!u64 {
    return std.math.cast(u64, readWord(data, offset)) orelse error.ValueOutOfRange;
}

fn encodeBedrock(attributes: L1Attributes, out: *[MAX_LEN]u8) void {
    writeWord(out, 4, attributes.number);
    writeWord(out, 36, attributes.timestamp);
    writeWord(out, 68, attributes.base_fee);
    @memcpy(out[100..132], &attributes.hash);
    writeWord(out, 132, attributes.sequence_number);
    @memcpy(out[164..196], &attributes.batcher_hash);
    writeWord(out, 196, attributes.l1_fee_overhead);
    writeWord(out, 228, attributes.l1_fee_scalar);
}

fn encodePacked(format: Format, attributes: L1Attributes, out: *[MAX_LEN]u8) void {
    std.mem.writeInt(u32, out[4..8], attributes.base_fee_scalar, .big);
    std.mem.writeInt(u32, out[8..12], attributes.blob_base_fee_scalar, .big);
    std.mem.writeInt(u64, out[12..20], attributes.sequence_number, .big);
    std.mem.writeInt(u64, out[20..28], attributes.timestamp, .big);
    std.mem.writeInt(u64, out[28..36], attributes.number, .big);
    writeWord(out, 36, attributes.base_fee);
    writeWord(out, 68, attributes.blob_base_fee);
    @memcpy(out[100..132], &attributes.hash);
    @memcpy(out[132..164], &attributes.batcher_hash);
    if (format == .ecotone) return;
    std.mem.writeInt(u32, out[164..168], attributes.operator_fee_scalar, .big);
    std.mem.writeInt(u64, out[168..176], attributes.operator_fee_constant, .big);
    if (format == .isthmus) return;
    std.mem.writeInt(u16, out[176..178], attributes.da_footprint_gas_scalar, .big);
}

/// Calldata of the L1 attributes transaction in `format`; returns the used slice of `out`.
pub fn encode(format: Format, attributes: L1Attributes, out: *[MAX_LEN]u8) []const u8 {
    out.* = @splat(0);
    out[0..4].* = format.selector();
    if (format == .bedrock) encodeBedrock(attributes, out) else encodePacked(format, attributes, out);
    return out[0..format.len()];
}

fn decodeBedrock(data: []const u8) Error!L1Attributes {
    return .{
        .number = try readWordU64(data, 4),
        .timestamp = try readWordU64(data, 36),
        .base_fee = readWord(data, 68),
        .hash = data[100..132].*,
        .sequence_number = try readWordU64(data, 132),
        .batcher_hash = data[164..196].*,
        .l1_fee_overhead = readWord(data, 196),
        .l1_fee_scalar = readWord(data, 228),
    };
}

fn decodePacked(format: Format, data: []const u8) L1Attributes {
    var attributes = L1Attributes{
        .base_fee_scalar = std.mem.readInt(u32, data[4..8], .big),
        .blob_base_fee_scalar = std.mem.readInt(u32, data[8..12], .big),
        .sequence_number = std.mem.readInt(u64, data[12..20], .big),
        .timestamp = std.mem.readInt(u64, data[20..28], .big),
        .number = std.mem.readInt(u64, data[28..36], .big),
        .base_fee = readWord(data, 36),
        .blob_base_fee = readWord(data, 68),
        .hash = data[100..132].*,
        .batcher_hash = data[132..164].*,
    };
    if (format == .ecotone) return attributes;
    attributes.operator_fee_scalar = std.mem.readInt(u32, data[164..168], .big);
    attributes.operator_fee_constant = std.mem.readInt(u64, data[168..176], .big);
    if (format == .isthmus) return attributes;
    attributes.da_footprint_gas_scalar = std.mem.readInt(u16, data[176..178], .big);
    return attributes;
}

/// Decode L1 attributes calldata. The length selects the format (op-node checks the
/// length before the selector).
pub fn decode(calldata: []const u8) Error!Decoded {
    const format = Format.fromLen(calldata.len) orelse return error.InvalidLength;
    if (!std.mem.eql(u8, calldata[0..4], &format.selector())) return error.InvalidSelector;
    const attributes = if (format == .bedrock) try decodeBedrock(calldata) else decodePacked(format, calldata);
    return .{ .format = format, .attributes = attributes };
}

/// Write `decoded` into the `L1Block` slots of `db` as the matching `L1Block.sol` setter does.
/// `db` is duck-typed: `get_storage([20]u8, u256) !u256` and `set_storage([20]u8, u256, u256) !void`.
pub fn apply(db: anytype, decoded: Decoded) !void {
    const address = op.system_contracts.L1_BLOCK.bytes;
    const a = decoded.attributes;
    const number_timestamp = (@as(u256, a.timestamp) << 64) | a.number;
    try db.set_storage(address, SLOT_NUMBER_TIMESTAMP, number_timestamp);
    try db.set_storage(address, SLOT_BASE_FEE, a.base_fee);
    try db.set_storage(address, SLOT_HASH, std.mem.readInt(u256, &a.hash, .big));
    try db.set_storage(address, SLOT_BATCHER_HASH, std.mem.readInt(u256, &a.batcher_hash, .big));
    if (decoded.format == .bedrock) {
        // Solidity updates the packed `sequenceNumber` field and keeps the rest of the slot.
        const packed_slot = try db.get_storage(address, SLOT_SEQUENCE_AND_SCALARS);
        const kept = packed_slot & ~@as(u256, std.math.maxInt(u64));
        try db.set_storage(address, SLOT_SEQUENCE_AND_SCALARS, kept | a.sequence_number);
        try db.set_storage(address, SLOT_L1_FEE_OVERHEAD, a.l1_fee_overhead);
        try db.set_storage(address, SLOT_L1_FEE_SCALAR, a.l1_fee_scalar);
        return;
    }
    const scalars = (@as(u256, a.base_fee_scalar) << 96) | (@as(u256, a.blob_base_fee_scalar) << 64);
    try db.set_storage(address, SLOT_SEQUENCE_AND_SCALARS, scalars | a.sequence_number);
    try db.set_storage(address, SLOT_BLOB_BASE_FEE, a.blob_base_fee);
    if (decoded.format == .ecotone) return;
    const operator = (@as(u256, a.operator_fee_scalar) << 64) | a.operator_fee_constant;
    const da: u256 = if (decoded.format == .jovian) @as(u256, a.da_footprint_gas_scalar) << 96 else 0;
    try db.set_storage(address, SLOT_OPERATOR_AND_DA, da | operator);
}

/// The L1 attributes deposit of a block at `fork`: from the depositor account to
/// `L1Block`, no mint, no value. `source_hash` comes from the derivation pipeline.
pub fn depositTransaction(
    fork: OpFork,
    calldata: []const u8,
    source_hash: [32]u8,
    base_fee: u256,
) executor.Transaction {
    const system = fork.isBefore(.REGOLITH);
    return .{
        .sender = op.system_contracts.DEPOSITOR_ACCOUNT,
        .envelope = &DEPOSIT_ENVELOPE,
        .gas_limit = if (system) BEDROCK_SYSTEM_TX_GAS else REGOLITH_SYSTEM_TX_GAS,
        .base_fee = base_fee,
        .to = op.system_contracts.L1_BLOCK,
        .input = calldata,
        .is_call = true,
        .deposit = optimism.DepositTransactionParts.deposit(source_hash, null, system),
    };
}

/// Type byte of a deposit envelope. The executor reads only the type of a deposit.
pub const DEPOSIT_ENVELOPE = [_]u8{optimism.constants.DEPOSIT_TRANSACTION_TYPE};

const testing = std.testing;

/// Input of transaction 0 of OP Mainnet block 147,200,612.
const REAL_JOVIAN_HEX = "3db6be2b0000146b000f79c500000000000000020000000069800e2b000000000173cca2" ++
    "00000000000000000000000000000000000000000000000000000000069be2ee" ++
    "0000000000000000000000000000000000000000000000000000000000592a64" ++
    "fa3d4ed5dfbe5a0c2e66c62c2f4ad038e9296d3bfc442bdd32f8fcbd985a29f7" ++
    "0000000000000000000000006887246668a3b87f54deb3b94ba47a6f63f32985" ++
    "0000000000000000000000000190";

test "selectors are the keccak of the op-node signatures" {
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x5d, 0x8e, 0xb9 }, &Format.bedrock.selector());
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x0a, 0x5e, 0x20 }, &Format.ecotone.selector());
    try testing.expectEqualSlices(u8, &.{ 0x09, 0x89, 0x99, 0xbe }, &Format.isthmus.selector());
    try testing.expectEqualSlices(u8, &.{ 0x3d, 0xb6, 0xbe, 0x2b }, &Format.jovian.selector());
    try testing.expectEqual(@as(usize, 260), Format.bedrock.len());
    try testing.expectEqual(@as(usize, 164), Format.ecotone.len());
    try testing.expectEqual(@as(usize, 176), Format.isthmus.len());
    try testing.expectEqual(@as(usize, 178), Format.jovian.len());
    try testing.expectEqual(Format.bedrock, Format.forFork(.CANYON));
    try testing.expectEqual(Format.ecotone, Format.forFork(.HOLOCENE));
    try testing.expectEqual(Format.isthmus, Format.forFork(.ISTHMUS));
    try testing.expectEqual(Format.jovian, Format.forFork(.JOVIAN));
}

test "real OP Mainnet L1 attributes transaction decodes, re-encodes, and writes the real slots" {
    var raw: [JOVIAN_LEN]u8 = undefined;
    const calldata = try std.fmt.hexToBytes(&raw, REAL_JOVIAN_HEX);
    const decoded = try decode(calldata);
    try testing.expectEqual(Format.jovian, decoded.format);
    const a = decoded.attributes;
    try testing.expectEqual(@as(u64, 24_366_242), a.number);
    try testing.expectEqual(@as(u64, 0x69800e2b), a.timestamp);
    try testing.expectEqual(@as(u256, 110_879_470), a.base_fee);
    try testing.expectEqual(@as(u256, 5_843_556), a.blob_base_fee);
    try testing.expectEqual(@as(u32, 5_227), a.base_fee_scalar);
    try testing.expectEqual(@as(u32, 1_014_213), a.blob_base_fee_scalar);
    try testing.expectEqual(@as(u64, 2), a.sequence_number);
    try testing.expectEqual(@as(u16, 400), a.da_footprint_gas_scalar);
    try testing.expectEqualSlices(u8, &op.system_contracts.MAINNET_L1.genesis_batcher.bytes, a.batcher_hash[12..]);

    var out: [MAX_LEN]u8 = undefined;
    try testing.expectEqualSlices(u8, calldata, encode(.jovian, a, &out));

    var db = evm.Database.init(testing.allocator);
    defer db.deinit();
    const l1_block = op.system_contracts.L1_BLOCK.bytes;
    try apply(&db, decoded);
    // eth_getStorageAt(L1Block, slot, 0x8c61a64) on https://mainnet.optimism.io.
    try testing.expectEqual(@as(u256, 0x69800e2b000000000173cca2), try db.get_storage(l1_block, 0));
    try testing.expectEqual(@as(u256, 0x69be2ee), try db.get_storage(l1_block, 1));
    try testing.expectEqual(
        @as(u256, 0xfa3d4ed5dfbe5a0c2e66c62c2f4ad038e9296d3bfc442bdd32f8fcbd985a29f7),
        try db.get_storage(l1_block, 2),
    );
    try testing.expectEqual(@as(u256, 0x146b000f79c50000000000000002), try db.get_storage(l1_block, 3));
    try testing.expectEqual(@as(u256, 0x6887246668a3b87f54deb3b94ba47a6f63f32985), try db.get_storage(l1_block, 4));
    try testing.expectEqual(@as(u256, 0x592a64), try db.get_storage(l1_block, 7));
    try testing.expectEqual(@as(u256, 0x190 << 96), try db.get_storage(l1_block, 8));

    const info = try optimism.L1BlockInfo.tryFetch(evm.Database, &db, 147_200_612, .JOVIAN);
    try testing.expectEqual(@as(u256, 110_879_470), info.l1_base_fee);
    try testing.expectEqual(@as(u256, 5_227), info.l1_base_fee_scalar);
    try testing.expectEqual(@as(u256, 1_014_213), info.l1_blob_base_fee_scalar.?);
    try testing.expectEqual(@as(u16, 400), info.da_footprint_gas_scalar.?);
    try testing.expectEqual(@as(u256, 0), info.operator_fee_scalar.?);
}

test "every format round-trips and feeds L1BlockInfo.tryFetch" {
    const attributes = L1Attributes{
        .number = 19_000_000,
        .timestamp = 1_710_000_000,
        .base_fee = 30_000_000_000,
        .hash = @splat(0xaa),
        .sequence_number = 5,
        .batcher_hash = @splat(0xbb),
        .l1_fee_overhead = 188,
        .l1_fee_scalar = 684_000,
        .blob_base_fee = 7,
        .base_fee_scalar = 1_368,
        .blob_base_fee_scalar = 810_949,
        .operator_fee_scalar = 77,
        .operator_fee_constant = 9_999,
        .da_footprint_gas_scalar = 400,
    };
    const forks = [_]OpFork{ .REGOLITH, .ECOTONE, .ISTHMUS, .JOVIAN };
    for (forks) |fork| {
        const format = Format.forFork(fork);
        var out: [MAX_LEN]u8 = undefined;
        const calldata = encode(format, attributes, &out);
        try testing.expectEqual(format.len(), calldata.len);
        const decoded = try decode(calldata);
        try testing.expectEqual(format, decoded.format);
        var again: [MAX_LEN]u8 = undefined;
        try testing.expectEqualSlices(u8, calldata, encode(format, decoded.attributes, &again));

        var db = evm.Database.init(testing.allocator);
        defer db.deinit();
        try apply(&db, decoded);
        const spec = @import("precompiles.zig").opSpecId(fork);
        const info = try optimism.L1BlockInfo.tryFetch(evm.Database, &db, 1, spec);
        try testing.expectEqual(@as(u256, 30_000_000_000), info.l1_base_fee);
        if (format == .bedrock) {
            try testing.expectEqual(@as(u256, 684_000), info.l1_base_fee_scalar);
            try testing.expectEqual(@as(u256, 188), info.l1_fee_overhead.?);
        } else {
            try testing.expectEqual(@as(u256, 1_368), info.l1_base_fee_scalar);
            try testing.expectEqual(@as(u256, 810_949), info.l1_blob_base_fee_scalar.?);
        }
        if (fork.isAtLeast(.ISTHMUS)) {
            try testing.expectEqual(@as(u256, 77), info.operator_fee_scalar.?);
            try testing.expectEqual(@as(u256, 9_999), info.operator_fee_constant.?);
        }
        if (fork.isAtLeast(.JOVIAN)) try testing.expectEqual(@as(u16, 400), info.da_footprint_gas_scalar.?);
    }
}

test "Bedrock setter keeps the Ecotone scalars packed beside sequenceNumber" {
    var db = evm.Database.init(testing.allocator);
    defer db.deinit();
    const l1_block = op.system_contracts.L1_BLOCK.bytes;
    try db.set_storage(l1_block, SLOT_SEQUENCE_AND_SCALARS, (@as(u256, 1_368) << 96) | (@as(u256, 9) << 64) | 3);
    try apply(&db, .{ .format = .bedrock, .attributes = .{ .sequence_number = 7 } });
    const slot = try db.get_storage(l1_block, SLOT_SEQUENCE_AND_SCALARS);
    try testing.expectEqual((@as(u256, 1_368) << 96) | (@as(u256, 9) << 64) | 7, slot);
}

test "decode rejects wrong lengths, selectors, and out-of-range Bedrock words" {
    var out: [MAX_LEN]u8 = undefined;
    const calldata = encode(.ecotone, .{}, &out);
    try testing.expectError(error.InvalidLength, decode(calldata[0 .. calldata.len - 1]));
    try testing.expectError(error.InvalidLength, decode(&.{}));
    var wrong = out;
    wrong[0] ^= 0xff;
    try testing.expectError(error.InvalidSelector, decode(wrong[0..ECOTONE_LEN]));
    var bedrock: [MAX_LEN]u8 = undefined;
    _ = encode(.bedrock, .{}, &bedrock);
    bedrock[4] = 1;
    try testing.expectError(error.ValueOutOfRange, decode(&bedrock));
}

test "depositTransaction targets L1Block from the depositor account" {
    var out: [MAX_LEN]u8 = undefined;
    const calldata = encode(.jovian, .{}, &out);
    const jovian = depositTransaction(.JOVIAN, calldata, @splat(0x11), 20_141);
    try testing.expect(jovian.sender.equals(op.system_contracts.DEPOSITOR_ACCOUNT));
    try testing.expect(jovian.to.?.equals(op.system_contracts.L1_BLOCK));
    try testing.expectEqual(REGOLITH_SYSTEM_TX_GAS, jovian.gas_limit);
    try testing.expect(!jovian.deposit.?.is_system_transaction);
    try testing.expect(jovian.deposit.?.mint == null);
    const bedrock = depositTransaction(.BEDROCK, calldata, @splat(0x11), 1);
    try testing.expect(bedrock.deposit.?.is_system_transaction);
    try testing.expectEqual(BEDROCK_SYSTEM_TX_GAS, bedrock.gas_limit);
}
