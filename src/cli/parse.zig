//! Command-line parsing: global flags, command resolution and conversion of a
//! command's arguments and options into the JSON parameter object that
//! `framework.invoke` consumes.
const std = @import("std");
const framework = @import("framework.zig");
const format = @import("format.zig");
const value = @import("value.zig");

const Value = value.Value;

/// Flags accepted on every command.
pub const Globals = struct {
    format: format.Format = .toon,
    /// True when `--format` or `--json` was given.
    format_set: bool = false,
    filter: ?[]const u8 = null,
    full_output: bool = false,
    token_count: bool = false,
    llms: bool = false,
    schema: bool = false,
    mcp: bool = false,
    help: bool = false,
    version: bool = false,
};

pub const GlobalFlag = struct {
    name: []const u8,
    placeholder: ?[]const u8 = null,
    description: []const u8,
};

/// Global flags in the order `--help` lists them.
pub const global_flags = [_]GlobalFlag{
    .{
        .name = "filter-output",
        .placeholder = "keys",
        .description = "Filter output by key paths (e.g. success,logs.address)",
    },
    .{ .name = "format", .placeholder = "toon|json|yaml|md|jsonl", .description = "Output format (default: toon)" },
    .{ .name = "full-output", .description = "Show the full envelope: ok, data, meta, cta" },
    .{ .name = "help", .description = "Show help" },
    .{ .name = "json", .description = "Shorthand for --format json" },
    .{ .name = "llms", .description = "Print the LLM-readable command manifest" },
    .{ .name = "mcp", .description = "Start as an MCP stdio server" },
    .{ .name = "schema", .description = "Show JSON Schema for the command" },
    .{ .name = "token-count", .description = "Print the estimated token count of the output instead" },
    .{ .name = "version", .description = "Show version" },
};

pub const Parsed = struct {
    globals: Globals = .{},
    command: ?*const framework.Command = null,
    params: value.ObjectMap = .empty,
};

pub const Error = error{ InvalidUsage, OutOfMemory };

