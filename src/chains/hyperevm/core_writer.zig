//! CoreWriter system contract (`0x3333...3333`): bytecode, event, and raw action codec.
//!
//! Sources:
//! - `eth_getCode(0x3333...3333)` on `rpc.hyperliquid.xyz/evm`, byte-identical to
//!   `COREWRITER_CODE` in nanoreth `src/node/evm/executor.rs` (installed at block 7,578,300).
//! - Hyperliquid docs, "Interacting with HyperCore": "It burns ~25,000 gas before emitting a
//!   log to be processed by HyperCore as an action."; action encoding "Byte 1: Encoding
//!   version. Currently, only version `1` is supported. Bytes 2-4: Action ID ... big-endian
//!   unsigned integer. Remaining bytes: Action encoding ... the raw ABI encoding of a sequence
//!   of Solidity types"; and the action ID table (IDs 1-13 and 15-17).
//!
//! The EVM side is ordinary bytecode: `sendRawAction(bytes)` never validates its argument and
//! emits `RawAction(address indexed user, bytes data)` for any input. HyperCore decides later
//! whether the action applies. `decodeAction` models that HyperCore-side classification with
//! strict Solidity `abi.decode` rules; it is not an EVM consensus rule.

const std = @import("std");
const primitives = @import("voltaire");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
pub const ADDRESS: Address = system_contracts.CORE_WRITER_ADDRESS;

/// Deployed CoreWriter runtime bytecode (solc 0.8.28).
pub const RUNTIME_CODE = system_contracts.hexBytes(
    "608060405234801561000f575f5ffd5b5060043610610029575f3560e01c806317938e131461002d575b5f5ffd5b" ++
        "61004760048036038101906100429190610123565b610049565b005b5f5f90505b6101908110156100655780" ++
        "8060010191505061004e565b503373ffffffffffffffffffffffffffffffffffffffff167f8c7f585fb295f7" ++
        "eb1e6aeb8fba61b23a4fe60beda405f0045073b185c74412e383836040516100ae9291906101c8565b604051" ++
        "80910390a25050565b5f5ffd5b5f5ffd5b5f5ffd5b5f5ffd5b5f5ffd5b5f5f83601f8401126100e3576100e2" ++
        "6100c2565b5b8235905067ffffffffffffffff811115610100576100ff6100c6565b5b602083019150836001" ++
        "82028301111561011c5761011b6100ca565b5b9250929050565b5f5f60208385031215610139576101386100" ++
        "ba565b5b5f83013567ffffffffffffffff811115610156576101556100be565b5b610162858286016100ce56" ++
        "5b92509250509250929050565b5f82825260208201905092915050565b828183375f83830152505050565b5f" ++
        "601f19601f8301169050919050565b5f6101a7838561016e565b93506101b483858461017e565b6101bd8361" ++
        "018c565b840190509392505050565b5f6020820190508181035f8301526101e181848661019c565b90509392" ++
        "50505056fea2646970667358221220f01517e1fbaff8af4bd72cb063cccecbacbb00b07354eea7dd52265d35" ++
        "5474fb64736f6c634300081c0033",
);

/// `bytes4(keccak256("sendRawAction(bytes)"))`.
pub const SEND_RAW_ACTION_SELECTOR = [4]u8{ 0x17, 0x93, 0x8e, 0x13 };
/// `keccak256("RawAction(address,bytes)")`.
pub const RAW_ACTION_TOPIC: u256 = 0x8c7f585fb295f7eb1e6aeb8fba61b23a4fe60beda405f0045073b185c74412e3;
/// The only supported action encoding version.
pub const ENCODING_VERSION: u8 = 1;
/// Version byte plus 3-byte big-endian action ID.
pub const HEADER_LEN: usize = 4;

