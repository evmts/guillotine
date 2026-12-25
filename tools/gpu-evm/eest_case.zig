//! One variant of a state test in the types of the engine.
const std = @import("std");
const types = @import("types.zig");
const diff = @import("diff.zig");
const json = @import("eest_json.zig");
const root = @import("eest_root.zig");

const Allocator = std.mem.Allocator;
const Status = types.Status;

/// Why the engine cannot judge a case. The check needs the signed envelope, and the input of the
/// engine is a decoded transaction with a recovered sender.
pub const Outside = enum { signature, chain_id };

/// What the fixture says about the result.
pub const Expect = struct {
    /// For an invalid transaction: the reasons that the fixture allows. Null for a valid one.
    invalid: ?[]const Status = null,
    succeeded: ?bool = null,
    gas_used: ?u64 = null,
    logs: types.Hash,
    root: types.Hash,
    /// Normalized. Null when the fixture has only the root.
    state: ?[]const types.Account = null,
};

pub const Case = struct {
    fork: types.Fork,
    block: types.Block,
    /// The normalized pre-state.
    accounts: []const types.Account,
    tx: types.Transaction,
    expect: Expect,
    outside: ?Outside = null,

    /// The engine must refuse the transaction types that it does not implement.
    pub fn mustRefuse(self: *const Case) bool {
        return self.tx.kind == .blob or self.tx.kind == .set_code;
    }
};

/// Converts one variant. Everything lives in `arena` or in the parsed file.
pub fn build(arena: Allocator, source: *const json.Test, fork: types.Fork, post: *const json.Post) !Case {
    const receipt = post.receipt orelse json.Post.Receipt{};
    const names = try exceptions(arena, post.expectException);
    return .{
        .fork = fork,
        .block = try block(arena, source, fork),
        .accounts = try diff.normalize(arena, source.pre.items),
        .tx = try transaction(arena, &source.transaction, post),
        .expect = .{
            .invalid = names.reasons,
            .succeeded = receipt.status,
            .gas_used = if (receipt.cumulativeGasUsed) |gas| try cast(u64, gas) else null,
            .logs = post.logs.bytes,
            .root = post.hash.bytes,
            .state = if (post.state) |state| try diff.normalize(arena, state.items) else null,
        },
        .outside = names.outside,
    };
}

fn cast(comptime T: type, quantity: json.Quantity) error{Overflow}!T {
    return std.math.cast(T, quantity.value) orelse error.Overflow;
}

fn optional(quantity: ?json.Quantity) u256 {
    return if (quantity) |q| q.value else 0;
}

fn block(arena: Allocator, source: *const json.Test, fork: types.Fork) !types.Block {
    const env = &source.env;
    const number = try cast(u64, env.currentNumber);
    const excess = optional(env.currentExcessBlobGas);
    const fee = blobBaseFee(excess, updateFraction(source.config, fork)) orelse return error.Overflow;
    return .{
        .coinbase = env.currentCoinbase.bytes,
        .number = number,
        .timestamp = try cast(u64, env.currentTimestamp),
        .gas_limit = try cast(u64, env.currentGasLimit),
        .base_fee = std.math.cast(u128, optional(env.currentBaseFee)) orelse return error.Overflow,
        .blob_base_fee = std.math.cast(u128, fee) orelse return error.Overflow,
        .prevrandao = optional(env.currentRandom),
        .chain_id = try cast(u64, source.config.chainid),
        .hashes = try blockHashes(arena, number),
    };
}

/// The state-test convention: the hash of block n is the keccak256 of its decimal number.
fn blockHashes(arena: Allocator, number: u64) ![]const types.Hash {
    const out = try arena.alloc(types.Hash, @intCast(@min(number, 256)));
    for (out, 1..) |*hash, back| {
        var text: [20]u8 = undefined;
        hash.* = root.keccak(try std.fmt.bufPrint(&text, "{d}", .{number - back}));
    }
    return out;
}

fn updateFraction(config: json.Config, fork: types.Fork) u256 {
    const standard: u256 = if (fork == .cancun) 3338477 else 5007716;
    const schedule = config.blobSchedule orelse return standard;
    const blob = switch (fork) {
        .cancun => schedule.Cancun,
        .prague => schedule.Prague,
        .osaka => schedule.Osaka,
    } orelse return standard;
    return blob.baseFeeUpdateFraction.value;
}