/// Why parsing failed, for the error message.
pub const Diagnostic = struct {
    message: []const u8 = "",

    fn set(self: *Diagnostic, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Error {
        self.message = try std.fmt.allocPrint(arena, fmt, args);
        return error.InvalidUsage;
    }
};

const Flag = struct {
    name: []const u8,
    inline_value: ?[]const u8,
};

/// Split `--name` or `--name=value`. Null for a token that is not a long flag.
fn splitFlag(token: []const u8) ?Flag {
    if (token.len < 3 or !std.mem.startsWith(u8, token, "--")) return null;
    const body = token[2..];
    if (std.mem.indexOfScalar(u8, body, '=')) |eq| {
        return .{ .name = body[0..eq], .inline_value = body[eq + 1 ..] };
    }
    return .{ .name = body, .inline_value = null };
}

const Cursor = struct {
    argv: []const []const u8,
    index: usize = 0,

    fn next(self: *Cursor) ?[]const u8 {
        if (self.index >= self.argv.len) return null;
        defer self.index += 1;
        return self.argv[self.index];
    }

    /// The value of a flag: its `=value` part, or the following token.
    fn flagValue(self: *Cursor, flag: Flag, arena: std.mem.Allocator, diag: *Diagnostic) Error![]const u8 {
        if (flag.inline_value) |text| return text;
        return self.next() orelse diag.set(arena, "--{s} needs a value", .{flag.name});
    }
};

/// Apply `flag` when it is a global flag. Returns false when it is not.
fn applyGlobal(
    globals: *Globals,
    flag: Flag,
    cursor: *Cursor,
    arena: std.mem.Allocator,
    diag: *Diagnostic,
) Error!bool {
    const name = flag.name;
    if (std.mem.eql(u8, name, "format")) {
        const text = try cursor.flagValue(flag, arena, diag);
        globals.format = format.Format.parse(text) orelse
            return diag.set(arena, "--format must be one of toon, json, yaml, md, jsonl; got '{s}'", .{text});
        globals.format_set = true;
    } else if (std.mem.eql(u8, name, "json")) {
        globals.format = .json;
        globals.format_set = true;
    } else if (std.mem.eql(u8, name, "filter-output")) {
        globals.filter = try cursor.flagValue(flag, arena, diag);
    } else if (std.mem.eql(u8, name, "full-output")) {
        globals.full_output = true;
    } else if (std.mem.eql(u8, name, "token-count")) {
        globals.token_count = true;
    } else if (std.mem.eql(u8, name, "llms")) {
        globals.llms = true;
    } else if (std.mem.eql(u8, name, "schema")) {
        globals.schema = true;
    } else if (std.mem.eql(u8, name, "mcp")) {
        globals.mcp = true;
    } else if (std.mem.eql(u8, name, "help")) {
        globals.help = true;
    } else if (std.mem.eql(u8, name, "version")) {
        globals.version = true;
    } else return false;
    return true;
}

fn findOption(command: *const framework.Command, name: []const u8) ?framework.Param {
    for (command.options) |param| {
        if (std.mem.eql(u8, param.name, name)) return param;
    }
    return null;
}

/// Store one option occurrence. Lists accumulate; integers become JSON numbers
/// when they parse, and stay strings otherwise so validation can report them.
fn storeOption(
    parsed: *Parsed,
    param: framework.Param,
    flag: Flag,
    cursor: *Cursor,
    arena: std.mem.Allocator,
    diag: *Diagnostic,
) Error!void {
    if (param.kind == .boolean) {
        const text = flag.inline_value orelse "true";
        if (!std.mem.eql(u8, text, "true") and !std.mem.eql(u8, text, "false")) {
            return diag.set(arena, "--{s} must be true or false", .{param.name});
        }
        return parsed.params.put(arena, param.name, value.boolean(std.mem.eql(u8, text, "true")));
    }
    const text = try cursor.flagValue(flag, arena, diag);
    if (param.kind == .list) {
        const entry = try parsed.params.getOrPut(arena, param.name);
        if (!entry.found_existing) entry.value_ptr.* = value.array(arena);
        return value.push(entry.value_ptr, value.str(text));
    }
    const item = if (param.kind == .integer) integerOrText(text) else value.str(text);
    try parsed.params.put(arena, param.name, item);
}

fn integerOrText(text: []const u8) Value {
    return if (std.fmt.parseInt(i64, text, 0)) |n| Value{ .integer = n } else |_| value.str(text);
}

/// Resolve the command from the first one or two positional tokens (`sim`,
/// `skills add`). Returns how many tokens the name used, or 0 for no match.
fn resolveCommand(cli: *const framework.Cli, first: []const u8, second: ?[]const u8, parsed: *Parsed) usize {
    if (second) |word| {
        var buffer: [128]u8 = undefined;
        // A pair too long for the buffer cannot name a command.
        const joined: []const u8 = if (std.fmt.bufPrint(&buffer, "{s} {s}", .{ first, word })) |text| text else |_| "";
        if (cli.find(joined)) |command| {
            parsed.command = command;
            return 2;
        }
    }
    if (cli.find(first)) |command| {
        parsed.command = command;
        return 1;
    }
    return 0;
}

fn storePositional(
    parsed: *Parsed,
    cli: *const framework.Cli,
    token: []const u8,
    cursor: *Cursor,
    used: *usize,
    arena: std.mem.Allocator,
    diag: *Diagnostic,
) Error!void {
    const command = parsed.command orelse {
        const peek: ?[]const u8 = if (cursor.index < cursor.argv.len) cursor.argv[cursor.index] else null;
        const consumed = resolveCommand(cli, token, peek, parsed);
        if (consumed == 0) return diag.set(arena, "unknown command '{s}'; run '{s} --help'", .{ token, cli.name });
        if (consumed == 2) cursor.index += 1;
        return;
    };
    if (used.* >= command.args.len) {
        return diag.set(arena, "unexpected argument '{s}' for '{s}'", .{ token, command.name });
    }
    try parsed.params.put(arena, command.args[used.*].name, value.str(token));
    used.* += 1;
}

/// Parse `argv` (without the program name) against `cli`.
pub fn parse(
    arena: std.mem.Allocator,
    cli: *const framework.Cli,
    argv: []const []const u8,
    diag: *Diagnostic,
) Error!Parsed {
    var parsed = Parsed{};
    var cursor = Cursor{ .argv = argv };
    var used: usize = 0;
    while (cursor.next()) |token| {
        const flag = splitFlag(token) orelse {
            if (std.mem.eql(u8, token, "-h")) {
                parsed.globals.help = true;
                continue;
            }
            try storePositional(&parsed, cli, token, &cursor, &used, arena, diag);
            continue;
        };
        if (try applyGlobal(&parsed.globals, flag, &cursor, arena, diag)) continue;
        const command = parsed.command orelse
            return diag.set(arena, "unknown option '--{s}'; options follow the command name", .{flag.name});
        const param = findOption(command, flag.name) orelse
            return diag.set(arena, "unknown option '--{s}' for '{s}'", .{ flag.name, command.name });
        try storeOption(&parsed, param, flag, &cursor, arena, diag);
    }
    return parsed;
}

const testing = std.testing;

fn noop(_: *framework.Context) anyerror!Value {
    return .null;
}

const test_cli = framework.Cli{
    .name = "t",
    .version = "0",
    .description = "test",
    .commands = &.{
        .{
            .name = "sim",
            .description = "sim",
            .options = &.{
                .{ .name = "code", .description = "code" },
                .{ .name = "gas", .kind = .integer, .description = "gas" },
                .{ .name = "jit", .kind = .boolean, .description = "jit" },
                .{ .name = "storage", .kind = .list, .description = "storage" },
            },
            .run = noop,
        },
        .{
            .name = "chains",
            .description = "chains",
            .args = &.{.{ .name = "chain", .description = "c" }},
            .run = noop,
        },
        .{ .name = "skills add", .description = "skills", .run = noop },
    },
};

fn parseTokens(arena: std.mem.Allocator, argv: []const []const u8, diag: *Diagnostic) Error!Parsed {
    return parse(arena, &test_cli, argv, diag);
}

test "parse reads options, lists, booleans and inline values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag = Diagnostic{};
    const parsed = try parseTokens(arena_state.allocator(), &.{
        "sim",       "--code", "0x00",          "--gas=0x10", "--jit",
        "--storage", "1=2",    "--storage=3=4",
    }, &diag);
    try testing.expectEqualStrings("sim", parsed.command.?.name);
    try testing.expectEqualStrings("0x00", parsed.params.get("code").?.string);
    try testing.expectEqual(@as(i64, 16), parsed.params.get("gas").?.integer);
    try testing.expect(parsed.params.get("jit").?.bool);
    const storage = parsed.params.get("storage").?.array.items;
    try testing.expectEqual(@as(usize, 2), storage.len);
    try testing.expectEqualStrings("3=4", storage[1].string);
}