pub const Tif = enum(u8) { alo = 1, gtc = 2, ioc = 3 };
pub const FinalizeVariant = enum(u8) { create = 1, first_storage_slot = 2, custom_storage_slot = 3 };
pub const BorrowLendOperation = enum(u8) { supply = 0, withdraw = 1 };
pub const Abstraction = enum(u8) { disabled = 1, unified_account = 2, portfolio_margin = 3 };
pub const OutcomeOperation = enum(u8) { split_outcome = 0, merge_outcome = 1, merge_question = 2, negate_outcome = 3 };

/// Documented CoreWriter action IDs (ID 14 is unassigned).
pub const ActionId = enum(u24) {
    limit_order = 1,
    vault_transfer = 2,
    token_delegate = 3,
    staking_deposit = 4,
    staking_withdraw = 5,
    spot_send = 6,
    usd_class_transfer = 7,
    finalize_evm_contract = 8,
    add_api_wallet = 9,
    cancel_order_by_oid = 10,
    cancel_order_by_cloid = 11,
    approve_builder_fee = 12,
    send_asset = 13,
    borrow_lend_operation = 15,
    set_abstraction = 16,
    outcome_operation = 17,

    pub fn fromInt(id: u24) ?ActionId {
        inline for (@typeInfo(ActionId).@"enum".field_values) |value| {
            if (id == value) return @fromBackingInt(@intCast(value));
        }
        return null;
    }
};

/// One decoded HyperCore action. Field order is the documented ABI order.
pub const Action = union(ActionId) {
    limit_order: struct { asset: u32, is_buy: bool, limit_px: u64, sz: u64, reduce_only: bool, tif: Tif, cloid: u128 },
    vault_transfer: struct { vault: Address, is_deposit: bool, usd: u64 },
    token_delegate: struct { validator: Address, wei: u64, is_undelegate: bool },
    staking_deposit: struct { wei: u64 },
    staking_withdraw: struct { wei: u64 },
    spot_send: struct { destination: Address, token: u64, wei: u64 },
    usd_class_transfer: struct { ntl: u64, to_perp: bool },
    finalize_evm_contract: struct { token: u64, variant: FinalizeVariant, create_nonce: u64 },
    add_api_wallet: struct { wallet: Address, name: []const u8 },
    cancel_order_by_oid: struct { asset: u32, oid: u64 },
    cancel_order_by_cloid: struct { asset: u32, cloid: u128 },
    approve_builder_fee: struct { max_fee_rate: u64, builder: Address },
    send_asset: struct {
        destination: Address,
        sub_account: Address,
        source_dex: u32,
        destination_dex: u32,
        token: u64,
        wei: u64,
    },
    borrow_lend_operation: struct { operation: BorrowLendOperation, token: u64, wei: u64 },
    set_abstraction: struct { user: Address, abstraction: Abstraction },
    outcome_operation: struct { operation: OutcomeOperation, question: u32, outcome: u32, wei: u64 },
};

pub const ActionError = error{
    ActionTooShort,
    UnsupportedVersion,
    UnknownActionId,
    PayloadTooShort,
    ValueOutOfRange,
    InvalidOffset,
    BufferTooSmall,
};

fn word(payload: []const u8, index: usize) ActionError!u256 {
    const start = std.math.mul(usize, index, 32) catch return error.PayloadTooShort;
    const end = std.math.add(usize, start, 32) catch return error.PayloadTooShort;
    if (end > payload.len) return error.PayloadTooShort;
    return std.mem.readInt(u256, payload[start..][0..32], .big);
}

fn decodeField(comptime T: type, value: u256) ActionError!T {
    if (T == Address) {
        if (value >> 160 != 0) return error.ValueOutOfRange;
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        return .{ .bytes = bytes[12..32].* };
    }
    if (T == bool) {
        if (value > 1) return error.ValueOutOfRange;
        return value == 1;
    }
    switch (@typeInfo(T)) {
        .int => return std.math.cast(T, value) orelse error.ValueOutOfRange,
        .@"enum" => {
            const raw = std.math.cast(u8, value) orelse return error.ValueOutOfRange;
            return std.enums.fromInt(T, raw) orelse error.ValueOutOfRange;
        },
        else => @compileError("unsupported CoreWriter action field type"),
    }
}