/// `fake_exponential(1, excess, fraction)` of EIP-4844, or null when it leaves 256 bits.
fn blobBaseFee(excess: u256, fraction: u256) ?u256 {
    if (fraction == 0) return null;
    var i: u256 = 1;
    var sum: u256 = 0;
    var term = fraction;
    while (term > 0) : (i += 1) {
        sum = std.math.add(u256, sum, term) catch return null;
        const product = std.math.mul(u256, term, excess) catch return null;
        const divisor = std.math.mul(u256, fraction, i) catch return null;
        term = product / divisor;
    }
    return sum / fraction;
}

fn transaction(arena: Allocator, source: *const json.Template, post: *const json.Post) !types.Transaction {
    const at = post.indexes;
    if (at.data >= source.data.len or at.gas >= source.gasLimit.len or at.value >= source.value.len) {
        return error.BadIndex;
    }
    const kind = try kindOf(post.txbytes.bytes);
    const priced = kind == .legacy or kind == .access_list;
    const fee = (if (priced) source.gasPrice else source.maxFeePerGas) orelse return error.MissingFee;
    const tip = (if (priced) source.gasPrice else source.maxPriorityFeePerGas) orelse return error.MissingFee;
    return .{
        .kind = kind,
        .from = source.sender.bytes,
        .to = source.to.address,
        .nonce = try cast(u64, source.nonce),
        .gas_limit = try cast(u64, source.gasLimit[at.gas]),
        .max_fee = fee.value,
        .priority_fee = tip.value,
        .value = source.value[at.value].value,
        .data = source.data[at.data].bytes,
        .access_list = if (kind == .legacy) &.{} else try accessList(arena, source, at.data),
    };
}

/// EIP-2718: a first byte below 0xc0 is the type, anything else starts a legacy transaction.
fn kindOf(envelope: []const u8) !types.Kind {
    if (envelope.len == 0) return error.EmptyEnvelope;
    return switch (envelope[0]) {
        1 => .access_list,
        2 => .dynamic_fee,
        3 => .blob,
        4 => .set_code,
        0xc0...0xff => .legacy,
        else => error.UnknownType,
    };
}

fn accessList(arena: Allocator, source: *const json.Template, index: usize) ![]const types.Access {
    const lists = source.accessLists orelse return &.{};
    if (index >= lists.len) return error.BadIndex;
    const entries = lists[index] orelse return &.{};
    const out = try arena.alloc(types.Access, entries.len);
    for (entries, out) |entry, *access| {
        const keys = try arena.alloc(u256, entry.storageKeys.len);
        for (entry.storageKeys, keys) |key, *word| word.* = key.value;
        access.* = .{ .address = entry.address.bytes, .keys = keys };
    }
    return out;
}

const Rule = union(enum) {
    reason: Status,
    outside: Outside,
    /// A rule of a transaction type that the engine refuses as a whole.
    refused,
};

const rules = std.StaticStringMap(Rule).initComptime(.{
    .{ "INSUFFICIENT_ACCOUNT_FUNDS", Rule{ .reason = .bad_balance } },
    .{ "GASLIMIT_PRICE_PRODUCT_OVERFLOW", Rule{ .reason = .bad_balance } },
    .{ "INTRINSIC_GAS_TOO_LOW", Rule{ .reason = .bad_intrinsic } },
    .{ "INTRINSIC_GAS_BELOW_FLOOR_GAS_COST", Rule{ .reason = .bad_intrinsic } },
    .{ "INSUFFICIENT_MAX_FEE_PER_GAS", Rule{ .reason = .bad_fee } },
    .{ "PRIORITY_GREATER_THAN_MAX_FEE_PER_GAS", Rule{ .reason = .bad_tip } },
    .{ "NONCE_MISMATCH_TOO_LOW", Rule{ .reason = .bad_nonce } },
    .{ "NONCE_MISMATCH_TOO_HIGH", Rule{ .reason = .bad_nonce } },
    .{ "NONCE_IS_MAX", Rule{ .reason = .bad_nonce_max } },
    .{ "SENDER_NOT_EOA", Rule{ .reason = .bad_sender } },
    .{ "GAS_LIMIT_EXCEEDS_MAXIMUM", Rule{ .reason = .bad_gas_cap } },
    .{ "GAS_ALLOWANCE_EXCEEDED", Rule{ .reason = .bad_block_gas } },
    .{ "INITCODE_SIZE_EXCEEDED", Rule{ .reason = .bad_initcode } },
    .{ "INVALID_SIGNATURE_VRS", Rule{ .outside = .signature } },
    .{ "INVALID_CHAINID", Rule{ .outside = .chain_id } },
    .{ "INSUFFICIENT_MAX_FEE_PER_BLOB_GAS", Rule.refused },
    .{ "TYPE_3_TX_INVALID_BLOB_VERSIONED_HASH", Rule.refused },
    .{ "TYPE_3_TX_ZERO_BLOBS", Rule.refused },
    .{ "TYPE_3_TX_MAX_BLOB_GAS_ALLOWANCE_EXCEEDED", Rule.refused },
    .{ "TYPE_3_TX_BLOB_COUNT_EXCEEDED", Rule.refused },
    .{ "TYPE_3_TX_CONTRACT_CREATION", Rule.refused },
    .{ "TYPE_4_TX_CONTRACT_CREATION", Rule.refused },
    .{ "TYPE_4_EMPTY_AUTHORIZATION_LIST", Rule.refused },
    .{ "TYPE_4_TX_PRE_FORK", Rule.refused },
});

