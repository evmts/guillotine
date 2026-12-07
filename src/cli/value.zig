//! Builders for the `std.json.Value` tree every CLI command returns.
//!
//! One data model feeds all five output formats and the MCP `structuredContent`
//! field, so a command never formats text itself. Every builder allocates from
//! the invocation arena the caller passes; nothing here frees.
const std = @import("std");

pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;
pub const Array = std.json.Array;

/// An empty JSON object.
pub fn object() Value {
    return .{ .object = .empty };
}

/// An empty JSON array that grows in `arena`.
pub fn array(arena: std.mem.Allocator) Value {
    return .{ .array = Array.init(arena) };
}

/// Set `key` in the object `target`. Keys keep insertion order.
pub fn put(arena: std.mem.Allocator, target: *Value, key: []const u8, item: Value) !void {
    try target.object.put(arena, key, item);
}

/// Append `item` to the array `target`.
pub fn push(target: *Value, item: Value) !void {
    try target.array.append(item);
}

pub fn str(text: []const u8) Value {
    return .{ .string = text };
}

pub fn boolean(flag: bool) Value {
    return .{ .bool = flag };
}

/// An unsigned integer. Values above `i64` range become decimal number strings,
/// which JSON serializes as bare numbers.
pub fn int(arena: std.mem.Allocator, n: u64) !Value {
    if (n <= std.math.maxInt(i64)) return .{ .integer = @intCast(n) };
    return .{ .number_string = try std.fmt.allocPrint(arena, "{d}", .{n}) };
}

pub fn float(x: f64) Value {
    return .{ .float = x };
}

/// `0x`-prefixed lowercase hex of `bytes` (`0x` for an empty slice).
pub fn hex(arena: std.mem.Allocator, bytes: []const u8) !Value {
    const digits = "0123456789abcdef";
    const text = try arena.alloc(u8, 2 + bytes.len * 2);
    text[0] = '0';
    text[1] = 'x';
    for (bytes, 0..) |byte, i| {
        text[2 + i * 2] = digits[byte >> 4];
        text[3 + i * 2] = digits[byte & 0x0f];
    }
    return .{ .string = text };
}

/// Minimal `0x` hex of a 256-bit word (`0x0` for zero).
pub fn word(arena: std.mem.Allocator, n: u256) !Value {
    return .{ .string = try std.fmt.allocPrint(arena, "0x{x}", .{n}) };
}

/// The field `key` of an object value, or null.
pub fn get(source: Value, key: []const u8) ?Value {
    if (source != .object) return null;
    return source.object.get(key);
}

/// True for null, booleans, numbers and strings.
pub fn isScalar(item: Value) bool {
    return switch (item) {
        .array, .object => false,
        else => true,
    };
}

test "value builders produce ordered objects and hex strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var root = object();
    try put(arena, &root, "success", boolean(true));
    try put(arena, &root, "output", try hex(arena, &.{ 0xde, 0xad }));
    try put(arena, &root, "top", try word(arena, 0x2a));
    try put(arena, &root, "big", try int(arena, std.math.maxInt(u64)));

    try std.testing.expectEqualStrings("success", root.object.keys()[0]);
    try std.testing.expectEqualStrings("0xdead", get(root, "output").?.string);
    try std.testing.expectEqualStrings("0x2a", get(root, "top").?.string);
    try std.testing.expectEqualStrings("18446744073709551615", get(root, "big").?.number_string);
    try std.testing.expect(get(root, "missing") == null);
    try std.testing.expect(isScalar(get(root, "top").?));
    try std.testing.expect(!isScalar(root));
}

test "hex of an empty slice is the bare prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const empty = try hex(arena_state.allocator(), &.{});
    try std.testing.expectEqualStrings("0x", empty.string);
}
