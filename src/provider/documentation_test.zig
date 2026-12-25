//! Checks that the examples in the module documentation call declarations that exist.

const std = @import("std");
const provider = @import("root.zig");

test "documentation examples name existing declarations" {
    try std.testing.expect(try checkExamples(@embedFile("README.md")) > 0);
    try std.testing.expect(try checkExamples(@embedFile("root.zig")) > 0);
}

/// Returns how many names the `zig` code blocks of `text` use from this module.
fn checkExamples(text: []const u8) !usize {
    var names: usize = 0;
    var in_example = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.startsWith(u8, raw, "//!")) raw[3..] else raw, " ");
        if (std.mem.startsWith(u8, line, "```")) {
            in_example = std.mem.eql(u8, line, "```zig");
            continue;
        }
        if (!in_example) continue;
        names += try checkNames(provider, "provider.", line);
        names += try checkNames(provider.Provider, "p.", line);
        names += try checkNames(provider.transport.HttpTransport, "transport.", line);
    }
    return names;
}

/// Checks every name that follows `receiver` in `line`.
fn checkNames(comptime T: type, receiver: []const u8, line: []const u8) !usize {
    var names: usize = 0;
    var start: usize = 0;
    while (std.mem.findPos(u8, line, start, receiver)) |at| {
        start = at + receiver.len;
        // Part of a longer name, or a member of something else.
        if (at > 0 and (isNameByte(line[at - 1]) or line[at - 1] == '.')) continue;
        var end = start;
        while (end < line.len and isNameByte(line[end])) end += 1;
        if (!declares(T, line[start..end])) {
            std.log.warn("no declaration for `{s}`", .{line[at..end]});
            return error.UnknownDeclaration;
        }
        names += 1;
    }
    return names;
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn declares(comptime T: type, name: []const u8) bool {
    inline for (comptime std.meta.declarations(T)) |decl| {
        if (std.mem.eql(u8, decl, name)) return true;
    }
    return false;
}
