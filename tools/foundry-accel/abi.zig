//! Solidity ABI support for the Foundry accelerator: parameter types parsed from
//! artifact JSON, random value generation, calldata encoding and formatting.
//!
//! Supported parameter types are the elementary types (`uintN`, `intN`,
//! `address`, `bool`, `bytesN`), `bytes`, `string`, and one-dimensional arrays of
//! elementary types. Tuples and nested arrays return `error.UnsupportedType`.
const std = @import("std");

pub const Error = error{UnsupportedType};

/// An elementary type. `bits` is the width of the value: 160 for `address`, 1
/// for `bool`, `8 * N` for `bytesN`.
pub const Scalar = struct {
    kind: Kind,
    bits: u16,

    pub const Kind = enum { uint, int, address, boolean, fixed_bytes };

    pub fn mask(self: Scalar) u256 {
        if (self.bits >= 256) return std.math.maxInt(u256);
        return (@as(u256, 1) << @intCast(self.bits)) - 1;
    }

    /// The 32-byte ABI word of a raw `bits`-wide value.
    pub fn word(self: Scalar, raw: u256) u256 {
        const value = raw & self.mask();
        return switch (self.kind) {
            .uint, .address, .boolean => value,
            .fixed_bytes => if (self.bits >= 256) value else value << @intCast(256 - self.bits),
            .int => blk: {
                if (self.bits >= 256) break :blk value;
                const negative = (value >> @intCast(self.bits - 1)) & 1 == 1;
                break :blk if (negative) value | ~self.mask() else value;
            },
        };
    }
};

pub const Param = union(enum) {
    scalar: Scalar,
    bytes,
    string,
    dynamic_array: Scalar,
    fixed_array: struct { elem: Scalar, len: u32 },
};

/// A generated argument. Words hold the raw `bits`-wide pattern of a scalar.
pub const Value = union(enum) {
    word: u256,
    blob: []u8,
    words: []u256,
};

pub const max_fixed_array_len = 32;
pub const max_dynamic_array_len = 8;
pub const max_blob_len = 96;

fn parseWidth(text: []const u8, default: u16, step: u16, max: u16) Error!u16 {
    if (text.len == 0) return default;
    const n = std.fmt.parseInt(u16, text, 10) catch return error.UnsupportedType;
    if (n == 0 or n > max or n % step != 0) return error.UnsupportedType;
    return n;
}

fn parseScalar(text: []const u8) Error!Scalar {
    if (std.mem.eql(u8, text, "address")) return .{ .kind = .address, .bits = 160 };
    if (std.mem.eql(u8, text, "bool")) return .{ .kind = .boolean, .bits = 1 };
    if (std.mem.startsWith(u8, text, "uint")) {
        return .{ .kind = .uint, .bits = try parseWidth(text[4..], 256, 8, 256) };
    }
    if (std.mem.startsWith(u8, text, "int")) {
        return .{ .kind = .int, .bits = try parseWidth(text[3..], 256, 8, 256) };
    }
    if (std.mem.startsWith(u8, text, "bytes") and text.len > 5) {
        return .{ .kind = .fixed_bytes, .bits = 8 * try parseWidth(text[5..], 0, 1, 32) };
    }
    return error.UnsupportedType;
}

/// Parse an ABI JSON `type` string such as `uint256`, `bytes` or `address[3]`.
pub fn parseParam(text: []const u8) Error!Param {
    if (std.mem.eql(u8, text, "bytes")) return .bytes;
    if (std.mem.eql(u8, text, "string")) return .string;
    if (!std.mem.endsWith(u8, text, "]")) return .{ .scalar = try parseScalar(text) };
    const open = std.mem.lastIndexOfScalar(u8, text, '[') orelse return error.UnsupportedType;
    const elem = try parseScalar(text[0..open]);
    const inner = text[open + 1 .. text.len - 1];
    if (inner.len == 0) return .{ .dynamic_array = elem };
    const len = std.fmt.parseInt(u32, inner, 10) catch return error.UnsupportedType;
    if (len == 0 or len > max_fixed_array_len) return error.UnsupportedType;
    return .{ .fixed_array = .{ .elem = elem, .len = len } };
}

/// The 4-byte selector of a canonical signature such as `transfer(address,uint256)`.
pub fn selector(signature: []const u8) [4]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(signature, &digest, .{});
    return digest[0..4].*;
}