test "parse accepts global flags before and after the command" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag = Diagnostic{};
    const parsed = try parseTokens(arena_state.allocator(), &.{
        "--format", "yaml", "chains", "base", "--full-output", "--filter-output", "name,id", "--token-count",
    }, &diag);
    try testing.expectEqual(format.Format.yaml, parsed.globals.format);
    try testing.expect(parsed.globals.format_set);
    try testing.expect(parsed.globals.full_output and parsed.globals.token_count);
    try testing.expectEqualStrings("name,id", parsed.globals.filter.?);
    try testing.expectEqualStrings("base", parsed.params.get("chain").?.string);

    const json = try parseTokens(arena_state.allocator(), &.{ "--json", "--llms", "--schema", "--mcp", "-h" }, &diag);
    try testing.expectEqual(format.Format.json, json.globals.format);
    try testing.expect(json.globals.llms and json.globals.schema and json.globals.mcp and json.globals.help);
    try testing.expect(json.command == null);
}

test "parse resolves two-word commands" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag = Diagnostic{};
    const parsed = try parseTokens(arena_state.allocator(), &.{ "skills", "add", "--version" }, &diag);
    try testing.expectEqualStrings("skills add", parsed.command.?.name);
    try testing.expect(parsed.globals.version);
}

test "parse rejects unknown commands, options, extra arguments and bad formats" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag = Diagnostic{};
    try testing.expectError(error.InvalidUsage, parseTokens(arena, &.{"nope"}, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message, "unknown command 'nope'") != null);
    try testing.expectError(error.InvalidUsage, parseTokens(arena, &.{ "sim", "--nope" }, &diag));
    try testing.expectError(error.InvalidUsage, parseTokens(arena, &.{ "sim", "extra" }, &diag));
    try testing.expectError(error.InvalidUsage, parseTokens(arena, &.{ "sim", "--code" }, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message, "needs a value") != null);
    try testing.expectError(error.InvalidUsage, parseTokens(arena, &.{ "--format", "xml" }, &diag));
    try testing.expectError(error.InvalidUsage, parseTokens(arena, &.{"--code"}, &diag));
}

test "parse keeps a malformed integer as a string for validation to report" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag = Diagnostic{};
    const parsed = try parseTokens(arena_state.allocator(), &.{ "sim", "--gas", "lots" }, &diag);
    try testing.expectEqualStrings("lots", parsed.params.get("gas").?.string);
}

test "parse rejects malformed boolean values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag = Diagnostic{};
    try testing.expectError(
        error.InvalidUsage,
        parseTokens(arena_state.allocator(), &.{ "sim", "--jit=perhaps" }, &diag),
    );
}
