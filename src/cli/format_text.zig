//! TOON, YAML and Markdown writers for `std.json.Value` trees.
//!
//! TOON (Token-Oriented Object Notation) is the default CLI output: `key: value`
//! lines, `key[N]: a,b,c` for scalar arrays and `key[N]{f1,f2}:` tables for
//! arrays of uniform objects, so a field name is written once per table instead
//! of once per row.
const std = @import("std");
const value = @import("value.zig");

const Value = value.Value;
const Writer = std.Io.Writer;

fn indent(writer: *Writer, depth: usize) Writer.Error!void {
    try writer.splatByteAll(' ', depth * 2);
}

fn isReserved(text: []const u8) bool {
    const reserved = [_][]const u8{ "true", "false", "null" };
    for (reserved) |name| if (std.mem.eql(u8, text, name)) return true;
    return false;
}

/// True when `text` reads as a decimal number (`-12`, `3.5`, `1e9`).
fn looksNumeric(text: []const u8) bool {
    var i: usize = 0;
    if (i < text.len and text[i] == '-') i += 1;
    const digits_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == digits_start) return false;
    if (i < text.len and text[i] == '.') {
        i += 1;
        const fraction_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == fraction_start) return false;
    }
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        const exponent_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == exponent_start) return false;
    }
    return i == text.len;
}

/// True when a TOON string must be quoted to survive a round trip.
fn toonNeedsQuotes(text: []const u8) bool {
    if (text.len == 0) return true;
    if (text[0] == ' ' or text[text.len - 1] == ' ') return true;
    if (text[0] == '-' or text[0] == '[' or text[0] == '{' or text[0] == '#') return true;
    if (isReserved(text) or looksNumeric(text)) return true;
    for (text) |char| {
        if (char < 0x20 or char == ',' or char == ':' or char == '"' or char == '\\') return true;
    }
    return false;
}

fn quoted(writer: *Writer, text: []const u8) Writer.Error!void {
    try std.json.Stringify.encodeJsonString(text, .{}, writer);
}

fn toonScalar(writer: *Writer, item: Value) Writer.Error!void {
    switch (item) {
        .null => try writer.writeAll("null"),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .integer => |n| try writer.print("{d}", .{n}),
        .float => |x| try writer.print("{d}", .{x}),
        .number_string => |digits| try writer.writeAll(digits),
        .string => |text| if (toonNeedsQuotes(text)) try quoted(writer, text) else try writer.writeAll(text),
        .array, .object => try writer.writeAll("null"),
    }
}

fn toonKey(writer: *Writer, key: []const u8) Writer.Error!void {
    if (toonNeedsQuotes(key)) return quoted(writer, key);
    try writer.writeAll(key);
}

/// The shared field list of an array of objects whose values are all scalars,
/// or null when the array is not such a table.
fn tableColumns(items: []const Value) ?[]const []const u8 {
    if (items.len == 0 or items[0] != .object) return null;
    const columns = items[0].object.keys();
    if (columns.len == 0) return null;
    for (items) |item| {
        if (item != .object) return null;
        const keys = item.object.keys();
        if (keys.len != columns.len) return null;
        for (keys, columns, item.object.values()) |key, column, cell| {
            if (!std.mem.eql(u8, key, column) or !value.isScalar(cell)) return null;
        }
    }
    return columns;
}

fn allScalar(items: []const Value) bool {
    for (items) |item| if (!value.isScalar(item)) return false;
    return true;
}

/// Write an array after its key: the `[N]` header and the elements.
fn toonArray(writer: *Writer, items: []const Value, depth: usize) Writer.Error!void {
    try writer.print("[{d}]", .{items.len});
    if (allScalar(items)) {
        try writer.writeByte(':');
        for (items, 0..) |item, i| {
            try writer.writeByte(if (i == 0) ' ' else ',');
            try toonScalar(writer, item);
        }
        return writer.writeByte('\n');
    }
    if (tableColumns(items)) |columns| {
        try writer.writeByte('{');
        for (columns, 0..) |column, i| {
            if (i > 0) try writer.writeByte(',');
            try toonKey(writer, column);
        }
        try writer.writeAll("}:\n");
        for (items) |row| {
            try indent(writer, depth + 1);
            for (row.object.values(), 0..) |cell, i| {
                if (i > 0) try writer.writeByte(',');
                try toonScalar(writer, cell);
            }
            try writer.writeByte('\n');
        }
        return;
    }
    try writer.writeAll(":\n");
    for (items) |item| {
        try indent(writer, depth + 1);
        try writer.writeAll("- ");
        switch (item) {
            .object => |fields| try toonFields(writer, fields, depth + 2, true),
            .array => |nested| try toonArray(writer, nested.items, depth + 1),
            else => {
                try toonScalar(writer, item);
                try writer.writeByte('\n');
            },
        }
    }
}

