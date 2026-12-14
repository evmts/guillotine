//! The `guillotine` command line: an incur-style CLI that is also an agent Skill
//! (`skills add`) and a native stdio MCP server (`--mcp`).
//!
//! `run` is the process entry point. `execute` is the same logic over explicit
//! arguments and streams, which is what the tests drive.
const std = @import("std");
const cli_options = @import("cli_options");
const commands = @import("commands.zig");
const format = @import("format.zig");
const framework = @import("framework.zig");
const manifest = @import("manifest.zig");
const mcp = @import("mcp.zig");
const parse = @import("parse.zig");
const value = @import("value.zig");

const Value = value.Value;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// The command registry of this build.
pub const cli: framework.Cli = commands.cli(cli_options.version);

pub const ExecuteError = error{ OutOfMemory, ReadFailed, WriteFailed };

/// Write `data` in the selected format, or its token estimate with `--token-count`.
/// A bare string (a completion script) is written as it is unless a format was asked for.
fn emit(arena: std.mem.Allocator, output: *Writer, globals: parse.Globals, data: Value) ExecuteError!void {
    const raw = data == .string and !globals.format_set;
    const text = if (raw) data.string else try format.renderAlloc(arena, data, globals.format);
    if (globals.token_count) return output.print("{d}\n", .{format.estimateTokens(text)});
    try output.writeAll(text);
}

fn usageError(arena: std.mem.Allocator, output: *Writer, globals: parse.Globals, message: []const u8) ExecuteError!u8 {
    var root = value.object();
    try value.put(
        arena,
        &root,
        "error",
        try framework.failureValue(arena, .{ .code = "INVALID_USAGE", .message = message }),
    );
    try emit(arena, output, globals, root);
    return 2;
}

/// `--llms` and `--schema`. Returns false when neither flag is set.
fn emitManifest(arena: std.mem.Allocator, output: *Writer, parsed: parse.Parsed) ExecuteError!bool {
    const globals = parsed.globals;
    if (globals.schema or (globals.llms and globals.format_set and globals.format != .md)) {
        const schema = if (parsed.command) |command|
            try manifest.commandSchema(arena, command)
        else
            try manifest.cliSchema(arena, &cli);
        var with_format = globals;
        if (!globals.format_set) with_format.format = .json;
        try emit(arena, output, with_format, schema);
        return true;
    }
    if (!globals.llms) return false;
    var text = Writer.Allocating.init(arena);
    manifest.llms(&text.writer, &cli, parsed.command) catch return error.OutOfMemory;
    var as_text = globals;
    as_text.format_set = false;
    try emit(arena, output, as_text, value.str(text.written()));
    return true;
}

fn runCommand(
    arena: std.mem.Allocator,
    env: framework.Env,
    output: *Writer,
    parsed: parse.Parsed,
    command: *const framework.Command,
) ExecuteError!u8 {
    const globals = parsed.globals;
    const outcome = framework.invoke(arena, env, &cli, command, parsed.params);
    if (globals.full_output) {
        try emit(arena, output, globals, try framework.envelope(arena, outcome));
        return if (outcome.ok()) 0 else 1;
    }
    if (outcome.failure) |failure| {
        var root = value.object();
        try value.put(arena, &root, "error", try framework.failureValue(arena, failure));
        try emit(arena, output, globals, root);
        return 1;
    }
    const data = if (globals.filter) |spec| try format.filter(arena, outcome.data, spec) else outcome.data;
    try emit(arena, output, globals, data);
    return 0;
}

/// Run the CLI for `argv` (without the program name). Returns the exit code:
/// 0 on success, 1 when a command fails, 2 on invalid usage.
pub fn execute(
    arena: std.mem.Allocator,
    env: framework.Env,
    argv: []const []const u8,
    input: *Reader,
    output: *Writer,
) ExecuteError!u8 {
    var diagnostic = parse.Diagnostic{};
    const parsed = parse.parse(arena, &cli, argv, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUsage => return usageError(arena, output, .{}, diagnostic.message),
    };
    const globals = parsed.globals;
    if (globals.mcp) {
        try mcp.serve(env, &cli, input, output);
        return 0;
    }
    if (globals.version) {
        try output.print("{s}\n", .{cli.version});
        return 0;
    }
    if (try emitManifest(arena, output, parsed)) return 0;
    const command = parsed.command orelse {
        try manifest.help(output, &cli);
        return 0;
    };
    if (globals.help) {
        try manifest.commandHelp(output, &cli, command);
        return 0;
    }
    return runCommand(arena, env, output, parsed, command);
}

