//! Declarative CLI engine: command metadata, typed parameters and the execution
//! path shared by the command line and the MCP server.
//!
//! A command is data (`Command`) plus one function. The same metadata produces
//! `--help`, `--llms`, `--schema`, the generated `SKILL.md`, shell completions and
//! MCP `tools/list`, so those can never drift from what a command accepts.
//! Parameters reach a command as a JSON object whether they came from argv
//! (`parse.zig`) or from an MCP `tools/call` request (`mcp.zig`).
const std = @import("std");
const value = @import("value.zig");

const Value = value.Value;

pub const Kind = enum {
    string,
    integer,
    number,
    boolean,
    /// Repeatable option; reaches the command as an array of strings.
    list,
    array,
    object,

    /// JSON Schema `type` keyword for this kind.
    pub fn schemaType(self: Kind) []const u8 {
        return switch (self) {
            .string => "string",
            .integer => "integer",
            .number => "number",
            .boolean => "boolean",
            .list, .array => "array",
            .object => "object",
        };
    }
};

/// One positional argument, option or output field.
pub const Param = struct {
    name: []const u8,
    kind: Kind = .string,
    description: []const u8,
    required: bool = false,
    default: ?[]const u8 = null,
    choices: []const []const u8 = &.{},
};

/// A runnable command line with a one-line explanation. Used for examples and
/// for next-step calls to action.
pub const Example = struct {
    command: []const u8,
    description: []const u8,
};

pub const Command = struct {
    /// Command path as typed after the binary name (`sim`, `skills add`).
    name: []const u8,
    description: []const u8,
    args: []const Param = &.{},
    options: []const Param = &.{},
    output: []const Param = &.{},
    examples: []const Example = &.{},
    /// Suggested next commands, returned in the `cta` field of the full envelope.
    cta: []const Example = &.{},
    /// False for built-ins that manage the CLI itself; those are not MCP tools.
    tool: bool = true,
    run: *const fn (ctx: *Context) anyerror!Value,
};

pub const Cli = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    commands: []const Command,

    /// The command whose name is `name`, or null.
    pub fn find(self: *const Cli, name: []const u8) ?*const Command {
        for (self.commands) |*command| {
            if (std.mem.eql(u8, command.name, name)) return command;
        }
        return null;
    }
};

/// Process services a command may use. `environ` is null under MCP tests.
pub const Env = struct {
    /// General-purpose allocator for EVM instances; everything is freed per call.
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map = null,
};

pub const Failure = struct {
    code: []const u8,
    message: []const u8,
};

/// Result of one command invocation, before formatting.
pub const Outcome = struct {
    command: []const u8,
    data: Value = .null,
    failure: ?Failure = null,
    cta: []const Example = &.{},
    duration_ns: u64 = 0,

    pub fn ok(self: Outcome) bool {
        return self.failure == null;
    }
};

pub const CommandError = error{CommandFailed};