/// Write the fields of an object at `depth`. With `inline_first` the first field
/// continues the current line (after a list item's `- `).
fn toonFields(writer: *Writer, fields: value.ObjectMap, depth: usize, inline_first: bool) Writer.Error!void {
    if (fields.count() == 0 and inline_first) return writer.writeByte('\n');
    for (fields.keys(), fields.values(), 0..) |key, item, i| {
        if (i > 0 or !inline_first) try indent(writer, depth);
        try toonKey(writer, key);
        switch (item) {
            .object => |nested| {
                try writer.writeAll(":\n");
                try toonFields(writer, nested, depth + 1, false);
            },
            .array => |nested| try toonArray(writer, nested.items, depth),
            else => {
                try writer.writeAll(": ");
                try toonScalar(writer, item);
                try writer.writeByte('\n');
            },
        }
    }
}

/// Serialize `data` as TOON.
pub fn toon(writer: *Writer, data: Value) Writer.Error!void {
    switch (data) {
        .object => |fields| try toonFields(writer, fields, 0, false),
        .array => |items| try toonArray(writer, items.items, 0),
        else => {
            try toonScalar(writer, data);
            try writer.writeByte('\n');
        },
    }
}

/// True when a YAML plain scalar would be read back as the same string.
fn yamlIsPlain(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0]) or text[text.len - 1] == ' ') return false;
    const words = [_][]const u8{ "true", "false", "null", "yes", "no", "on", "off", "y", "n" };
    for (words) |name| if (std.ascii.eqlIgnoreCase(text, name)) return false;
    for (text) |char| {
        const safe = std.ascii.isAlphanumeric(char) or char == '_' or char == '-' or char == '.' or
            char == '/' or char == ' ';
        if (!safe) return false;
    }
    return true;
}

fn yamlScalar(writer: *Writer, item: Value) Writer.Error!void {
    switch (item) {
        .string => |text| if (yamlIsPlain(text)) try writer.writeAll(text) else try quoted(writer, text),
        else => try toonScalar(writer, item),
    }
}

fn yamlEmpty(item: Value) ?[]const u8 {
    return switch (item) {
        .object => |fields| if (fields.count() == 0) "{}" else null,
        .array => |items| if (items.items.len == 0) "[]" else null,
        else => null,
    };
}

/// Write `item` as the value of a key or list entry whose prefix is already on
/// the current line. Containers continue on the following lines at `depth`.
fn yamlAfterKey(writer: *Writer, item: Value, depth: usize) Writer.Error!void {
    if (yamlEmpty(item)) |literal| {
        try writer.writeByte(' ');
        try writer.writeAll(literal);
        return writer.writeByte('\n');
    }
    switch (item) {
        .object => |fields| {
            try writer.writeByte('\n');
            try yamlFields(writer, fields, depth, false);
        },
        .array => |items| {
            try writer.writeByte('\n');
            try yamlList(writer, items.items, depth);
        },
        else => {
            try writer.writeByte(' ');
            try yamlScalar(writer, item);
            try writer.writeByte('\n');
        },
    }
}

fn yamlFields(writer: *Writer, fields: value.ObjectMap, depth: usize, inline_first: bool) Writer.Error!void {
    for (fields.keys(), fields.values(), 0..) |key, item, i| {
        if (i > 0 or !inline_first) try indent(writer, depth);
        if (yamlIsPlain(key)) try writer.writeAll(key) else try quoted(writer, key);
        try writer.writeByte(':');
        try yamlAfterKey(writer, item, depth + 1);
    }
}

