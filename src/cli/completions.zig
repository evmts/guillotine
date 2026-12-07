//! Shell completion scripts for bash, zsh and fish, generated from the command
//! registry so they list exactly the commands and options the binary accepts.
const std = @import("std");
const framework = @import("framework.zig");
const parse = @import("parse.zig");

const Writer = std.Io.Writer;
const Cli = framework.Cli;

pub const Shell = enum { bash, zsh, fish };

/// The first word of a command name (`skills` for `skills add`).
fn head(name: []const u8) []const u8 {
    return name[0 .. std.mem.indexOfScalar(u8, name, ' ') orelse name.len];
}

/// The second word of a two-word command name, or null.
fn tail(name: []const u8) ?[]const u8 {
    const space = std.mem.indexOfScalar(u8, name, ' ') orelse return null;
    return name[space + 1 ..];
}

/// Write `text` for use inside single quotes in a completion description.
fn plain(writer: *Writer, text: []const u8) Writer.Error!void {
    for (text) |char| switch (char) {
        '\'', '"', '`', '$', '\\' => {},
        '[' => try writer.writeByte('('),
        ']' => try writer.writeByte(')'),
        ':' => try writer.writeAll(" -"),
        else => try writer.writeByte(char),
    };
}

fn globalWords(writer: *Writer) Writer.Error!void {
    for (parse.global_flags) |flag| try writer.print(" --{s}", .{flag.name});
}

fn bash(writer: *Writer, cli: *const Cli) Writer.Error!void {
    try writer.print(
        \\# bash completion for {s}. Install: eval "$({s} completions bash)"
        \\_{s}() {{
        \\  local cur="${{COMP_WORDS[COMP_CWORD]}}"
        \\  case "${{COMP_WORDS[1]}}" in
        \\
    , .{ cli.name, cli.name, cli.name });
    for (cli.commands) |command| {
        try writer.print("    {s}) COMPREPLY=($(compgen -W \"", .{head(command.name)});
        if (tail(command.name)) |word| try writer.print("{s}", .{word});
        for (command.options) |option| try writer.print(" --{s}", .{option.name});
        try globalWords(writer);
        try writer.writeAll("\" -- \"$cur\")) ;;\n");
    }
    try writer.writeAll("    *) COMPREPLY=($(compgen -W \"");
    for (cli.commands, 0..) |command, i| try writer.print("{s}{s}", .{ if (i == 0) "" else " ", head(command.name) });
    try globalWords(writer);
    try writer.print(
        \\" -- "$cur")) ;;
        \\  esac
        \\}}
        \\complete -F _{s} {s}
        \\
    , .{ cli.name, cli.name });
}

fn zsh(writer: *Writer, cli: *const Cli) Writer.Error!void {
    try writer.print(
        \\#compdef {s}
        \\# zsh completion for {s}. Install: eval "$({s} completions zsh)"
        \\_{s}() {{
        \\  local -a commands
        \\  commands=(
        \\
    , .{ cli.name, cli.name, cli.name, cli.name });
    for (cli.commands) |command| {
        try writer.print("    '{s}:", .{head(command.name)});
        try plain(writer, command.description);
        try writer.writeAll("'\n");
    }
    try writer.writeAll(
        \\  )
        \\  if (( CURRENT == 2 )); then
        \\    _describe 'command' commands
        \\    return
        \\  fi
        \\  case "$words[2]" in
        \\
    );
    for (cli.commands) |command| {
        try writer.print("    {s}) _arguments", .{head(command.name)});
        for (command.options) |option| {
            try writer.print(" '--{s}[", .{option.name});
            try plain(writer, option.description);
            try writer.writeAll(if (option.kind == .boolean) "]'" else "]:value:'");
        }
        if (tail(command.name)) |word| try writer.print(" '1:subcommand:({s})'", .{word});
        try writer.writeAll(" ;;\n");
    }
    try writer.print(
        \\  esac
        \\}}
        \\compdef _{s} {s}
        \\
    , .{ cli.name, cli.name });
}