/// Per-invocation state handed to a command.
pub const Context = struct {
    /// Owns the result tree and all scratch data; released by the caller.
    arena: std.mem.Allocator,
    env: Env,
    cli: *const Cli,
    params: value.ObjectMap,
    failure: ?Failure = null,

    /// Record a user-facing error and return `error.CommandFailed`.
    pub fn fail(self: *Context, code: []const u8, comptime fmt: []const u8, args: anytype) CommandError {
        const message = std.fmt.allocPrint(self.arena, fmt, args) catch fmt;
        self.failure = .{ .code = code, .message = message };
        return error.CommandFailed;
    }

    /// A string parameter, or null when absent.
    pub fn str(self: *const Context, name: []const u8) ?[]const u8 {
        const item = self.params.get(name) orelse return null;
        return switch (item) {
            .string, .number_string => |text| text,
            else => null,
        };
    }

    /// A boolean flag; absent means false.
    pub fn flag(self: *const Context, name: []const u8) bool {
        const item = self.params.get(name) orelse return false;
        return switch (item) {
            .bool => |on| on,
            .string => |text| std.mem.eql(u8, text, "true"),
            else => false,
        };
    }

    /// An unsigned integer parameter given as a JSON number or as a decimal or
    /// `0x` hex string. Null when absent; fails on a malformed or negative value.
    pub fn int(self: *Context, name: []const u8) CommandError!?u64 {
        const item = self.params.get(name) orelse return null;
        switch (item) {
            .integer => |n| if (n >= 0) return @intCast(n),
            .string, .number_string => |text| return std.fmt.parseInt(u64, text, 0) catch
                self.fail("INVALID_ARGUMENT", "--{s} must be a non-negative integer, got '{s}'", .{ name, text }),
            else => {},
        }
        return self.fail("INVALID_ARGUMENT", "--{s} must be a non-negative integer", .{name});
    }

    /// The values of a repeatable option. A single string counts as one value.
    pub fn list(self: *Context, name: []const u8) CommandError![]const []const u8 {
        const item = self.params.get(name) orelse return &.{};
        if (item == .string) {
            const one = self.arena.alloc([]const u8, 1) catch return self.fail("OUT_OF_MEMORY", "out of memory", .{});
            one[0] = item.string;
            return one;
        }
        if (item != .array) return self.fail("INVALID_ARGUMENT", "--{s} must be a list of strings", .{name});
        const out = self.arena.alloc([]const u8, item.array.items.len) catch
            return self.fail("OUT_OF_MEMORY", "out of memory", .{});
        for (item.array.items, out) |entry, *slot| {
            if (entry != .string) return self.fail("INVALID_ARGUMENT", "--{s} must be a list of strings", .{name});
            slot.* = entry.string;
        }
        return out;
    }
};

/// Convert a default written in command metadata to the JSON value its kind implies.
fn defaultValue(param: Param, text: []const u8) Value {
    return switch (param.kind) {
        .boolean => value.boolean(std.mem.eql(u8, text, "true")),
        .integer => if (std.fmt.parseInt(i64, text, 0)) |n| Value{ .integer = n } else |_| value.str(text),
        else => value.str(text),
    };
}

/// Reject malformed inputs before a handler can read a required typed value.
fn checkType(ctx: *Context, param: Param, given: Value) CommandError!void {
    const valid = switch (param.kind) {
        .string => given == .string,
        .boolean => given == .bool or (given == .string and
            (std.mem.eql(u8, given.string, "true") or std.mem.eql(u8, given.string, "false"))),
        .integer => blk: {
            _ = try ctx.int(param.name);
            break :blk true;
        },
        .number => given == .integer or given == .float or given == .number_string,
        .list => blk: {
            if (given == .string) break :blk true;
            if (given != .array) break :blk false;
            for (given.array.items) |item| if (item != .string) break :blk false;
            break :blk true;
        },
        .array => given == .array,
        .object => given == .object,
    };
    if (!valid) return ctx.fail("INVALID_ARGUMENT", "--{s} must have type {s}", .{
        param.name, param.kind.schemaType(),
    });
}

fn checkParam(ctx: *Context, param: Param, positional: bool) CommandError!void {
    const prefix: []const u8 = if (positional) "" else "--";
    const given = ctx.params.get(param.name) orelse {
        if (param.default) |text| {
            ctx.params.put(ctx.arena, param.name, defaultValue(param, text)) catch
                return ctx.fail("OUT_OF_MEMORY", "out of memory", .{});
            return;
        }
        if (param.required) return ctx.fail("MISSING_ARGUMENT", "missing required {s}{s}", .{ prefix, param.name });
        return;
    };
    try checkType(ctx, param, given);
    if (param.choices.len == 0 or given != .string) return;
    for (param.choices) |choice| {
        if (std.mem.eql(u8, choice, given.string)) return;
    }
    return ctx.fail("INVALID_ARGUMENT", "{s}{s} must be one of the documented choices, got '{s}'", .{
        prefix,
        param.name,
        given.string,
    });
}

