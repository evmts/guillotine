//! Documents generated from the command registry: `--help`, the `--llms`
//! manifest, `--schema` JSON Schema and the `SKILL.md` that `skills add` installs.
const std = @import("std");
const framework = @import("framework.zig");
const parse = @import("parse.zig");
const value = @import("value.zig");

const Value = value.Value;
const Writer = std.Io.Writer;
const Cli = framework.Cli;
const Command = framework.Command;
const Param = framework.Param;

fn pad(writer: *Writer, used: usize, width: usize) Writer.Error!void {
    try writer.splatByteAll(' ', if (width > used) width - used else 1);
}

/// `--help` for the whole CLI.
pub fn help(writer: *Writer, cli: *const Cli) Writer.Error!void {
    try writer.print("{s} {s} – {s}\n\nUsage: {s} <command> [options]\n\nCommands:\n", .{
        cli.name, cli.version, cli.description, cli.name,
    });
    for (cli.commands) |command| {
        if (!command.tool) continue;
        try writer.print("  {s}", .{command.name});
        try pad(writer, command.name.len, 13);
        try writer.print("{s}\n", .{command.description});
    }
    try writer.writeAll("\nBuilt-in Commands:\n");
    for (cli.commands) |command| {
        if (command.tool) continue;
        try writer.print("  {s}", .{command.name});
        try pad(writer, command.name.len, 13);
        try writer.print("{s}\n", .{command.description});
    }
    try globalOptions(writer);
}

fn globalOptions(writer: *Writer) Writer.Error!void {
    try writer.writeAll("\nGlobal Options:\n");
    for (parse.global_flags) |flag| {
        var used = flag.name.len + 2;
        try writer.print("  --{s}", .{flag.name});
        if (flag.placeholder) |placeholder| {
            try writer.print(" <{s}>", .{placeholder});
            used += placeholder.len + 3;
        }
        try pad(writer, used, 38);
        try writer.print("{s}\n", .{flag.description});
    }
}

fn usageLine(writer: *Writer, cli: *const Cli, command: *const Command) Writer.Error!void {
    try writer.print("{s} {s}", .{ cli.name, command.name });
    for (command.args) |arg| {
        if (arg.required) try writer.print(" <{s}>", .{arg.name}) else try writer.print(" [{s}]", .{arg.name});
    }
    if (command.options.len > 0) try writer.writeAll(" [options]");
}

/// `--help` for one command.
pub fn commandHelp(writer: *Writer, cli: *const Cli, command: *const Command) Writer.Error!void {
    try writer.print("{s} {s} – {s}\n\nUsage: ", .{ cli.name, command.name, command.description });
    try usageLine(writer, cli, command);
    try writer.writeByte('\n');
    if (command.args.len > 0) {
        try writer.writeAll("\nArguments:\n");
        for (command.args) |arg| try helpNamed(writer, arg, true);
    }
    if (command.options.len > 0) {
        try writer.writeAll("\nOptions:\n");
        for (command.options) |option| try helpNamed(writer, option, false);
    }
    if (command.examples.len > 0) {
        try writer.writeAll("\nExamples:\n");
        for (command.examples) |example| try writer.print(
            "  {s}\n      {s}\n",
            .{ example.command, example.description },
        );
    }
    try globalOptions(writer);
}

fn helpNamed(writer: *Writer, param: Param, positional: bool) Writer.Error!void {
    var used = param.name.len;
    try writer.writeAll("  ");
    if (!positional) {
        try writer.writeAll("--");
        used += 2;
    }
    try writer.writeAll(param.name);
    if (!positional and param.kind != .boolean) {
        try writer.print(" <{s}>", .{param.kind.schemaType()});
        used += param.kind.schemaType().len + 3;
    }
    try pad(writer, used, 24);
    try writer.writeAll(param.description);
    if (param.required) try writer.writeAll(" (required)");
    if (param.default) |default| try writer.print(" (default: {s})", .{default});
    try writer.writeByte('\n');
}