fn yamlList(writer: *Writer, items: []const Value, depth: usize) Writer.Error!void {
    for (items) |item| {
        try indent(writer, depth);
        try writer.writeByte('-');
        if (item == .object and item.object.count() > 0) {
            try writer.writeByte(' ');
            try yamlFields(writer, item.object, depth + 1, true);
            continue;
        }
        try yamlAfterKey(writer, item, depth + 1);
    }
}

/// Serialize `data` as block-style YAML.
pub fn yaml(writer: *Writer, data: Value) Writer.Error!void {
    if (yamlEmpty(data)) |literal| {
        try writer.writeAll(literal);
        return writer.writeByte('\n');
    }
    switch (data) {
        .object => |fields| try yamlFields(writer, fields, 0, false),
        .array => |items| try yamlList(writer, items.items, 0),
        else => {
            try yamlScalar(writer, data);
            try writer.writeByte('\n');
        },
    }
}

/// A Markdown table cell: scalars as text, containers as minified JSON, with
/// `|` escaped and newlines flattened.
fn markdownCell(writer: *Writer, item: Value) Writer.Error!void {
    switch (item) {
        .string => |text| for (text) |char| switch (char) {
            '|' => try writer.writeAll("\\|"),
            '\n', '\r' => try writer.writeByte(' '),
            else => try writer.writeByte(char),
        },
        .array, .object => try std.json.Stringify.value(item, .{}, writer),
        else => try toonScalar(writer, item),
    }
}

fn markdownTable(writer: *Writer, columns: []const []const u8, rows: []const Value) Writer.Error!void {
    for (columns) |column| try writer.print("| {s} ", .{column});
    try writer.writeAll("|\n");
    for (columns) |_| try writer.writeAll("| --- ");
    try writer.writeAll("|\n");
    for (rows) |row| {
        for (row.object.values()) |cell| {
            try writer.writeAll("| ");
            try markdownCell(writer, cell);
            try writer.writeByte(' ');
        }
        try writer.writeAll("|\n");
    }
}

fn markdownList(writer: *Writer, items: []const Value) Writer.Error!void {
    if (items.len == 0) return writer.writeAll("_(empty)_\n");
    if (tableColumns(items)) |columns| return markdownTable(writer, columns, items);
    for (items) |item| {
        try writer.writeAll("- ");
        try markdownCell(writer, item);
        try writer.writeByte('\n');
    }
}

/// Scalar fields become one key/value table; each container field becomes a
/// section under a heading `level` deep.
fn markdownFields(writer: *Writer, fields: value.ObjectMap, level: usize) Writer.Error!void {
    var scalars: usize = 0;
    for (fields.values()) |item| {
        if (value.isScalar(item)) scalars += 1;
    }
    if (scalars > 0) {
        try writer.writeAll("| key | value |\n| --- | --- |\n");
        for (fields.keys(), fields.values()) |key, item| {
            if (!value.isScalar(item)) continue;
            try writer.print("| {s} | ", .{key});
            try markdownCell(writer, item);
            try writer.writeAll(" |\n");
        }
    }
    for (fields.keys(), fields.values()) |key, item| {
        if (value.isScalar(item)) continue;
        try writer.writeByte('\n');
        try writer.splatByteAll('#', @min(level, 6));
        try writer.print(" {s}\n\n", .{key});
        switch (item) {
            .object => |nested| try markdownFields(writer, nested, level + 1),
            .array => |items| try markdownList(writer, items.items),
            else => {},
        }
    }
}

/// Serialize `data` as Markdown tables and sections.
pub fn markdown(writer: *Writer, data: Value) Writer.Error!void {
    switch (data) {
        .object => |fields| try markdownFields(writer, fields, 2),
        .array => |items| try markdownList(writer, items.items),
        else => {
            try markdownCell(writer, data);
            try writer.writeByte('\n');
        },
    }
}

const testing = std.testing;

