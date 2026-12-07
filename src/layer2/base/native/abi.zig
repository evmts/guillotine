//! Calldata decoding for Base native precompiles with alloy's validating decoder semantics
//! (`abi_decode_validate`, non-strict). Mirrors needlefish `src/execution/evm/native_abi.zig`.

const std = @import("std");

pub const DecodeFailure = union(enum) { overrun, type_check, offset: [32]u8, short };

pub const Kind = enum {
    address,
    uint64,
    bool,
    enumeration,
    address_array,
    uint64_array,
    bytes32,
    uint256,
    uint8,
    bytes4,
    uint48,
    uint16,
    string,
    bytes,
    enumeration_array,
    uint256_array,
    bytes_array,

    pub fn isDynamic(kind: Kind) bool {
        return kind.isArray() or kind == .string or kind == .bytes or kind == .bytes_array;
    }

    pub fn isArray(kind: Kind) bool {
        return switch (kind) {
            .address_array, .uint64_array, .enumeration_array, .uint256_array => true,
            else => false,
        };
    }
};

pub const ARGUMENTS_MAX = 8;

pub const Array = struct {
    words: []const u8,

    pub fn count(array: Array) u32 {
        return @intCast(array.words.len / 32);
    }

    pub fn word(array: Array, index: u32) *const [32]u8 {
        return array.words[@as(usize, index) * 32 ..][0..32];
    }

    pub fn uint64(array: Array, index: u32) u64 {
        return std.mem.readInt(u64, array.word(index)[24..32], .big);
    }
};

const zero_word: [32]u8 = @splat(0);

pub const Arguments = struct {
    words: [ARGUMENTS_MAX]*const [32]u8 = @splat(&zero_word),
    array: Array = .{ .words = &.{} },
    dynamic: [ARGUMENTS_MAX][]const u8 = @splat(&.{}),
    counts: [ARGUMENTS_MAX]u32 = @splat(0),

    pub fn bytesItem(arguments: *const Arguments, index: usize, item: u32) []const u8 {
        return bytesElement(arguments.dynamic[index], item) orelse &.{};
    }

    pub fn bytesCount(arguments: *const Arguments, index: usize) u32 {
        return arguments.counts[index];
    }

    pub fn bytes(arguments: *const Arguments, index: usize) []const u8 {
        return arguments.dynamic[index];
    }

    pub fn list(arguments: *const Arguments, index: usize) Array {
        return .{ .words = arguments.dynamic[index] };
    }

    pub fn uint256(arguments: *const Arguments, index: usize) u256 {
        return std.mem.readInt(u256, arguments.words[index], .big);
    }

    pub fn address(arguments: *const Arguments, index: usize) [20]u8 {
        return arguments.words[index][12..32].*;
    }

    pub fn uint64(arguments: *const Arguments, index: usize) u64 {
        return std.mem.readInt(u64, arguments.words[index][24..32], .big);
    }

    pub fn flag(arguments: *const Arguments, index: usize) bool {
        return arguments.words[index][31] != 0;
    }

    pub fn small(arguments: *const Arguments, index: usize) u8 {
        return arguments.words[index][31];
    }
};

pub fn decodeArguments(
    data: []const u8,
    kinds: []const Kind,
    enumeration_max: u8,
    failure: *DecodeFailure,
) ?Arguments {
    const arguments = decodeTokens(data, kinds, failure) orelse return null;
    for (kinds, 0..) |kind, index| {
        const payload = arguments.list(index);
        if (!valid(kind, arguments.words[index], payload, enumeration_max)) {
            failure.* = .type_check;
            return null;
        }
    }
    return arguments;
}

fn decodeTokens(data: []const u8, kinds: []const Kind, failure: *DecodeFailure) ?Arguments {
    if (kinds.len > ARGUMENTS_MAX) {
        failure.* = .overrun;
        return null;
    }
    var arguments = Arguments{};
    var array_count: u32 = 0;
    for (kinds, 0..) |kind, index| {
        const head = headWord(data, index) orelse {
            failure.* = .overrun;
            return null;
        };
        arguments.words[index] = head;
        if (kind == .bytes_array) {
            const area = decodeBytesArray(data, head, &arguments.counts[index], failure) orelse return null;
            arguments.dynamic[index] = area;
            continue;
        }
        if (kind == .string or kind == .bytes) {
            arguments.dynamic[index] = decodeDynamic(data, head, 1, failure) orelse return null;
            continue;
        }
        if (!kind.isArray()) continue;
        const words = decodeDynamic(data, head, 32, failure) orelse return null;
        arguments.dynamic[index] = words;
        if (array_count == 0) arguments.array = .{ .words = words };
        array_count += 1;
    }
    return arguments;
}

