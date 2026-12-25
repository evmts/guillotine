//! Parser for the official Ethereum state tests (state_tests/**/*.json). The files are untrusted
//! input: every number, length and index is checked and a bad file gives an error.
const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Options = std.json.ParseOptions;
const Token = std.json.Token;

/// One test: a pre-state, a block and a transaction with several variants.
pub const Test = struct {
    env: Env,
    pre: Accounts,
    transaction: Template,
    post: Posts,
    config: Config = .{},
};

pub const Env = struct {
    currentCoinbase: Fixed(20),
    currentGasLimit: Quantity,
    currentNumber: Quantity,
    currentTimestamp: Quantity,
    currentRandom: ?Quantity = null,
    currentBaseFee: ?Quantity = null,
    currentExcessBlobGas: ?Quantity = null,
};

/// The transaction. A post entry picks one element of `data`, `gasLimit` and `value`.
pub const Template = struct {
    nonce: Quantity,
    gasPrice: ?Quantity = null,
    maxFeePerGas: ?Quantity = null,
    maxPriorityFeePerGas: ?Quantity = null,
    gasLimit: []const Quantity,
    to: Recipient,
    value: []const Quantity,
    data: []const Bytes,
    sender: Fixed(20),
    /// One optional list per element of `data`.
    accessLists: ?[]const ?[]const Entry = null,

    pub const Entry = struct { address: Fixed(20), storageKeys: []const Quantity };
};

pub const Config = struct {
    chainid: Quantity = .{ .value = 1 },
    blobSchedule: ?Schedule = null,
};

/// Blob parameters of the forks that the engine knows.
pub const Schedule = struct {
    Cancun: ?Blob = null,
    Prague: ?Blob = null,
    Osaka: ?Blob = null,

    pub const Blob = struct { baseFeeUpdateFraction: Quantity };
};

/// The expected result of one variant.
pub const Post = struct {
    hash: Fixed(32),
    logs: Fixed(32),
    txbytes: Bytes,
    indexes: struct { data: usize, gas: usize, value: usize },
    state: ?Accounts = null,
    expectException: ?[]const u8 = null,
    receipt: ?Receipt = null,

    pub const Receipt = struct { status: ?bool = null, cumulativeGasUsed: ?Quantity = null };
};

/// The results for the forks that the engine knows.
pub const Posts = struct {
    cancun: []const Post = &.{},
    prague: []const Post = &.{},
    osaka: []const Post = &.{},

    pub fn of(self: Posts, fork: types.Fork) []const Post {
        return switch (fork) {
            .cancun => self.cancun,
            .prague => self.prague,
            .osaka => self.osaka,
        };
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: Options) !Posts {
        var out: Posts = .{};
        if (.object_begin != try source.next()) return error.UnexpectedToken;
        while (try nextKey(allocator, source)) |key| {
            const place = if (std.mem.eql(u8, key, "Cancun"))
                &out.cancun
            else if (std.mem.eql(u8, key, "Prague"))
                &out.prague
            else if (std.mem.eql(u8, key, "Osaka"))
                &out.osaka
            else {
                try source.skipValue();
                continue;
            };
            place.* = try std.json.innerParse([]const Post, allocator, source, options);
        }
        return out;
    }
};

/// The next key of an object, or null at its end.
fn nextKey(allocator: Allocator, source: anytype) !?[]const u8 {
    return switch (try source.nextAlloc(allocator, .alloc_if_needed)) {
        .object_end => null,
        inline .string, .allocated_string => |key| key,
        else => error.UnexpectedToken,
    };
}

fn nextText(allocator: Allocator, source: anytype) ![]const u8 {
    return switch (try source.nextAlloc(allocator, .alloc_if_needed)) {
        inline .string, .allocated_string => |text| text,
        else => error.UnexpectedToken,
    };
}

fn digits(text: []const u8) ![]const u8 {
    if (text.len < 2 or text[0] != '0' or text[1] != 'x') return error.InvalidCharacter;
    return text[2..];
}

fn parseNumber(text: []const u8) !u256 {
    const hex = std.mem.trimStart(u8, try digits(text), "0");
    if (hex.len == 0) return 0;
    if (hex.len > 64) return error.Overflow;
    return std.fmt.parseInt(u256, hex, 16);
}