fn llmsParams(writer: *Writer, title: []const u8, params: []const Param, prefix: []const u8) Writer.Error!void {
    if (params.len == 0) return;
    try writer.print("\n{s}:\n", .{title});
    for (params) |param| {
        try writer.print("- `{s}{s}` ({s}", .{ prefix, param.name, param.kind.schemaType() });
        if (param.required) try writer.writeAll(", required");
        if (param.default) |default| try writer.print(", default `{s}`", .{default});
        try writer.print("): {s}", .{param.description});
        if (param.choices.len > 0) {
            try writer.writeAll(" One of:");
            for (param.choices, 0..) |choice, i| try writer.print("{s} `{s}`", .{ if (i == 0) "" else ",", choice });
            try writer.writeByte('.');
        }
        try writer.writeByte('\n');
    }
}

fn llmsCommand(writer: *Writer, cli: *const Cli, command: *const Command) Writer.Error!void {
    try writer.print("\n## {s} {s}\n\n{s}\n\nUsage: `", .{ cli.name, command.name, command.description });
    try usageLine(writer, cli, command);
    try writer.writeAll("`\n");
    try llmsParams(writer, "Arguments", command.args, "");
    try llmsParams(writer, "Options", command.options, "--");
    try llmsParams(writer, "Output", command.output, "");
    if (command.examples.len > 0) {
        try writer.writeAll("\nExamples:\n");
        for (command.examples) |example| try writer.print("- `{s}`: {s}\n", .{ example.command, example.description });
    }
    if (command.cta.len > 0) {
        try writer.writeAll("\nNext:\n");
        for (command.cta) |step| try writer.print("- `{s}`: {s}\n", .{ step.command, step.description });
    }
}

/// The Markdown manifest an agent reads to learn the CLI. With `only`, the
/// manifest covers that command alone.
pub fn llms(writer: *Writer, cli: *const Cli, only: ?*const Command) Writer.Error!void {
    try writer.print("# {s}\n\n{s}\n", .{ cli.name, cli.description });
    if (only) |command| {
        try llmsCommand(writer, cli, command);
    } else {
        for (cli.commands) |*command| try llmsCommand(writer, cli, command);
    }
    try writer.writeAll("\n## Global options\n\n");
    for (parse.global_flags) |flag| {
        try writer.print("- `--{s}", .{flag.name});
        if (flag.placeholder) |placeholder| try writer.print(" <{s}>", .{placeholder});
        try writer.print("`: {s}\n", .{flag.description});
    }
}

fn propertySchema(arena: std.mem.Allocator, param: Param) !Value {
    var schema = value.object();
    try value.put(arena, &schema, "type", value.str(param.kind.schemaType()));
    try value.put(arena, &schema, "description", value.str(param.description));
    if (param.kind == .list) {
        var items = value.object();
        try value.put(arena, &items, "type", value.str("string"));
        try value.put(arena, &schema, "items", items);
    }
    if (param.default) |default| {
        const typed: Value = switch (param.kind) {
            .boolean => value.boolean(std.mem.eql(u8, default, "true")),
            .integer => if (std.fmt.parseInt(i64, default, 0)) |n| Value{ .integer = n } else |_| value.str(default),
            else => value.str(default),
        };
        try value.put(arena, &schema, "default", typed);
    }
    if (param.choices.len > 0) {
        var choices = value.array(arena);
        for (param.choices) |choice| try value.push(&choices, value.str(choice));
        try value.put(arena, &schema, "enum", choices);
    }
    return schema;
}

/// A JSON Schema object type whose properties are `groups` in order.
fn objectSchema(arena: std.mem.Allocator, groups: []const []const Param) !Value {
    var properties = value.object();
    var required = value.array(arena);
    for (groups) |params| {
        for (params) |param| {
            try value.put(arena, &properties, param.name, try propertySchema(arena, param));
            if (param.required) try value.push(&required, value.str(param.name));
        }
    }
    var schema = value.object();
    try value.put(arena, &schema, "type", value.str("object"));
    try value.put(arena, &schema, "properties", properties);
    if (required.array.items.len > 0) try value.put(arena, &schema, "required", required);
    return schema;
}