/// A random raw value of `scalar`. Mixes boundary values, small values, values
/// of a random bit length and uniform values; addresses are drawn from `hints`
/// one time in four so that calls reach accounts the test already knows.
pub fn randomWord(rng: std.Random, scalar: Scalar, hints: []const u256) u256 {
    const mask = scalar.mask();
    switch (scalar.kind) {
        .boolean => return @intFromBool(rng.boolean()),
        .address => if (hints.len != 0 and rng.uintLessThan(u8, 4) == 0) {
            return hints[rng.uintLessThan(usize, hints.len)] & mask;
        },
        .uint, .int, .fixed_bytes => {},
    }
    const uniform = rng.int(u256) & mask;
    return switch (rng.uintLessThan(u8, 10)) {
        0 => switch (rng.uintLessThan(u8, 6)) {
            0 => 0,
            1 => 1,
            2 => 2 & mask,
            3 => mask,
            4 => mask - 1,
            else => (mask >> 1) + 1,
        },
        1, 2, 3 => rng.int(u16) & mask,
        4, 5, 6 => blk: {
            const width = rng.intRangeAtMost(u16, 1, scalar.bits);
            break :blk uniform & ((Scalar{ .kind = .uint, .bits = width }).mask());
        },
        else => uniform,
    };
}

fn randomWords(allocator: std.mem.Allocator, rng: std.Random, elem: Scalar, len: usize, hints: []const u256) ![]u256 {
    const words = try allocator.alloc(u256, len);
    for (words) |*w| w.* = randomWord(rng, elem, hints);
    return words;
}

/// Random arguments for `params`, allocated in `allocator` (an arena).
pub fn generate(allocator: std.mem.Allocator, rng: std.Random, params: []const Param, hints: []const u256) ![]Value {
    const values = try allocator.alloc(Value, params.len);
    for (params, values) |param, *value| {
        value.* = switch (param) {
            .scalar => |scalar| .{ .word = randomWord(rng, scalar, hints) },
            .bytes, .string => blk: {
                const blob = try allocator.alloc(u8, rng.uintAtMost(usize, max_blob_len));
                if (param == .bytes) rng.bytes(blob) else for (blob) |*c| {
                    c.* = "abcdefghijklmnopqrstuvwxyz0123456789 _-"[rng.uintLessThan(usize, 39)];
                }
                break :blk .{ .blob = blob };
            },
            .dynamic_array => |elem| .{
                .words = try randomWords(allocator, rng, elem, rng.uintAtMost(usize, max_dynamic_array_len), hints),
            },
            .fixed_array => |array| .{ .words = try randomWords(allocator, rng, array.elem, array.len, hints) },
        };
    }
    return values;
}

fn appendWord(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u256) !void {
    var buffer: [32]u8 = undefined;
    std.mem.writeInt(u256, &buffer, value, .big);
    try out.appendSlice(allocator, &buffer);
}

fn headWords(param: Param) usize {
    return switch (param) {
        .fixed_array => |array| array.len,
        else => 1,
    };
}

/// Replace `out` with `selector ++ abi.encode(values)`.
pub fn encodeCall(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    sel: [4]u8,
    params: []const Param,
    values: []const Value,
) !void {
    out.clearRetainingCapacity();
    try out.appendSlice(allocator, &sel);
    var head: usize = 0;
    for (params) |param| head += 32 * headWords(param);
    var tail: std.ArrayList(u8) = .empty;
    defer tail.deinit(allocator);
    for (params, values) |param, value| switch (param) {
        .scalar => |scalar| try appendWord(out, allocator, scalar.word(value.word)),
        .fixed_array => |array| for (value.words) |raw| try appendWord(out, allocator, array.elem.word(raw)),
        .bytes, .string => {
            try appendWord(out, allocator, head + tail.items.len);
            try appendWord(&tail, allocator, value.blob.len);
            try tail.appendSlice(allocator, value.blob);
            const padding = (32 - value.blob.len % 32) % 32;
            try tail.appendNTimes(allocator, 0, padding);
        },
        .dynamic_array => |elem| {
            try appendWord(out, allocator, head + tail.items.len);
            try appendWord(&tail, allocator, value.words.len);
            for (value.words) |raw| try appendWord(&tail, allocator, elem.word(raw));
        },
    };
    try out.appendSlice(allocator, tail.items);
}

fn formatScalar(writer: *std.Io.Writer, scalar: Scalar, raw: u256) !void {
    const value = raw & scalar.mask();
    switch (scalar.kind) {
        .uint => try writer.print("{d}", .{value}),
        .int => try writer.print("{d}", .{@as(i256, @bitCast(scalar.word(value)))}),
        .boolean => try writer.writeAll(if (value != 0) "true" else "false"),
        .address => try writer.print("0x{x:0>40}", .{value}),
        .fixed_bytes => {
            try writer.writeAll("0x");
            var buffer: [32]u8 = undefined;
            std.mem.writeInt(u256, &buffer, value, .big);
            for (buffer[32 - scalar.bits / 8 ..]) |byte| try writer.print("{x:0>2}", .{byte});
        },
    }
}

fn formatWords(writer: *std.Io.Writer, elem: Scalar, words: []const u256) !void {
    try writer.writeAll("[");
    for (words, 0..) |raw, index| {
        if (index != 0) try writer.writeAll(", ");
        try formatScalar(writer, elem, raw);
    }
    try writer.writeAll("]");
}