fn encodeField(value: anytype) u256 {
    const T = @TypeOf(value);
    if (T == Address) return std.mem.readInt(u160, &value.bytes, .big);
    if (T == bool) return @intFromBool(value);
    return switch (@typeInfo(T)) {
        .int => value,
        .@"enum" => @backingInt(value),
        else => @compileError("unsupported CoreWriter action field type"),
    };
}

fn decodeStatic(comptime T: type, payload: []const u8) ActionError!T {
    var out: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types, 0..) |name, Field, i| {
        @field(out, name) = try decodeField(Field, try word(payload, i));
    }
    return out;
}

fn decodeApiWallet(payload: []const u8) ActionError!@FieldType(Action, "add_api_wallet") {
    const wallet = try decodeField(Address, try word(payload, 0));
    const offset = std.math.cast(usize, try word(payload, 1)) orelse return error.InvalidOffset;
    if (offset % 32 != 0 or offset < 64) return error.InvalidOffset;
    const len = std.math.cast(usize, try word(payload, offset / 32)) orelse return error.PayloadTooShort;
    const start = offset + 32;
    const end = std.math.add(usize, start, len) catch return error.PayloadTooShort;
    if (end > payload.len) return error.PayloadTooShort;
    return .{ .wallet = wallet, .name = payload[start..end] };
}

/// Decode the `data` argument of `sendRawAction`. `add_api_wallet.name` borrows from `data`.
pub fn decodeAction(data: []const u8) ActionError!Action {
    if (data.len < HEADER_LEN) return error.ActionTooShort;
    if (data[0] != ENCODING_VERSION) return error.UnsupportedVersion;
    const id = ActionId.fromInt(std.mem.readInt(u24, data[1..4], .big)) orelse return error.UnknownActionId;
    const payload = data[HEADER_LEN..];
    switch (id) {
        .add_api_wallet => return .{ .add_api_wallet = try decodeApiWallet(payload) },
        inline else => |tag| {
            const Payload = @FieldType(Action, @tagName(tag));
            return @unionInit(Action, @tagName(tag), try decodeStatic(Payload, payload));
        },
    }
}

fn putWord(out: []u8, index: usize, value: u256) ActionError!void {
    const end = (index + 1) * 32;
    if (end > out.len) return error.BufferTooSmall;
    std.mem.writeInt(u256, out[index * 32 ..][0..32], value, .big);
}

fn encodeStatic(value: anytype, out: []u8) ActionError!usize {
    const names = @typeInfo(@TypeOf(value)).@"struct".field_names;
    inline for (names, 0..) |name, i| try putWord(out, i, encodeField(@field(value, name)));
    return names.len * 32;
}

fn encodeApiWallet(value: @FieldType(Action, "add_api_wallet"), out: []u8) ActionError!usize {
    const padded = std.mem.alignForward(usize, value.name.len, 32);
    const total = 96 + padded;
    if (total > out.len) return error.BufferTooSmall;
    try putWord(out, 0, encodeField(value.wallet));
    try putWord(out, 1, 64);
    try putWord(out, 2, value.name.len);
    @memset(out[96..total], 0);
    @memcpy(out[96..][0..value.name.len], value.name);
    return total;
}

/// Encode `action` as `sendRawAction` data (version, action ID, ABI payload) into `out`.
pub fn encodeAction(action: Action, out: []u8) ActionError![]u8 {
    if (out.len < HEADER_LEN) return error.BufferTooSmall;
    out[0] = ENCODING_VERSION;
    std.mem.writeInt(u24, out[1..4], @backingInt(std.meta.activeTag(action)), .big);
    const body = out[HEADER_LEN..];
    const len = switch (action) {
        .add_api_wallet => |value| try encodeApiWallet(value, body),
        inline else => |value| try encodeStatic(value, body),
    };
    return out[0 .. HEADER_LEN + len];
}