/// JSON Schema of everything a command accepts: positional arguments and
/// options in one object. This is the MCP tool `inputSchema`.
pub fn inputSchema(arena: std.mem.Allocator, command: *const Command) !Value {
    var schema = try objectSchema(arena, &.{ command.args, command.options });
    try value.put(arena, &schema, "additionalProperties", value.boolean(false));
    return schema;
}

/// `--schema` for one command: `{name, description, input, output}`.
pub fn commandSchema(arena: std.mem.Allocator, command: *const Command) !Value {
    var schema = value.object();
    try value.put(arena, &schema, "name", value.str(command.name));
    try value.put(arena, &schema, "description", value.str(command.description));
    try value.put(arena, &schema, "input", try inputSchema(arena, command));
    try value.put(arena, &schema, "output", try objectSchema(arena, &.{command.output}));
    return schema;
}

/// `--schema` and `--llms --format json` for the whole CLI.
pub fn cliSchema(arena: std.mem.Allocator, cli: *const Cli) !Value {
    var root = value.object();
    try value.put(arena, &root, "name", value.str(cli.name));
    try value.put(arena, &root, "version", value.str(cli.version));
    try value.put(arena, &root, "description", value.str(cli.description));
    var commands = value.array(arena);
    for (cli.commands) |*command| try value.push(&commands, try commandSchema(arena, command));
    try value.put(arena, &root, "commands", commands);
    return root;
}

/// The `SKILL.md` installed by `skills add`: frontmatter an agent harness
/// indexes, then the same manifest `--llms` prints.
pub fn skill(writer: *Writer, cli: *const Cli) Writer.Error!void {
    try writer.print(
        \\---
        \\name: {s}
        \\description: >-
        \\  Run, trace, differentially check, benchmark and disassemble EVM bytecode with the
        \\  Guillotine EVM, and look up the EVM chains it supports. Use when asked to execute or
        \\  debug EVM bytecode or calldata, compare Guillotine against its reference interpreter,
        \\  or inspect chain parameters.
        \\---
        \\
        \\Generated by `{s} skills add` from version {s}. Regenerate it with the same command.
        \\
        \\Output is TOON by default. Add `--json` for JSON, `--filter-output <keys>` to keep only
        \\the fields you need, and `--full-output` for the `ok/data/meta/cta` envelope. A failed
        \\command exits 1 and prints `error.code` and `error.message`.
        \\
        \\To call the same commands as MCP tools, register the server with `{s} mcp add`.
        \\
        \\
    , .{ cli.name, cli.name, cli.version, cli.name });
    try llms(writer, cli, null);
}

const testing = std.testing;

fn noop(_: *framework.Context) anyerror!Value {
    return .null;
}

const test_cli = Cli{
    .name = "guillotine",
    .version = "1.2.3",
    .description = "EVM CLI",
    .commands = &.{
        .{
            .name = "sim",
            .description = "Execute bytecode",
            .args = &.{.{ .name = "label", .description = "Label" }},
            .options = &.{
                .{ .name = "code", .description = "Bytecode hex", .required = true },
                .{ .name = "gas", .kind = .integer, .description = "Gas limit", .default = "1000000" },
                .{ .name = "jit", .kind = .boolean, .description = "Use the JIT" },
                .{ .name = "tracer", .description = "Tracer", .default = "call", .choices = &.{ "call", "struct" } },
                .{ .name = "storage", .kind = .list, .description = "Slot" },
            },
            .output = &.{.{ .name = "success", .kind = .boolean, .description = "True on success" }},
            .examples = &.{.{ .command = "guillotine sim --code 0x00", .description = "Run STOP" }},
            .cta = &.{.{ .command = "guillotine trace --code 0x00", .description = "Trace it" }},
            .run = noop,
        },
        .{ .name = "skills add", .description = "Install the skill", .tool = false, .run = noop },
    },
};

