//! Output formats for command results: TOON (default), JSON, YAML, Markdown and
//! JSONL, plus key filtering and a token estimate.
//!
//! TOON, YAML and Markdown writers live in `format_text.zig`; this file owns the
//! format selection, the JSON writers and the transformations applied before
//! serialization.
const std = @import("std");
const value = @import("value.zig");
const text = @import("format_text.zig");

const Value = value.Value;
const Writer = std.Io.Writer;

pub const Format = enum {
    toon,
    json,
    yaml,
    md,
    jsonl,

    pub const names = [_][]const u8{ "toon", "json", "yaml", "md", "jsonl" };

    pub fn parse(name: []const u8) ?Format {
        return std.meta.stringToEnum(Format, name);
    }
};

/// Serialize `data` in `format`. The output always ends with a newline.
pub fn render(writer: *Writer, data: Value, format: Format) Writer.Error!void {
    switch (format) {
        .toon => try text.toon(writer, data),
        .yaml => try text.yaml(writer, data),
        .md => try text.markdown(writer, data),
        .json => {
            try std.json.Stringify.value(data, .{ .whitespace = .indent_2 }, writer);
            try writer.writeByte('\n');
        },
        .jsonl => try jsonLines(writer, data),
    }
}

/// Serialize `data` into a new string owned by `arena`.
pub fn renderAlloc(arena: std.mem.Allocator, data: Value, format: Format) ![]u8 {
    var out = Writer.Allocating.init(arena);
    render(&out.writer, data, format) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// One minified JSON document per line: one line per element of a top-level
/// array, otherwise a single line.
fn jsonLines(writer: *Writer, data: Value) Writer.Error!void {
    if (data != .array) {
        try std.json.Stringify.value(data, .{}, writer);
        return writer.writeByte('\n');
    }
    for (data.array.items) |item| {
        try std.json.Stringify.value(item, .{}, writer);
        try writer.writeByte('\n');
    }
}

/// Estimated LLM token count of `rendered`: four bytes per token, rounded up.
/// Close to BPE tokenizers on mixed JSON-like text; it is an estimate, not a count.
pub fn estimateTokens(rendered: []const u8) usize {
    return (rendered.len + 3) / 4;
}

/// Keep only the fields named in `spec`, a comma-separated list of dotted key
/// paths (`success,logs.address`). A path that crosses an array applies to each
/// element. A path that matches nothing is dropped. Non-object data is returned
/// unchanged.
pub fn filter(arena: std.mem.Allocator, data: Value, spec: []const u8) !Value {
    if (data != .object and data != .array) return data;
    var paths: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, spec, ',');
    while (parts.next()) |raw| {
        const path = std.mem.trim(u8, raw, " ");
        if (path.len > 0) try paths.append(arena, path);
    }
    if (paths.items.len == 0) return data;
    return filterPaths(arena, data, paths.items);
}

fn filterPaths(arena: std.mem.Allocator, data: Value, paths: []const []const u8) !Value {
    if (data == .array) {
        var kept = value.array(arena);
        for (data.array.items) |item| try value.push(&kept, try filterPaths(arena, item, paths));
        return kept;
    }
    if (data != .object) return data;
    var kept = value.object();
    for (data.object.keys(), data.object.values()) |key, item| {
        var whole = false;
        var nested: std.ArrayList([]const u8) = .empty;
        for (paths) |path| {
            if (std.mem.eql(u8, path, key)) whole = true;
            if (path.len > key.len + 1 and std.mem.startsWith(u8, path, key) and path[key.len] == '.') {
                try nested.append(arena, path[key.len + 1 ..]);
            }
        }
        if (whole) {
            try value.put(arena, &kept, key, item);
        } else if (nested.items.len > 0) {
            try value.put(arena, &kept, key, try filterPaths(arena, item, nested.items));
        }
    }
    return kept;
}

const testing = std.testing;

fn sample(arena: std.mem.Allocator) !Value {
    var root = value.object();
    try value.put(arena, &root, "success", value.boolean(true));
    try value.put(arena, &root, "gas_used", try value.int(arena, 21_006));
    try value.put(arena, &root, "output", value.str("0x2a"));
    var logs = value.array(arena);
    var log = value.object();
    try value.put(arena, &log, "address", value.str("0xc0de"));
    try value.put(arena, &log, "data", value.str("0x"));
    try value.push(&logs, log);
    try value.put(arena, &root, "logs", logs);
    return root;
}

test "render json is pretty-printed and newline terminated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try renderAlloc(arena, try sample(arena), .json);
    try testing.expect(std.mem.startsWith(u8, out, "{\n  \"success\": true,\n  \"gas_used\": 21006,"));
    try testing.expect(std.mem.endsWith(u8, out, "}\n"));
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, out, .{});
    try testing.expectEqual(@as(i64, 21_006), parsed.object.get("gas_used").?.integer);
}

test "render jsonl writes one line per array element" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows = value.array(arena);
    try value.push(&rows, try sample(arena));
    try value.push(&rows, value.str("x"));
    const out = try renderAlloc(arena, rows, .jsonl);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\n"));
    try testing.expect(std.mem.endsWith(u8, out, "\"x\"\n"));

    const single = try renderAlloc(arena, try sample(arena), .jsonl);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, single, "\n"));
}

test "filter keeps top-level and dotted paths, across arrays" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept = try filter(arena, try sample(arena), "success, logs.address,missing");
    try testing.expectEqual(@as(usize, 2), kept.object.count());
    try testing.expect(kept.object.get("success").?.bool);
    const log = kept.object.get("logs").?.array.items[0];
    try testing.expectEqual(@as(usize, 1), log.object.count());
    try testing.expectEqualStrings("0xc0de", log.object.get("address").?.string);
}

test "filter with an empty spec or scalar data changes nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const same = try filter(arena, try sample(arena), " , ");
    try testing.expectEqual(@as(usize, 4), same.object.count());
    const scalar = try filter(arena, value.str("x"), "a");
    try testing.expectEqualStrings("x", scalar.string);
}

test "estimateTokens rounds up four bytes per token" {
    try testing.expectEqual(@as(usize, 0), estimateTokens(""));
    try testing.expectEqual(@as(usize, 1), estimateTokens("a"));
    try testing.expectEqual(@as(usize, 2), estimateTokens("abcde"));
}

test "Format.parse accepts every documented name and rejects others" {
    for (Format.names) |name| try testing.expect(Format.parse(name) != null);
    try testing.expect(Format.parse("xml") == null);
}