pub fn writeTupleHex(
    writer: *std.Io.Writer,
    data: []const u8,
    kinds: []const Kind,
) std.Io.Writer.Error!void {
    var failure: DecodeFailure = .overrun;
    const arguments = decodeTokens(data, kinds, &failure) orelse return;
    var dynamic = false;
    for (kinds) |kind| dynamic = dynamic or kind.isDynamic();
    if (dynamic) try writeInt(writer, 32);
    var tail: u64 = 32 * @as(u64, kinds.len);
    for (kinds, 0..) |kind, index| {
        if (kind.isDynamic()) {
            try writeInt(writer, tail);
            tail += tailLength(kind, &arguments, index);
        } else {
            try writer.print("{x}", .{arguments.words[index]});
        }
    }
    for (kinds, 0..) |kind, index| {
        if (!kind.isDynamic()) continue;
        const payload = arguments.dynamic[index];
        if (kind != .bytes_array) {
            const cnt = if (kind.isArray()) payload.len / 32 else payload.len;
            try writeInt(writer, cnt);
            try writePadded(writer, payload);
            continue;
        }
        const cnt = arguments.bytesCount(index);
        try writeInt(writer, cnt);
        var offset: u64 = 32 * @as(u64, cnt);
        for (0..cnt) |item| {
            try writeInt(writer, offset);
            offset += 32 + paddedLength(arguments.bytesItem(index, @intCast(item)).len);
        }
        for (0..cnt) |item| {
            const element = arguments.bytesItem(index, @intCast(item));
            try writeInt(writer, element.len);
            try writePadded(writer, element);
        }
    }
}

fn tailLength(kind: Kind, arguments: *const Arguments, index: usize) u64 {
    if (kind != .bytes_array) return 32 + paddedLength(arguments.dynamic[index].len);
    const cnt = arguments.bytesCount(index);
    var length: u64 = 32 + 32 * @as(u64, cnt);
    for (0..cnt) |item| {
        length += 32 + paddedLength(arguments.bytesItem(index, @intCast(item)).len);
    }
    return length;
}

fn paddedLength(length: usize) u64 {
    return std.mem.alignForward(u64, length, 32);
}

fn writeInt(writer: *std.Io.Writer, value: u64) std.Io.Writer.Error!void {
    var word: [32]u8 = @splat(0);
    std.mem.writeInt(u64, word[24..32], value, .big);
    try writer.print("{x}", .{&word});
}

fn writePadded(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try writer.print("{x}", .{bytes});
    const padding = paddedLength(bytes.len) - bytes.len;
    try writer.splatBytesAll("00", padding);
}

fn headWord(data: []const u8, index: usize) ?*const [32]u8 {
    if (data.len < 32 * (index + 1)) return null;
    return data[32 * index ..][0..32];
}

fn asOffset(word: *const [32]u8) ?u64 {
    for (word[0..24]) |byte| {
        if (byte != 0) return null;
    }
    return std.mem.readInt(u64, word[24..32], .big);
}

fn decodeBytesArray(
    data: []const u8,
    head: *const [32]u8,
    count_out: *u32,
    failure: *DecodeFailure,
) ?[]const u8 {
    const offset = asOffset(head) orelse {
        failure.* = .{ .offset = head.* };
        return null;
    };
    if (offset > data.len or data.len - offset < 32) {
        failure.* = .overrun;
        return null;
    }
    const length_word = data[@intCast(offset)..][0..32];
    const length = asOffset(length_word) orelse {
        failure.* = .{ .offset = length_word.* };
        return null;
    };
    const area = data[@intCast(offset + 32)..];
    if (length > area.len / 32) {
        failure.* = .overrun;
        return null;
    }
    var item: u32 = 0;
    while (item < length) : (item += 1) {
        const head_item = area[32 * @as(usize, item) ..][0..32];
        _ = decodeDynamic(area, head_item, 1, failure) orelse return null;
    }
    count_out.* = @intCast(length);
    return area;
}

fn bytesElement(area: []const u8, item: u32) ?[]const u8 {
    var failure: DecodeFailure = .overrun;
    const head = area[32 * @as(usize, item) ..][0..32];
    return decodeDynamic(area, head, 1, &failure);
}

fn decodeDynamic(
    data: []const u8,
    head: *const [32]u8,
    comptime element_size: u8,
    failure: *DecodeFailure,
) ?[]const u8 {
    const offset = asOffset(head) orelse {
        failure.* = .{ .offset = head.* };
        return null;
    };
    if (offset > data.len or data.len - offset < 32) {
        failure.* = .overrun;
        return null;
    }
    const length_word = data[@intCast(offset)..][0..32];
    const length = asOffset(length_word) orelse {
        failure.* = .{ .offset = length_word.* };
        return null;
    };
    const elements = data[@intCast(offset + 32)..];
    if (length > elements.len / element_size) {
        failure.* = .overrun;
        return null;
    }
    return elements[0..@intCast(length * element_size)];
}