fn fixture(arena: std.mem.Allocator) !Value {
    var root = value.object();
    try value.put(arena, &root, "success", value.boolean(true));
    try value.put(arena, &root, "gas_used", try value.int(arena, 21_006));
    try value.put(arena, &root, "output", value.str("0x2a"));
    try value.put(arena, &root, "note", value.str("a, b"));
    var stack = value.array(arena);
    try value.push(&stack, value.str("0x1"));
    try value.push(&stack, value.str("0x2"));
    try value.put(arena, &root, "stack", stack);
    var logs = value.array(arena);
    for ([_][]const u8{ "0xaa", "0xbb" }) |address| {
        var log = value.object();
        try value.put(arena, &log, "address", value.str(address));
        try value.put(arena, &log, "topics", try value.int(arena, 1));
        try value.push(&logs, log);
    }
    try value.put(arena, &root, "logs", logs);
    var chain = value.object();
    try value.put(arena, &chain, "name", value.str("ethereum"));
    try value.put(arena, &chain, "id", try value.int(arena, 1));
    try value.put(arena, &root, "chain", chain);
    return root;
}

fn renderWith(arena: std.mem.Allocator, data: Value, comptime writeFn: anytype) ![]u8 {
    var out = Writer.Allocating.init(arena);
    try writeFn(&out.writer, data);
    return out.toOwnedSlice();
}

test "toon writes scalars, inline arrays, tables and nested objects" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try renderWith(arena, try fixture(arena), toon);
    try testing.expectEqualStrings(
        \\success: true
        \\gas_used: 21006
        \\output: 0x2a
        \\note: "a, b"
        \\stack[2]: 0x1,0x2
        \\logs[2]{address,topics}:
        \\  0xaa,1
        \\  0xbb,1
        \\chain:
        \\  name: ethereum
        \\  id: 1
        \\
    , out);
}

test "toon quotes ambiguous strings and lists mixed arrays" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = value.object();
    try value.put(arena, &root, "empty", value.str(""));
    try value.put(arena, &root, "number", value.str("42"));
    try value.put(arena, &root, "word", value.str("true"));
    try value.put(arena, &root, "none", value.array(arena));
    var mixed = value.array(arena);
    var item = value.object();
    try value.put(arena, &item, "pc", try value.int(arena, 0));
    var inner = value.array(arena);
    try value.push(&inner, value.str("0x1"));
    try value.put(arena, &item, "stack", inner);
    try value.push(&mixed, item);
    try value.push(&mixed, value.str("tail"));
    try value.put(arena, &root, "steps", mixed);
    const out = try renderWith(arena, root, toon);
    try testing.expectEqualStrings(
        \\empty: ""
        \\number: "42"
        \\word: "true"
        \\none[0]:
        \\steps[2]:
        \\  - pc: 0
        \\    stack[1]: 0x1
        \\  - tail
        \\
    , out);
}

test "yaml quotes hex strings and nests lists of objects" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try renderWith(arena, try fixture(arena), yaml);
    try testing.expectEqualStrings(
        \\success: true
        \\gas_used: 21006
        \\output: "0x2a"
        \\note: "a, b"
        \\stack:
        \\  - "0x1"
        \\  - "0x2"
        \\logs:
        \\  - address: "0xaa"
        \\    topics: 1
        \\  - address: "0xbb"
        \\    topics: 1
        \\chain:
        \\  name: ethereum
        \\  id: 1
        \\
    , out);
}

test "yaml writes empty containers as flow literals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = value.object();
    try value.put(arena, &root, "logs", value.array(arena));
    try value.put(arena, &root, "meta", value.object());
    const out = try renderWith(arena, root, yaml);
    try testing.expectEqualStrings("logs: []\nmeta: {}\n", out);
}

test "markdown renders a key/value table and a section per container" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try renderWith(arena, try fixture(arena), markdown);
    try testing.expect(std.mem.startsWith(u8, out, "| key | value |\n| --- | --- |\n| success | true |\n"));
    try testing.expect(
        std.mem.indexOf(u8, out, "## logs\n\n| address | topics |\n| --- | --- |\n| 0xaa | 1 |") != null,
    );
    try testing.expect(std.mem.indexOf(u8, out, "## stack\n\n- 0x1\n- 0x2\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "## chain\n\n| key | value |") != null);
}

test "looksNumeric separates numbers from hex and words" {
    try testing.expect(looksNumeric("0"));
    try testing.expect(looksNumeric("-12.5e+3"));
    try testing.expect(!looksNumeric("0x2a"));
    try testing.expect(!looksNumeric("1."));
    try testing.expect(!looksNumeric("-"));
    try testing.expect(!looksNumeric("1e"));
}