/// Process entry point: wire stdin, stdout and argv to `execute` and exit with its code.
pub fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.alloc([]const u8, args.len -| 1);
    for (argv, 0..) |*slot, i| slot.* = args[i + 1];

    var stdout_buffer: [16 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    var stdin_buffer: [64 * 1024]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().reader(init.io, &stdin_buffer);

    const env = framework.Env{ .gpa = init.gpa, .io = init.io, .environ = init.environ_map };
    const code = try execute(arena, env, argv, &stdin_reader.interface, &stdout_writer.interface);
    try stdout_writer.interface.flush();
    if (code != 0) std.process.exit(code);
}

const testing = std.testing;

const Run = struct {
    code: u8,
    text: []const u8,
};

fn runWithInput(arena: std.mem.Allocator, argv: []const []const u8, stdin: []const u8) !Run {
    var input = Reader.fixed(stdin);
    var output = Writer.Allocating.init(arena);
    const env = framework.Env{ .gpa = testing.allocator, .io = testing.io };
    const code = try execute(arena, env, argv, &input, &output.writer);
    return .{ .code = code, .text = output.written() };
}

fn runArgs(arena: std.mem.Allocator, argv: []const []const u8) !Run {
    return runWithInput(arena, argv, "");
}

const return_42 = "0x602a60005260206000f3";

test "sim prints TOON by default and JSON with --json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const toon = try runArgs(arena, &.{ "sim", "--code", return_42 });
    try testing.expectEqual(@as(u8, 0), toon.code);
    try testing.expect(std.mem.startsWith(u8, toon.text, "success: true\nreverted: false\ngas_used: 21018\n"));
    try testing.expect(std.mem.indexOf(u8, toon.text, "logs[0]:\n") != null);

    const json = try runArgs(arena, &.{ "sim", "--code", return_42, "--json" });
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, json.text, .{});
    try testing.expect(parsed.object.get("success").?.bool);
    try testing.expectEqual(@as(i64, 21_018), parsed.object.get("gas_used").?.integer);
}

test "filter, full envelope and token count shape the output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const filtered = try runArgs(arena, &.{ "sim", "--code", return_42, "--filter-output", "success,gas_used" });
    try testing.expectEqualStrings("success: true\ngas_used: 21018\n", filtered.text);

    const full = try runArgs(arena, &.{ "sim", "--code", return_42, "--full-output", "--format", "json" });
    const envelope = try std.json.parseFromSliceLeaky(Value, arena, full.text, .{});
    try testing.expect(envelope.object.get("ok").?.bool);
    try testing.expect(envelope.object.get("data").?.object.get("success").?.bool);
    try testing.expectEqualStrings("sim", envelope.object.get("meta").?.object.get("command").?.string);
    try testing.expect(envelope.object.get("cta").?.array.items.len > 0);

    const counted = try runArgs(
        arena,
        &.{ "sim", "--code", return_42, "--filter-output", "success,gas_used", "--token-count" },
    );
    try testing.expectEqualStrings("8\n", counted.text);
}

test "a failed command exits 1 with a coded error; bad usage exits 2" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const failed = try runArgs(arena, &.{ "sim", "--code", "0xzz" });
    try testing.expectEqual(@as(u8, 1), failed.code);
    try testing.expect(std.mem.startsWith(u8, failed.text, "error:\n  code: INVALID_HEX\n"));

    const missing = try runArgs(arena, &.{ "sim", "--full-output", "--json" });
    try testing.expectEqual(@as(u8, 1), missing.code);
    const envelope = try std.json.parseFromSliceLeaky(Value, arena, missing.text, .{});
    try testing.expect(!envelope.object.get("ok").?.bool);
    try testing.expectEqualStrings("MISSING_ARGUMENT", envelope.object.get("error").?.object.get("code").?.string);

    const usage = try runArgs(arena, &.{"frobnicate"});
    try testing.expectEqual(@as(u8, 2), usage.code);
    try testing.expect(std.mem.indexOf(u8, usage.text, "INVALID_USAGE") != null);
}