fn parseBytes(allocator: Allocator, text: []const u8) ![]u8 {
    const hex = try digits(text);
    if (hex.len % 2 != 0) return error.LengthMismatch;
    const out = try allocator.alloc(u8, hex.len / 2);
    decodeHex(out, hex) catch return error.InvalidCharacter;
    return out;
}

/// Decodes 2 * out.len digits.
fn decodeHex(out: []u8, hex: []const u8) !void {
    for (out, 0..) |*byte, i| {
        const high = nibble[hex[2 * i]];
        const low = nibble[hex[2 * i + 1]];
        if (high | low > 15) return error.InvalidCharacter;
        byte.* = high << 4 | low;
    }
}

const nibble: [256]u8 = table: {
    var out: [256]u8 = @splat(0xff);
    for ("0123456789", 0..) |c, i| out[c] = i;
    for ("abcdef", "ABCDEF", 10..) |low, high, i| {
        out[low] = i;
        out[high] = i;
    }
    break :table out;
};

/// A hexadecimal number of up to 256 bits.
pub const Quantity = struct {
    value: u256,

    pub fn jsonParse(allocator: Allocator, source: anytype, _: Options) !Quantity {
        return .{ .value = try parseNumber(try nextText(allocator, source)) };
    }
};

/// Exactly `n` bytes.
pub fn Fixed(comptime n: usize) type {
    return struct {
        bytes: [n]u8,

        const Self = @This();

        fn of(text: []const u8) !Self {
            const hex = try digits(text);
            if (hex.len != 2 * n) return error.LengthMismatch;
            var out: Self = undefined;
            decodeHex(&out.bytes, hex) catch return error.InvalidCharacter;
            return out;
        }

        pub fn jsonParse(allocator: Allocator, source: anytype, _: Options) !Self {
            return of(try nextText(allocator, source));
        }
    };
}

pub const Bytes = struct {
    bytes: []const u8,

    pub fn jsonParse(allocator: Allocator, source: anytype, _: Options) !Bytes {
        return .{ .bytes = try parseBytes(allocator, try nextText(allocator, source)) };
    }
};

/// An address, or the empty string for a contract creation.
pub const Recipient = struct {
    address: ?types.Address,

    pub fn jsonParse(allocator: Allocator, source: anytype, _: Options) !Recipient {
        const text = try nextText(allocator, source);
        if (text.len == 0) return .{ .address = null };
        return .{ .address = (try Fixed(20).of(text)).bytes };
    }
};

/// An object of accounts by address.
pub const Accounts = struct {
    items: []const types.Account,

    const Fields = struct { nonce: Quantity, balance: Quantity, code: Bytes, storage: Storage };

    pub fn jsonParse(allocator: Allocator, source: anytype, options: Options) !Accounts {
        var out: std.ArrayList(types.Account) = .empty;
        if (.object_begin != try source.next()) return error.UnexpectedToken;
        while (try nextKey(allocator, source)) |key| {
            const address = try Fixed(20).of(key);
            const fields = try std.json.innerParse(Fields, allocator, source, options);
            try out.append(allocator, .{
                .address = address.bytes,
                .nonce = std.math.cast(u64, fields.nonce.value) orelse return error.Overflow,
                .balance = fields.balance.value,
                .code = fields.code.bytes,
                .storage = fields.storage.slots,
            });
        }
        return .{ .items = out.items };
    }
};

const Storage = struct {
    slots: []const types.Slot,

    pub fn jsonParse(allocator: Allocator, source: anytype, _: Options) !Storage {
        var out: std.ArrayList(types.Slot) = .empty;
        if (.object_begin != try source.next()) return error.UnexpectedToken;
        while (try nextKey(allocator, source)) |key| {
            const value = try parseNumber(try nextText(allocator, source));
            try out.append(allocator, .{ .key = try parseNumber(key), .value = value });
        }
        return .{ .slots = out.items };
    }
};

/// The tests of one file by name. Everything lives in `arena` or points into `text`.
pub fn parse(arena: Allocator, text: []const u8) !std.json.ArrayHashMap(Test) {
    return std.json.parseFromSliceLeaky(std.json.ArrayHashMap(Test), arena, text, .{
        .ignore_unknown_fields = true,
    });
}