fn render(arena: std.mem.Allocator, comptime writeFn: anytype, args: anytype) ![]u8 {
    var out = Writer.Allocating.init(arena);
    try @call(.auto, writeFn, .{&out.writer} ++ args);
    return out.toOwnedSlice();
}

test "help lists commands, built-ins and global options" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try render(arena_state.allocator(), help, .{&test_cli});
    try testing.expect(std.mem.indexOf(u8, out, "Commands:\n  sim          Execute bytecode\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Built-in Commands:\n  skills add   Install the skill\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "--format <toon|json|yaml|md|jsonl>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "--mcp") != null);
}

test "commandHelp shows usage, options with defaults and examples" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try render(arena_state.allocator(), commandHelp, .{ &test_cli, &test_cli.commands[0] });
    try testing.expect(std.mem.indexOf(u8, out, "Usage: guillotine sim [label] [options]\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "--gas <integer>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "(default: 1000000)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Bytecode hex (required)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "guillotine sim --code 0x00") != null);
}

test "llms manifest documents every command, option, output and next step" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try render(arena, llms, .{ &test_cli, @as(?*const Command, null) });
    try testing.expect(std.mem.startsWith(u8, out, "# guillotine\n\nEVM CLI\n"));
    try testing.expect(std.mem.indexOf(u8, out, "## guillotine sim") != null);
    try testing.expect(std.mem.indexOf(u8, out, "- `--code` (string, required): Bytecode hex\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "One of: `call`, `struct`.") != null);
    try testing.expect(std.mem.indexOf(u8, out, "- `success` (boolean): True on success\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Next:\n- `guillotine trace --code 0x00`: Trace it\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "## guillotine skills add") != null);

    const one = try render(arena, llms, .{ &test_cli, @as(?*const Command, &test_cli.commands[1]) });
    try testing.expect(std.mem.indexOf(u8, one, "## guillotine sim") == null);
}

test "inputSchema is a closed JSON Schema object with typed properties" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try inputSchema(arena, &test_cli.commands[0]);
    try testing.expectEqualStrings("object", schema.object.get("type").?.string);
    try testing.expect(!schema.object.get("additionalProperties").?.bool);
    const properties = schema.object.get("properties").?.object;
    try testing.expectEqual(@as(usize, 6), properties.count());
    try testing.expectEqualStrings("integer", properties.get("gas").?.object.get("type").?.string);
    try testing.expectEqual(@as(i64, 1_000_000), properties.get("gas").?.object.get("default").?.integer);
    try testing.expectEqualStrings("array", properties.get("storage").?.object.get("type").?.string);
    try testing.expectEqual(@as(usize, 2), properties.get("tracer").?.object.get("enum").?.array.items.len);
    const required = schema.object.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 1), required.len);
    try testing.expectEqualStrings("code", required[0].string);
}

test "cliSchema lists input and output schema per command" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const root = try cliSchema(arena_state.allocator(), &test_cli);
    const commands = root.object.get("commands").?.array.items;
    try testing.expectEqual(@as(usize, 2), commands.len);
    const output = commands[0].object.get("output").?.object.get("properties").?.object;
    try testing.expectEqualStrings("boolean", output.get("success").?.object.get("type").?.string);
}

test "skill has frontmatter and embeds the manifest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try render(arena_state.allocator(), skill, .{&test_cli});
    try testing.expect(std.mem.startsWith(u8, out, "---\nname: guillotine\ndescription: >-\n"));
    try testing.expect(std.mem.indexOf(u8, out, "from version 1.2.3") != null);
    try testing.expect(std.mem.indexOf(u8, out, "## guillotine sim") != null);
}