test "help, version, llms and schema describe the real registry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const help = try runArgs(arena, &.{});
    try testing.expect(std.mem.indexOf(u8, help.text, "Usage: guillotine <command> [options]") != null);
    try testing.expect(std.mem.indexOf(u8, help.text, "  skills add   ") != null);
    const sim_help = try runArgs(arena, &.{ "sim", "--help" });
    try testing.expect(std.mem.indexOf(u8, sim_help.text, "--storage <array>") != null);

    const version = try runArgs(arena, &.{"--version"});
    try testing.expectEqualStrings(cli_options.version ++ "\n", version.text);

    const llms = try runArgs(arena, &.{"--llms"});
    try testing.expect(std.mem.startsWith(u8, llms.text, "# guillotine\n"));
    for ([_][]const u8{ "sim", "trace", "diff", "chains", "bench", "disasm", "skills add", "mcp add" }) |name| {
        const heading = try std.fmt.allocPrint(arena, "## guillotine {s}\n", .{name});
        try testing.expect(std.mem.indexOf(u8, llms.text, heading) != null);
    }
    const llms_json = try runArgs(arena, &.{ "--llms", "--format", "json" });
    const listing = try std.json.parseFromSliceLeaky(Value, arena, llms_json.text, .{});
    try testing.expectEqual(@as(usize, 9), listing.object.get("commands").?.array.items.len);

    const schema = try runArgs(arena, &.{ "sim", "--schema" });
    const sim_schema = try std.json.parseFromSliceLeaky(Value, arena, schema.text, .{});
    const input = sim_schema.object.get("input").?.object;
    try testing.expectEqualStrings("code", input.get("required").?.array.items[0].string);
    try testing.expect(input.get("properties").?.object.get("jit") != null);
    try testing.expect(sim_schema.object.get("output").?.object.get("properties").?.object.get("gas_used") != null);
}

test "chains, disasm and diff run end to end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chains = try runArgs(arena, &.{"chains"});
    try testing.expect(std.mem.startsWith(u8, chains.text, "count: 21\n"));
    try testing.expect(std.mem.indexOf(u8, chains.text, "chains[21]{name,chain_id,family,hardfork,") != null);
    try testing.expect(std.mem.indexOf(u8, chains.text, "robinhood,4663,") != null);
    try testing.expect(std.mem.indexOf(u8, chains.text, "robinhood-testnet") == null);
    const base = try runArgs(arena, &.{ "chains", "base", "--filter-output", "chain_id" });
    try testing.expectEqualStrings("chain_id: 8453\n", base.text);

    const disasm = try runArgs(arena, &.{ "disasm", "--code", "0x600456fe5b00" });
    try testing.expect(std.mem.indexOf(u8, disasm.text, "jumpdests[1]: 4\n") != null);
    try testing.expect(std.mem.indexOf(u8, disasm.text, "  0,PUSH1,0x04\n") != null);

    const diff = try runArgs(arena, &.{ "diff", "--code", return_42, "--filter-output", "parity,mismatches" });
    try testing.expectEqualStrings("parity: true\nmismatches[0]:\n", diff.text);
}

test "completions prints the raw script" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try runArgs(arena_state.allocator(), &.{ "completions", "bash" });
    try testing.expect(std.mem.startsWith(u8, out.text, "# bash completion for guillotine."));
}

const mcp_session =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}
    \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
    \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"sim","arguments":{"code":"0x602a5f5260205ff3"}}}
    \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"chains","arguments":{"chain":"base"}}}
    \\{"jsonrpc":"2.0","id":5,"method":"ping"}
    \\
;

test "--mcp serves initialize, tools/list and tools/call for sim and chains" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try runWithInput(arena, &.{"--mcp"}, mcp_session);
    try testing.expectEqual(@as(u8, 0), out.code);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.text, "\n"), '\n');
    var replies: [5]Value = undefined;
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        try testing.expect(count < replies.len);
        replies[count] = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
    }
    try testing.expectEqual(@as(usize, 5), count);
    try testing.expectEqualStrings(
        "guillotine",
        replies[0].object.get("result").?.object.get("serverInfo").?.object.get("name").?.string,
    );
    const tools = replies[1].object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(@as(usize, 6), tools.len);
    try testing.expectEqualStrings("sim", tools[0].object.get("name").?.string);
    const sim = replies[2].object.get("result").?.object;
    try testing.expect(!sim.get("isError").?.bool);
    // The PUSH0 form of return_42: two PUSH0 (2 gas) replace two PUSH1 (3 gas).
    try testing.expectEqual(@as(i64, 21_016), sim.get("structuredContent").?.object.get("gas_used").?.integer);
    try testing.expect(
        std.mem.startsWith(u8, sim.get("content").?.array.items[0].object.get("text").?.string, "success: true\n"),
    );
    const base = replies[3].object.get("result").?.object.get("structuredContent").?.object;
    try testing.expectEqual(@as(i64, 8453), base.get("chain_id").?.integer);
    try testing.expectEqual(@as(usize, 0), replies[4].object.get("result").?.object.count());
}

test {
    _ = @import("builtins.zig");
    _ = @import("cmd_diff.zig");
    _ = @import("cmd_exec.zig");
    _ = @import("cmd_info.zig");
    _ = @import("commands.zig");
    _ = @import("completions.zig");
    _ = @import("exec.zig");
    _ = @import("format.zig");
    _ = @import("format_text.zig");
    _ = @import("framework.zig");
    _ = @import("manifest.zig");
    _ = @import("mcp.zig");
    _ = @import("parse.zig");
    _ = @import("value.zig");
}