/// Write `values` as a comma-separated argument list, for counterexamples.
pub fn formatArgs(writer: *std.Io.Writer, params: []const Param, values: []const Value) !void {
    for (params, values, 0..) |param, value, index| {
        if (index != 0) try writer.writeAll(", ");
        switch (param) {
            .scalar => |scalar| try formatScalar(writer, scalar, value.word),
            .bytes => {
                try writer.writeAll("0x");
                for (value.blob) |byte| try writer.print("{x:0>2}", .{byte});
            },
            .string => try writer.print("\"{s}\"", .{value.blob}),
            .dynamic_array => |elem| try formatWords(writer, elem, value.words),
            .fixed_array => |array| try formatWords(writer, array.elem, value.words),
        }
    }
}

test "parseParam accepts elementary types, bytes, string and flat arrays" {
    try std.testing.expectEqual(Param{ .scalar = .{ .kind = .uint, .bits = 256 } }, try parseParam("uint256"));
    try std.testing.expectEqual(Param{ .scalar = .{ .kind = .int, .bits = 64 } }, try parseParam("int64"));
    try std.testing.expectEqual(Param{ .scalar = .{ .kind = .fixed_bytes, .bits = 32 } }, try parseParam("bytes4"));
    try std.testing.expectEqual(Param.bytes, try parseParam("bytes"));
    try std.testing.expectEqual(Param.string, try parseParam("string"));
    const addresses = Param{ .dynamic_array = .{ .kind = .address, .bits = 160 } };
    try std.testing.expectEqual(addresses, try parseParam("address[]"));
    const fixed = try parseParam("bool[3]");
    try std.testing.expectEqual(@as(u32, 3), fixed.fixed_array.len);
}

test "parseParam rejects tuples, nested arrays and malformed widths" {
    const rejected = [_][]const u8{
        "tuple",   "tuple[]", "uint256[][]", "uint7",    "uint512",
        "bytes33", "bytes0",  "uint8[0]",    "function",
    };
    for (rejected) |text| {
        try std.testing.expectError(error.UnsupportedType, parseParam(text));
    }
}

test "selector matches the known ERC-20 transfer selector" {
    try std.testing.expectEqualSlices(u8, &.{ 0xa9, 0x05, 0x9c, 0xbb }, &selector("transfer(address,uint256)"));
}

test "Scalar.word sign-extends ints and left-aligns fixed bytes" {
    const int8 = Scalar{ .kind = .int, .bits = 8 };
    try std.testing.expectEqual(std.math.maxInt(u256), int8.word(0xff));
    try std.testing.expectEqual(@as(u256, 0x7f), int8.word(0x7f));
    const bytes2 = Scalar{ .kind = .fixed_bytes, .bits = 16 };
    try std.testing.expectEqual(@as(u256, 0xabcd) << 240, bytes2.word(0xabcd));
}

test "encodeCall lays out static heads and dynamic tails" {
    const allocator = std.testing.allocator;
    const params = [_]Param{ try parseParam("uint8"), .bytes, try parseParam("uint256[]"), try parseParam("bool[2]") };
    var blob = [_]u8{ 0xde, 0xad };
    var list = [_]u256{ 7, 9 };
    var flags = [_]u256{ 1, 0 };
    const values = [_]Value{ .{ .word = 5 }, .{ .blob = &blob }, .{ .words = &list }, .{ .words = &flags } };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try encodeCall(allocator, &out, .{ 1, 2, 3, 4 }, &params, &values);
    const words = [_]u256{ 5, 0xa0, 0xe0, 1, 0, 2, @as(u256, 0xdead) << 240, 2, 7, 9 };
    try std.testing.expectEqual(4 + 32 * words.len, out.items.len);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, out.items[0..4]);
    for (words, 0..) |expected, index| {
        const actual = std.mem.readInt(u256, out.items[4 + 32 * index ..][0..32], .big);
        try std.testing.expectEqual(expected, actual);
    }
}

test "randomWord stays inside the scalar width" {
    var prng = std.Random.DefaultPrng.init(7);
    const scalars = [_]Scalar{
        .{ .kind = .uint, .bits = 8 },
        .{ .kind = .int, .bits = 64 },
        .{ .kind = .address, .bits = 160 },
    };
    for (scalars) |scalar| {
        for (0..2000) |_| try std.testing.expect(randomWord(prng.random(), scalar, &.{0x1234}) <= scalar.mask());
    }
}

test "formatArgs prints signed ints, addresses and arrays" {
    const params = [_]Param{ try parseParam("int8"), try parseParam("address"), try parseParam("uint16[]"), .string };
    var list = [_]u256{ 1, 2 };
    var text = "hi".*;
    const values = [_]Value{ .{ .word = 0xff }, .{ .word = 0xbeef }, .{ .words = &list }, .{ .blob = &text } };
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try formatArgs(&out.writer, &params, &values);
    try std.testing.expectEqualStrings(
        "-1, 0x000000000000000000000000000000000000beef, [1, 2], \"hi\"",
        out.written(),
    );
}