fn fish(writer: *Writer, cli: *const Cli) Writer.Error!void {
    try writer.print("# fish completion for {s}. Install: {s} completions fish | source\n", .{ cli.name, cli.name });
    for (cli.commands) |command| {
        const first = head(command.name);
        try writer.print("complete -c {s} -f -n '__fish_use_subcommand' -a {s} -d '", .{ cli.name, first });
        try plain(writer, command.description);
        try writer.writeAll("'\n");
        if (tail(command.name)) |word| {
            try writer.print(
                "complete -c {s} -f -n '__fish_seen_subcommand_from {s}' -a {s}\n",
                .{ cli.name, first, word },
            );
        }
        for (command.options) |option| {
            try writer.print(
                "complete -c {s} -n '__fish_seen_subcommand_from {s}' -l {s}",
                .{ cli.name, first, option.name },
            );
            if (option.kind != .boolean) try writer.writeAll(" -r");
            try writer.writeAll(" -d '");
            try plain(writer, option.description);
            try writer.writeAll("'\n");
        }
    }
    for (parse.global_flags) |flag| {
        try writer.print("complete -c {s} -l {s} -d '", .{ cli.name, flag.name });
        try plain(writer, flag.description);
        try writer.writeAll("'\n");
    }
}

/// Write the completion script for `shell`.
pub fn write(writer: *Writer, cli: *const Cli, shell: Shell) Writer.Error!void {
    switch (shell) {
        .bash => try bash(writer, cli),
        .zsh => try zsh(writer, cli),
        .fish => try fish(writer, cli),
    }
}

const testing = std.testing;

fn noop(_: *framework.Context) anyerror!std.json.Value {
    return .null;
}

const test_cli = Cli{
    .name = "guillotine",
    .version = "0",
    .description = "test",
    .commands = &.{
        .{
            .name = "sim",
            .description = "Execute bytecode: fast [really]",
            .options = &.{
                .{ .name = "code", .description = "Bytecode hex" },
                .{ .name = "jit", .kind = .boolean, .description = "Use the JIT" },
            },
            .run = noop,
        },
        .{ .name = "skills add", .description = "Install the skill", .tool = false, .run = noop },
    },
};

fn script(arena: std.mem.Allocator, shell: Shell) ![]u8 {
    var out = Writer.Allocating.init(arena);
    try write(&out.writer, &test_cli, shell);
    return out.toOwnedSlice();
}

test "bash completion offers commands, subcommands and options" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try script(arena_state.allocator(), .bash);
    try testing.expect(
        std.mem.indexOf(u8, out, "sim) COMPREPLY=($(compgen -W \" --code --jit --filter-output") != null,
    );
    try testing.expect(std.mem.indexOf(u8, out, "skills) COMPREPLY=($(compgen -W \"add --filter-output") != null);
    try testing.expect(std.mem.indexOf(u8, out, "*) COMPREPLY=($(compgen -W \"sim skills --filter-output") != null);
    try testing.expect(std.mem.endsWith(u8, out, "complete -F _guillotine guillotine\n"));
}

test "zsh completion describes commands with sanitized text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try script(arena_state.allocator(), .zsh);
    try testing.expect(std.mem.startsWith(u8, out, "#compdef guillotine\n"));
    try testing.expect(std.mem.indexOf(u8, out, "'sim:Execute bytecode - fast (really)'") != null);
    try testing.expect(std.mem.indexOf(u8, out, "'--code[Bytecode hex]:value:'") != null);
    try testing.expect(std.mem.indexOf(u8, out, "'--jit[Use the JIT]'") != null);
    try testing.expect(std.mem.indexOf(u8, out, "skills) _arguments '1:subcommand:(add)' ;;") != null);
}

test "fish completion lists subcommands and long options" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try script(arena_state.allocator(), .fish);
    try testing.expect(
        std.mem.indexOf(u8, out, "-n '__fish_use_subcommand' -a sim -d 'Execute bytecode - fast (really)'") != null,
    );
    try testing.expect(
        std.mem.indexOf(u8, out, "-n '__fish_seen_subcommand_from sim' -l code -r -d 'Bytecode hex'") != null,
    );
    try testing.expect(std.mem.indexOf(u8, out, "-n '__fish_seen_subcommand_from skills' -a add\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "complete -c guillotine -l mcp -d ") != null);
}