const testing = std.testing;

/// A small file for the unit tests.
pub const sample =
    \\{"tests/a.py::one[fork_Osaka]": {
    \\ "env": {"currentCoinbase": "0x2adc25665018aa1fe0e6bc666dac8fc2697ff9ba", "currentGasLimit": "0x07270e00",
    \\  "currentNumber": "0x01", "currentTimestamp": "0x03e8", "currentBaseFee": "0x07", "currentDifficulty": "0x00"},
    \\ "pre": {"0x43e6f595ac8e8c6e584c7a2d9949a6bfae8c4287": {"nonce": "0x01", "balance": "0x00",
    \\  "code": "0x600160005500", "storage": {"0x01": "0xff"}}},
    \\ "transaction": {"nonce": "0x00", "gasPrice": "0x0a", "gasLimit": ["0x0186a0"], "to": "", "value": ["0x00"],
    \\  "data": ["0x", "0xAb"], "sender": "0xc0f6dc9e5836f54caadbf59cc69346c508e1992b",
    \\  "accessLists": [null, [{"address": "0x43e6f595ac8e8c6e584c7a2d9949a6bfae8c4287", "storageKeys": ["0x05"]}]]},
    \\ "post": {"Amsterdam": [{"skipped": [1, {}]}], "Osaka": [{
    \\  "hash": "0x7d2b9aab793f618eeb1773120fd525386b788a3947bd47ec6a7cfea9e51d1b6d",
    \\  "logs": "0x1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347", "txbytes": "0x01",
    \\  "indexes": {"data": 1, "gas": 0, "value": 0}, "expectException": "TransactionException.NONCE_IS_MAX"}]},
    \\ "config": {"chainid": "0x05", "blobSchedule": {"Osaka": {"max": "0x09", "baseFeeUpdateFraction": "0x4c6964"}}}
    \\}}
;

test "a fixture parses into typed fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const file = try parse(arena_state.allocator(), sample);
    const case = file.map.values()[0];
    try testing.expectEqual(@as(u256, 0x3e8), case.env.currentTimestamp.value);
    try testing.expectEqual(null, case.transaction.to.address);
    try testing.expectEqualSlices(u8, &.{0xab}, case.transaction.data[1].bytes);
    try testing.expectEqual(@as(u256, 5), case.transaction.accessLists.?[1].?[0].storageKeys[0].value);
    try testing.expectEqual(@as(u256, 255), case.pre.items[0].storage[0].value);
    try testing.expectEqual(@as(u8, 0x43), case.pre.items[0].address[0]);
    try testing.expectEqual(@as(usize, 1), case.post.of(.osaka).len);
    try testing.expectEqual(@as(usize, 0), case.post.of(.prague).len);
    try testing.expect(std.mem.endsWith(u8, case.post.osaka[0].expectException.?, ".NONCE_IS_MAX"));
    try testing.expectEqual(@as(u256, 5), case.config.chainid.value);
    try testing.expectEqual(@as(u256, 0x4c6964), case.config.blobSchedule.?.Osaka.?.baseFeeUpdateFraction.value);
}

test "bad hex is an error, not a wrong value" {
    try testing.expectError(error.InvalidCharacter, parseNumber("12"));
    try testing.expectError(error.InvalidCharacter, parseNumber("0x1g"));
    try testing.expectError(error.Overflow, parseNumber("0x1" ++ &@as([64]u8, @splat(48))));
    try testing.expectError(error.LengthMismatch, parseBytes(testing.allocator, "0x123"));
    try testing.expectError(error.LengthMismatch, Fixed(20).of("0x12"));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..3000) |_| {
        const text = try arena.dupe(u8, sample);
        for (0..1 + r.uintLessThan(u32, 3)) |_| text[r.uintLessThan(usize, text.len)] = r.intRangeAtMost(u8, 32, 126);
        const end = if (r.boolean()) text.len else r.uintLessThan(usize, text.len);
        if (parse(arena, text[0..end])) |file| {
            try testing.expect(file.map.count() <= 2);
        } else |_| {}
        _ = arena_state.reset(.retain_capacity);
    }
}