const Names = struct { reasons: ?[]const Status = null, outside: ?Outside = null };

/// Reads "TransactionException.A|TransactionException.B". A name without a rule is an error.
fn exceptions(arena: Allocator, expected: ?[]const u8) !Names {
    const text = expected orelse return .{};
    var reasons: std.ArrayList(Status) = .empty;
    var out: Names = .{};
    var names = std.mem.splitScalar(u8, text, '|');
    while (names.next()) |full| {
        const prefix = "TransactionException.";
        if (!std.mem.startsWith(u8, full, prefix)) return error.UnknownException;
        switch (rules.get(full[prefix.len..]) orelse return error.UnknownException) {
            .reason => |reason| try reasons.append(arena, reason),
            .outside => |why| out.outside = why,
            .refused => {},
        }
    }
    out.reasons = reasons.items;
    return out;
}

const testing = std.testing;

test "exception names become reasons" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const both = "TransactionException.INSUFFICIENT_ACCOUNT_FUNDS|TransactionException.INTRINSIC_GAS_TOO_LOW";
    try testing.expectEqualSlices(Status, &.{ .bad_balance, .bad_intrinsic }, (try exceptions(arena, both)).reasons.?);
    try testing.expectEqual(null, (try exceptions(arena, null)).reasons);
    const signature = try exceptions(arena, "TransactionException.INVALID_SIGNATURE_VRS");
    try testing.expectEqual(@as(?Outside, .signature), signature.outside);
    try testing.expectError(error.UnknownException, exceptions(arena, "TransactionException.NEW"));
    try testing.expectError(error.UnknownException, exceptions(arena, "INVALID_CHAINID"));
}

test "blob base fee and block hashes follow the fixture conventions" {
    try testing.expectEqual(@as(?u256, 1), blobBaseFee(0, 3338477));
    // Examples of EIP-4844: 2314057 is the last excess with a fee of 1, 10 * 1024 * 1024 gives 23.
    try testing.expectEqual(@as(?u256, 1), blobBaseFee(2314057, 3338477));
    try testing.expectEqual(@as(?u256, 2), blobBaseFee(2314058, 3338477));
    try testing.expectEqual(@as(?u256, 23), blobBaseFee(10 * 1024 * 1024, 3338477));
    try testing.expectEqual(@as(?u256, null), blobBaseFee(std.math.maxInt(u256), 3338477));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const hashes = try blockHashes(arena_state.allocator(), 2);
    try testing.expectEqual(@as(usize, 2), hashes.len);
    try testing.expectEqual(root.keccak("1"), hashes[0]);
    try testing.expectEqual(root.keccak("0"), hashes[1]);
    try testing.expectEqual(@as(usize, 256), (try blockHashes(arena_state.allocator(), 1 << 60)).len);
}

test "a fixture becomes a transaction with its block and state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try json.parse(arena, json.sample);
    const source = &file.map.values()[0];
    const item = try build(arena, source, .osaka, &source.post.osaka[0]);
    try testing.expectEqual(types.Kind.access_list, item.tx.kind);
    try testing.expectEqual(@as(u256, 10), item.tx.max_fee);
    try testing.expectEqual(@as(u64, 100_000), item.tx.gas_limit);
    try testing.expectEqualSlices(u8, &.{0xab}, item.tx.data);
    try testing.expectEqual(@as(u256, 5), item.tx.access_list[0].keys[0]);
    try testing.expectEqual(@as(u64, 5), item.block.chain_id);
    try testing.expectEqual(@as(u128, 7), item.block.base_fee);
    try testing.expectEqualSlices(Status, &.{.bad_nonce_max}, item.expect.invalid.?);
    var wrong = source.post.osaka[0];
    wrong.indexes.data = 2;
    try testing.expectError(error.BadIndex, build(arena, source, .osaka, &wrong));
}