/// Apply defaults, then reject missing required parameters, unknown parameter
/// names and values outside a parameter's choices.
fn validate(ctx: *Context, command: *const Command) CommandError!void {
    for (ctx.params.keys()) |key| {
        var known = false;
        for (command.args) |param| known = known or std.mem.eql(u8, param.name, key);
        for (command.options) |param| known = known or std.mem.eql(u8, param.name, key);
        if (!known) return ctx.fail("UNKNOWN_OPTION", "unknown parameter '{s}' for '{s}'", .{ key, command.name });
    }
    for (command.args) |param| try checkParam(ctx, param, true);
    for (command.options) |param| try checkParam(ctx, param, false);
}

/// Run `command` with `params`. Never returns an error: a failed command is an
/// `Outcome` with `failure` set, so the CLI and MCP report it the same way.
pub fn invoke(
    arena: std.mem.Allocator,
    env: Env,
    cli: *const Cli,
    command: *const Command,
    params: value.ObjectMap,
) Outcome {
    var ctx = Context{ .arena = arena, .env = env, .cli = cli, .params = params };
    const start = std.Io.Timestamp.now(env.io, .awake);
    var outcome = Outcome{ .command = command.name, .cta = command.cta };
    if (validate(&ctx, command)) |_| {
        if (command.run(&ctx)) |data| {
            outcome.data = data;
        } else |err| {
            outcome.failure = ctx.failure orelse .{ .code = "INTERNAL_ERROR", .message = @errorName(err) };
        }
    } else |_| {
        outcome.failure = ctx.failure;
    }
    const elapsed = start.durationTo(std.Io.Timestamp.now(env.io, .awake)).nanoseconds;
    outcome.duration_ns = @intCast(@max(0, elapsed));
    return outcome;
}

/// The full envelope: `{ok, data|error, meta, cta}`.
pub fn envelope(arena: std.mem.Allocator, outcome: Outcome) !Value {
    var root = value.object();
    try value.put(arena, &root, "ok", value.boolean(outcome.ok()));
    if (outcome.failure) |failure| {
        try value.put(arena, &root, "error", try failureValue(arena, failure));
    } else {
        try value.put(arena, &root, "data", outcome.data);
    }
    var meta = value.object();
    try value.put(arena, &meta, "command", value.str(outcome.command));
    try value.put(arena, &meta, "duration_ms", value.float(@as(f64, @floatFromInt(outcome.duration_ns)) / 1e6));
    try value.put(arena, &root, "meta", meta);
    if (outcome.ok() and outcome.cta.len > 0) {
        var next = value.array(arena);
        for (outcome.cta) |step| {
            var entry = value.object();
            try value.put(arena, &entry, "command", value.str(step.command));
            try value.put(arena, &entry, "description", value.str(step.description));
            try value.push(&next, entry);
        }
        try value.put(arena, &root, "cta", next);
    }
    return root;
}

/// `{code, message}` for a failure.
pub fn failureValue(arena: std.mem.Allocator, failure: Failure) !Value {
    var fields = value.object();
    try value.put(arena, &fields, "code", value.str(failure.code));
    try value.put(arena, &fields, "message", value.str(failure.message));
    return fields;
}

const testing = std.testing;

fn echoRun(ctx: *Context) anyerror!Value {
    if (ctx.flag("explode")) return ctx.fail("BOOM", "exploded with {d}", .{7});
    var out = value.object();
    try value.put(ctx.arena, &out, "name", value.str(ctx.str("name").?));
    try value.put(ctx.arena, &out, "count", try value.int(ctx.arena, (try ctx.int("count")).?));
    try value.put(ctx.arena, &out, "tags", try value.int(ctx.arena, (try ctx.list("tag")).len));
    return out;
}

const echo = Command{
    .name = "echo",
    .description = "Echo parameters",
    .args = &.{.{ .name = "name", .description = "Name", .required = true }},
    .options = &.{
        .{ .name = "count", .kind = .integer, .description = "Count", .default = "3" },
        .{ .name = "mode", .description = "Mode", .choices = &.{ "a", "b" } },
        .{ .name = "tag", .kind = .list, .description = "Tag" },
        .{ .name = "explode", .kind = .boolean, .description = "Fail" },
    },
    .cta = &.{.{ .command = "echo again", .description = "Run it again" }},
    .run = echoRun,
};