/// Encode `sendRawAction(bytes)` calldata for `data` into `out`.
pub fn encodeSendRawAction(data: []const u8, out: []u8) ActionError![]u8 {
    const padded = std.mem.alignForward(usize, data.len, 32);
    const total = 4 + 64 + padded;
    if (total > out.len) return error.BufferTooSmall;
    @memcpy(out[0..4], &SEND_RAW_ACTION_SELECTOR);
    std.mem.writeInt(u256, out[4..36], 32, .big);
    std.mem.writeInt(u256, out[36..68], data.len, .big);
    @memset(out[68..total], 0);
    @memcpy(out[68..][0..data.len], data);
    return out[0..total];
}

/// A `RawAction` event emitted by CoreWriter. `data` borrows from the log.
pub const RawAction = struct {
    user: Address,
    data: []const u8,
};

/// Parse a CoreWriter `RawAction(address indexed user, bytes data)` log. Returns null when the
/// log is not a well-formed `RawAction` event.
pub fn parseRawActionLog(emitter: Address, topics: []const u256, log_data: []const u8) ?RawAction {
    if (!emitter.equals(ADDRESS)) return null;
    if (topics.len != 2 or topics[0] != RAW_ACTION_TOPIC) return null;
    if (topics[1] >> 160 != 0 or log_data.len < 64) return null;
    if (std.mem.readInt(u256, log_data[0..32], .big) != 32) return null;
    const len = std.math.cast(usize, std.mem.readInt(u256, log_data[32..64], .big)) orelse return null;
    if (len > log_data.len - 64) return null;
    var user: [32]u8 = undefined;
    std.mem.writeInt(u256, &user, topics[1], .big);
    return .{ .user = .{ .bytes = user[12..32].* }, .data = log_data[64..][0..len] };
}

const testing = std.testing;

test "HyperEvm CoreWriter selector, topic, and bytecode are self-consistent" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash("sendRawAction(bytes)", &digest, .{});
    try testing.expectEqualSlices(u8, &SEND_RAW_ACTION_SELECTOR, digest[0..4]);
    std.crypto.hash.sha3.Keccak256.hash("RawAction(address,bytes)", &digest, .{});
    try testing.expectEqual(RAW_ACTION_TOPIC, std.mem.readInt(u256, &digest, .big));
    try testing.expectEqual(@as(usize, 544), RUNTIME_CODE.len);
    try testing.expect(std.mem.indexOf(u8, &RUNTIME_CODE, &digest) != null);
    try testing.expect(std.mem.indexOf(u8, &RUNTIME_CODE, &SEND_RAW_ACTION_SELECTOR) != null);
    try testing.expect(ActionId.fromInt(14) == null);
    try testing.expectEqual(ActionId.outcome_operation, ActionId.fromInt(17).?);
}

test "HyperEvm CoreWriter decodes the documented USD class transfer example" {
    // Docs `CoreWriterCaller.sendUsdClassTransfer`: data[0]=0x01, data[1..3]=0x000007, abi(ntl, toPerp).
    var data: [68]u8 = @splat(0);
    data[0] = 0x01;
    data[3] = 0x07;
    std.mem.writeInt(u256, data[4..36], 1_000_000, .big);
    data[67] = 1;
    const action = try decodeAction(&data);
    try testing.expectEqual(@as(u64, 1_000_000), action.usd_class_transfer.ntl);
    try testing.expect(action.usd_class_transfer.to_perp);

    var buf: [256]u8 = undefined;
    try testing.expectEqualSlices(u8, &data, try encodeAction(action, &buf));
}