fn isZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn valid(kind: Kind, word: *const [32]u8, elements: Array, enumeration_max: u8) bool {
    return switch (kind) {
        .address => isZero(word[0..12]),
        .uint64 => isZero(word[0..24]),
        .bool => isZero(word[0..31]) and word[31] <= 1,
        .enumeration => isZero(word[0..31]) and word[31] <= enumeration_max,
        .bytes32, .uint256 => true,
        .uint8 => isZero(word[0..31]),
        .bytes4 => isZero(word[4..32]),
        .uint48 => isZero(word[0..26]),
        .uint16 => isZero(word[0..30]),
        .address_array => for (0..elements.count()) |index| {
            if (!isZero(elements.word(@intCast(index))[0..12])) break false;
        } else true,
        .uint64_array => for (0..elements.count()) |index| {
            if (!isZero(elements.word(@intCast(index))[0..24])) break false;
        } else true,
        .enumeration_array => for (0..elements.count()) |index| {
            const element = elements.word(@intCast(index));
            if (!isZero(element[0..31]) or element[31] > enumeration_max) break false;
        } else true,
        .uint256_array, .bytes_array, .bytes => true,
        .string => std.unicode.utf8ValidateSlice(elements.words),
    };
}

const testing = std.testing;

test "native abi: dynamic address arrays and strings follow alloy decoder" {
    const kinds = [_]Kind{ .uint64, .bool, .address_array };
    var data: [6 * 32]u8 = @splat(0);
    data[31] = 7;
    data[63] = 1;
    data[95] = 0x60;
    data[127] = 2;
    data[159] = 0xaa;
    data[191] = 0xbb;
    var failure: DecodeFailure = .overrun;
    const args = decodeArguments(&data, &kinds, 1, &failure).?;
    try testing.expectEqual(@as(u64, 7), args.uint64(0));
    try testing.expectEqual(@as(u32, 2), args.array.count());
    try testing.expectEqual(@as(u8, 0xbb), args.array.word(1)[31]);
    data[160] = 1;
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&data, &kinds, 1, &failure));
    try testing.expectEqual(DecodeFailure.type_check, failure);
}

test "native abi: static type validation, invalid UTF-8 string, uint64_array, and overrun/offset failures" {
    var failure: DecodeFailure = .overrun;

    // Short calldata fails with .overrun.
    const short = [_]u8{ 0, 1, 2 };
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&short, &.{.uint64}, 0, &failure));
    try testing.expectEqual(DecodeFailure.overrun, failure);

    // bytes4 validates trailing 28 bytes are zero; uint8/uint16/uint48 validate leading bytes are zero.
    var word: [32]u8 = @splat(0);
    word[0] = 0xde;
    word[3] = 0xad;
    try testing.expect(decodeArguments(&word, &.{.bytes4}, 0, &failure) != null);
    word[4] = 0x01;
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&word, &.{.bytes4}, 0, &failure));
    try testing.expectEqual(DecodeFailure.type_check, failure);

    // bool validates only canonical 0 or 1 (rejects 2..255).
    word = @splat(0);
    word[31] = 0;
    try testing.expect(decodeArguments(&word, &.{.bool}, 0, &failure) != null);
    word[31] = 1;
    try testing.expect(decodeArguments(&word, &.{.bool}, 0, &failure) != null);
    word[31] = 2;
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&word, &.{.bool}, 0, &failure));
    try testing.expectEqual(DecodeFailure.type_check, failure);
    word[31] = 255;
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&word, &.{.bool}, 0, &failure));
    try testing.expectEqual(DecodeFailure.type_check, failure);

    // enumeration > enumeration_max fails .type_check.
    word = @splat(0);
    word[31] = 3;
    try testing.expect(decodeArguments(&word, &.{.enumeration}, 3, &failure) != null);
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&word, &.{.enumeration}, 2, &failure));
    try testing.expectEqual(DecodeFailure.type_check, failure);

    // Dynamic string validates UTF-8.
    var str_buf: [3 * 32]u8 = @splat(0);
    str_buf[31] = 0x20; // offset = 32
    str_buf[63] = 2; // length = 2
    str_buf[64] = 'o';
    str_buf[65] = 'k';
    const str_args = decodeArguments(&str_buf, &.{.string}, 0, &failure).?;
    try testing.expectEqualSlices(u8, "ok", str_args.bytes(0));
    str_buf[64] = 0xff; // invalid UTF-8 lead byte
    str_buf[65] = 0xfe;
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&str_buf, &.{.string}, 0, &failure));
    try testing.expectEqual(DecodeFailure.type_check, failure);
    // Same invalid UTF-8 bytes ARE accepted for raw .bytes.
    const raw_args = decodeArguments(&str_buf, &.{.bytes}, 0, &failure).?;
    try testing.expectEqualSlices(u8, &[_]u8{ 0xff, 0xfe }, raw_args.bytes(0));

    // uint64_array rejects dirty upper 24 bytes on any element.
    var arr_buf: [4 * 32]u8 = @splat(0);
    arr_buf[31] = 0x20;
    arr_buf[63] = 2;
    arr_buf[95] = 11;
    arr_buf[127] = 22;
    const arr_args = decodeArguments(&arr_buf, &.{.uint64_array}, 0, &failure).?;
    try testing.expectEqual(@as(u64, 11), arr_args.list(0).uint64(0));
    try testing.expectEqual(@as(u64, 22), arr_args.list(0).uint64(1));
    arr_buf[96] = 1; // dirty high byte in element 1
    try testing.expectEqual(@as(?Arguments, null), decodeArguments(&arr_buf, &.{.uint64_array}, 0, &failure));
    try testing.expectEqual(DecodeFailure.type_check, failure);
}