const test_cli = Cli{ .name = "t", .version = "0.0.0", .description = "test", .commands = &.{echo} };

fn testEnv() Env {
    return .{ .gpa = testing.allocator, .io = testing.io };
}

test "invoke applies defaults and returns data" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var params: value.ObjectMap = .empty;
    try params.put(arena, "name", value.str("ada"));
    try params.put(arena, "tag", value.str("x"));
    const outcome = invoke(arena, testEnv(), &test_cli, &echo, params);
    try testing.expect(outcome.ok());
    try testing.expectEqualStrings("ada", outcome.data.object.get("name").?.string);
    try testing.expectEqual(@as(i64, 3), outcome.data.object.get("count").?.integer);
    try testing.expectEqual(@as(i64, 1), outcome.data.object.get("tags").?.integer);
}

test "invoke reports missing, unknown and out-of-choice parameters" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const missing = invoke(arena, testEnv(), &test_cli, &echo, .empty);
    try testing.expectEqualStrings("MISSING_ARGUMENT", missing.failure.?.code);

    var unknown: value.ObjectMap = .empty;
    try unknown.put(arena, "name", value.str("ada"));
    try unknown.put(arena, "nope", value.str("1"));
    try testing.expectEqualStrings(
        "UNKNOWN_OPTION",
        invoke(arena, testEnv(), &test_cli, &echo, unknown).failure.?.code,
    );

    var choice: value.ObjectMap = .empty;
    try choice.put(arena, "name", value.str("ada"));
    try choice.put(arena, "mode", value.str("z"));
    try testing.expectEqualStrings(
        "INVALID_ARGUMENT",
        invoke(arena, testEnv(), &test_cli, &echo, choice).failure.?.code,
    );

    var negative: value.ObjectMap = .empty;
    try negative.put(arena, "name", value.str("ada"));
    try negative.put(arena, "count", Value{ .integer = -1 });
    try testing.expectEqualStrings(
        "INVALID_ARGUMENT",
        invoke(arena, testEnv(), &test_cli, &echo, negative).failure.?.code,
    );
}

test "envelope carries ok, data, meta and cta, or the error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var params: value.ObjectMap = .empty;
    try params.put(arena, "name", value.str("ada"));
    const good = try envelope(arena, invoke(arena, testEnv(), &test_cli, &echo, params));
    try testing.expect(good.object.get("ok").?.bool);
    try testing.expect(good.object.get("data") != null);
    try testing.expectEqualStrings("echo", good.object.get("meta").?.object.get("command").?.string);
    try testing.expectEqual(@as(usize, 1), good.object.get("cta").?.array.items.len);

    var failing: value.ObjectMap = .empty;
    try failing.put(arena, "name", value.str("ada"));
    try failing.put(arena, "explode", value.boolean(true));
    const bad = try envelope(arena, invoke(arena, testEnv(), &test_cli, &echo, failing));
    try testing.expect(!bad.object.get("ok").?.bool);
    try testing.expectEqualStrings("BOOM", bad.object.get("error").?.object.get("code").?.string);
    try testing.expectEqualStrings("exploded with 7", bad.object.get("error").?.object.get("message").?.string);
    try testing.expect(bad.object.get("cta") == null);
}

test "Cli.find resolves multi-word command names" {
    try testing.expect(test_cli.find("echo") != null);
    try testing.expect(test_cli.find("skills add") == null);
}

test "invoke rejects parameter types before running a command" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { name: []const u8, item: Value }{
        .{ .name = "name", .item = value.boolean(true) },
        .{ .name = "mode", .item = Value{ .integer = 1 } },
        .{ .name = "explode", .item = value.str("perhaps") },
        .{ .name = "explode", .item = Value{ .integer = 1 } },
    };
    for (cases) |case| {
        var params: value.ObjectMap = .empty;
        try params.put(arena, "name", value.str("ada"));
        try params.put(arena, case.name, case.item);
        const outcome = invoke(arena, testEnv(), &test_cli, &echo, params);
        try testing.expect(outcome.failure != null);
        try testing.expectEqualStrings("INVALID_ARGUMENT", outcome.failure.?.code);
    }
}