test "HyperEvm CoreWriter rejects malformed actions" {
    var data: [68]u8 = @splat(0);
    data[0] = 0x01;
    data[3] = 0x07;
    try testing.expectError(error.ActionTooShort, decodeAction(data[0..3]));
    try testing.expectError(error.PayloadTooShort, decodeAction(data[0..67]));
    data[67] = 2;
    try testing.expectError(error.ValueOutOfRange, decodeAction(&data));
    data[67] = 0;
    data[4] = 1;
    try testing.expectError(error.ValueOutOfRange, decodeAction(&data));
    data[4] = 0;
    data[0] = 2;
    try testing.expectError(error.UnsupportedVersion, decodeAction(&data));
    data[0] = 1;
    data[3] = 14;
    try testing.expectError(error.UnknownActionId, decodeAction(&data));
}

test "HyperEvm CoreWriter roundtrips every action kind including add API wallet" {
    const user = Address.fromU256(0xA11CE);
    const actions = [_]Action{
        .{ .limit_order = .{
            .asset = 3,
            .is_buy = true,
            .limit_px = 3_750_000_000_000,
            .sz = 100_000_000,
            .reduce_only = false,
            .tif = .gtc,
            .cloid = 0,
        } },
        .{ .vault_transfer = .{ .vault = user, .is_deposit = true, .usd = 5_000_000 } },
        .{ .token_delegate = .{ .validator = user, .wei = 7, .is_undelegate = false } },
        .{ .staking_deposit = .{ .wei = 1 } },
        .{ .staking_withdraw = .{ .wei = 2 } },
        .{ .spot_send = .{ .destination = user, .token = 150, .wei = 9 } },
        .{ .finalize_evm_contract = .{ .token = 200, .variant = .create, .create_nonce = 4 } },
        .{ .add_api_wallet = .{ .wallet = user, .name = "guillotine-bot" } },
        .{ .cancel_order_by_oid = .{ .asset = 1, .oid = 99 } },
        .{ .cancel_order_by_cloid = .{ .asset = 1, .cloid = std.math.maxInt(u128) } },
        .{ .approve_builder_fee = .{ .max_fee_rate = 10, .builder = user } },
        .{ .send_asset = .{
            .destination = user,
            .sub_account = primitives.ZERO_ADDRESS,
            .source_dex = 0,
            .destination_dex = std.math.maxInt(u32),
            .token = 0,
            .wei = 1,
        } },
        .{ .borrow_lend_operation = .{ .operation = .withdraw, .token = 0, .wei = 3 } },
        .{ .set_abstraction = .{ .user = user, .abstraction = .portfolio_margin } },
        .{ .outcome_operation = .{ .operation = .negate_outcome, .question = 1, .outcome = 2, .wei = 3 } },
    };
    var buf: [512]u8 = undefined;
    for (actions) |action| {
        const encoded = try encodeAction(action, &buf);
        try testing.expectEqualDeep(action, try decodeAction(encoded));
    }
    try testing.expectError(error.BufferTooSmall, encodeAction(actions[0], buf[0..100]));
}

test "HyperEvm CoreWriter calldata and RawAction log codec" {
    const data = [_]u8{ 0x01, 0x00, 0x00, 0x04, 0xAA };
    var buf: [128]u8 = undefined;
    const calldata = try encodeSendRawAction(&data, &buf);
    try testing.expectEqual(@as(usize, 100), calldata.len);
    try testing.expectEqualSlices(u8, &SEND_RAW_ACTION_SELECTOR, calldata[0..4]);

    // The event data is `abi.encode(bytes)`: the calldata without its selector.
    const user = Address.fromU256(0xB0B);
    const topics = [_]u256{ RAW_ACTION_TOPIC, 0xB0B };
    const parsed = parseRawActionLog(ADDRESS, &topics, calldata[4..]).?;
    try testing.expect(parsed.user.equals(user));
    try testing.expectEqualSlices(u8, &data, parsed.data);
    try testing.expect(parseRawActionLog(user, &topics, calldata[4..]) == null);
    try testing.expect(parseRawActionLog(ADDRESS, topics[0..1], calldata[4..]) == null);
    try testing.expect(parseRawActionLog(ADDRESS, &topics, calldata[4..40]) == null);
}
