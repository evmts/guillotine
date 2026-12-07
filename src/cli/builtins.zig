//! Built-in distribution commands: `skills add`, `mcp add` and `completions`.
//!
//! They make the binary install itself into an agent: as a Skill (a generated
//! `SKILL.md`), as an MCP server entry in a client's configuration, or as shell
//! completions.
const std = @import("std");
const framework = @import("framework.zig");
const format = @import("format.zig");
const manifest = @import("manifest.zig");
const completions_script = @import("completions.zig");
const value = @import("value.zig");

const Value = value.Value;
const Context = framework.Context;
const Dir = std.Io.Dir;
const Writer = std.Io.Writer;

/// Largest client configuration file `mcp add` will read and rewrite.
const max_config_bytes = 4 * 1024 * 1024;

fn home(ctx: *Context) ![]const u8 {
    const environ = ctx.env.environ orelse return ctx.fail("NO_HOME", "HOME is not available here; pass --dir", .{});
    return environ.get("HOME") orelse ctx.fail("NO_HOME", "HOME is not set; pass --dir", .{});
}

/// Create the parent directory of `path`, then write `data` to it.
fn writeFile(ctx: *Context, path: []const u8, data: []const u8) !void {
    const io = ctx.env.io;
    if (std.fs.path.dirname(path)) |parent| {
        Dir.cwd().createDirPath(io, parent) catch |err|
            return ctx.fail("WRITE_FAILED", "cannot create {s}: {s}", .{ parent, @errorName(err) });
    }
    Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch |err|
        return ctx.fail("WRITE_FAILED", "cannot write {s}: {s}", .{ path, @errorName(err) });
}

fn nextSteps(arena: std.mem.Allocator, steps: []const []const u8) !Value {
    var next = value.array(arena);
    for (steps) |step| try value.push(&next, value.str(step));
    return next;
}

/// `guillotine skills add`.
pub fn skillsAdd(ctx: *Context) anyerror!Value {
    const arena = ctx.arena;
    const root = if (ctx.str("dir")) |dir|
        dir
    else if (ctx.flag("global"))
        try std.fs.path.join(arena, &.{ try home(ctx), ".agents", "skills" })
    else
        try std.fs.path.join(arena, &.{ ".agents", "skills" });
    const path = try std.fs.path.join(arena, &.{ root, ctx.cli.name, "SKILL.md" });

    var body = Writer.Allocating.init(arena);
    manifest.skill(&body.writer, ctx.cli) catch return error.OutOfMemory;
    const text = body.written();
    try writeFile(ctx, path, text);

    var out = value.object();
    try value.put(arena, &out, "installed", value.boolean(true));
    try value.put(arena, &out, "skill", value.str(ctx.cli.name));
    try value.put(arena, &out, "path", value.str(path));
    try value.put(arena, &out, "bytes", try value.int(arena, text.len));
    try value.put(arena, &out, "tokens", try value.int(arena, format.estimateTokens(text)));
    try value.put(arena, &out, "next", try nextSteps(arena, &.{
        "guillotine mcp add --client claude",
        "guillotine sim --code 0x602a60005260206000f3",
    }));
    return out;
}

const Client = enum { claude, codex, cursor, json };

fn serverEntry(arena: std.mem.Allocator, command: []const u8) !Value {
    var entry = value.object();
    try value.put(arena, &entry, "command", value.str(command));
    var args = value.array(arena);
    try value.push(&args, value.str("--mcp"));
    try value.put(arena, &entry, "args", args);
    return entry;
}

/// Read a JSON configuration file. A missing file is an empty object; a file
/// that is not a JSON object is an error, never overwritten.
fn readJsonConfig(ctx: *Context, path: []const u8) !Value {
    const limit: std.Io.Limit = .limited(max_config_bytes);
    const text = Dir.cwd().readFileAlloc(ctx.env.io, path, ctx.arena, limit) catch |err| switch (err) {
        error.FileNotFound => return value.object(),
        else => return ctx.fail("READ_FAILED", "cannot read {s}: {s}", .{ path, @errorName(err) }),
    };
    const parsed = std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{}) catch
        return ctx.fail("INVALID_CONFIG", "{s} is not valid JSON; fix it or remove it first", .{path});
    if (parsed != .object) return ctx.fail("INVALID_CONFIG", "{s} is not a JSON object", .{path});
    return parsed;
}

/// Set `mcpServers.<name>` in the JSON config at `path`, keeping every other key.
fn registerJson(ctx: *Context, path: []const u8, entry: Value) !void {
    const arena = ctx.arena;
    var config = try readJsonConfig(ctx, path);
    var servers = value.get(config, "mcpServers") orelse value.object();
    if (servers != .object) return ctx.fail("INVALID_CONFIG", "mcpServers in {s} is not an object", .{path});
    try value.put(arena, &servers, ctx.cli.name, entry);
    try value.put(arena, &config, "mcpServers", servers);
    var text = Writer.Allocating.init(arena);
    std.json.Stringify.value(config, .{ .whitespace = .indent_2 }, &text.writer) catch return error.OutOfMemory;
    text.writer.writeByte('\n') catch return error.OutOfMemory;
    try writeFile(ctx, path, text.written());
}

fn codexBlock(arena: std.mem.Allocator, name: []const u8, command: []const u8) ![]const u8 {
    var text = Writer.Allocating.init(arena);
    text.writer.print("[mcp_servers.{s}]\ncommand = ", .{name}) catch return error.OutOfMemory;
    std.json.Stringify.encodeJsonString(command, .{}, &text.writer) catch return error.OutOfMemory;
    text.writer.writeAll("\nargs = [\"--mcp\"]\n") catch return error.OutOfMemory;
    return text.written();
}

/// Append the server table to Codex's TOML config. Returns false when a table of
/// that name is already there, which is left as it is.
fn registerCodex(ctx: *Context, path: []const u8, block: []const u8) !bool {
    const arena = ctx.arena;
    const limit: std.Io.Limit = .limited(max_config_bytes);
    const existing: []const u8 = Dir.cwd().readFileAlloc(ctx.env.io, path, arena, limit) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return ctx.fail("READ_FAILED", "cannot read {s}: {s}", .{ path, @errorName(err) }),
    };
    const header = block[0 .. std.mem.indexOfScalar(u8, block, '\n') orelse block.len];
    if (std.mem.indexOf(u8, existing, header) != null) return false;
    const ends_line = std.mem.endsWith(u8, existing, "\n");
    const separator: []const u8 = if (existing.len == 0) "" else if (ends_line) "\n" else "\n\n";
    try writeFile(ctx, path, try std.mem.concat(arena, u8, &.{ existing, separator, block }));
    return true;
}

fn configPath(ctx: *Context, client: Client) !?[]const u8 {
    const arena = ctx.arena;
    const dir = ctx.str("dir");
    return switch (client) {
        .json => null,
        .claude => try std.fs.path.join(arena, &.{ dir orelse ".", ".mcp.json" }),
        .cursor => try std.fs.path.join(arena, &.{ dir orelse ".", ".cursor", "mcp.json" }),
        .codex => try std.fs.path.join(arena, &.{ dir orelse try home(ctx), ".codex", "config.toml" }),
    };
}

/// `guillotine mcp add`.
pub fn mcpAdd(ctx: *Context) anyerror!Value {
    const arena = ctx.arena;
    const client = std.meta.stringToEnum(Client, ctx.str("client") orelse "json") orelse
        return ctx.fail("INVALID_ARGUMENT", "--client must be claude, codex, cursor or json", .{});
    const command = ctx.str("command") orelse ctx.cli.name;
    const dry_run = ctx.flag("dry-run") or client == .json;
    const entry = try serverEntry(arena, command);

    var out = value.object();
    try value.put(arena, &out, "client", value.str(@tagName(client)));
    const path = try configPath(ctx, client);
    var registered = false;
    if (path) |file| {
        try value.put(arena, &out, "path", value.str(file));
        if (!dry_run) {
            if (client == .codex) {
                registered = try registerCodex(ctx, file, try codexBlock(arena, ctx.cli.name, command));
                try value.put(arena, &out, "already_present", value.boolean(!registered));
            } else {
                try registerJson(ctx, file, entry);
                registered = true;
            }
        }
    }
    try value.put(arena, &out, "registered", value.boolean(registered));
    try value.put(arena, &out, "dry_run", value.boolean(dry_run));
    if (client == .codex) {
        try value.put(arena, &out, "config", value.str(try codexBlock(arena, ctx.cli.name, command)));
    } else {
        var servers = value.object();
        try value.put(arena, &servers, ctx.cli.name, entry);
        var config = value.object();
        try value.put(arena, &config, "mcpServers", servers);
        try value.put(arena, &out, "config", config);
    }
    try value.put(arena, &out, "next", try nextSteps(arena, &.{
        "guillotine skills add",
        "guillotine --llms",
    }));
    return out;
}

/// `guillotine completions <shell>`. Returns the script as a bare string.
pub fn completions(ctx: *Context) anyerror!Value {
    const name = ctx.str("shell") orelse return ctx.fail("MISSING_ARGUMENT", "missing shell", .{});
    const shell = std.meta.stringToEnum(completions_script.Shell, name) orelse
        return ctx.fail("INVALID_ARGUMENT", "shell must be bash, zsh or fish", .{});
    var text = Writer.Allocating.init(ctx.arena);
    completions_script.write(&text.writer, ctx.cli, shell) catch return error.OutOfMemory;
    return value.str(text.written());
}

const testing = std.testing;

const test_cli = framework.Cli{
    .name = "guillotine",
    .version = "1.2.3",
    .description = "test",
    .commands = &.{
        .{ .name = "sim", .description = "Execute bytecode", .run = completions },
    },
};

const TestDir = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,

    fn init(arena: std.mem.Allocator) !TestDir {
        const tmp = std.testing.tmpDir(.{});
        return .{ .tmp = tmp, .path = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path }) };
    }
};

fn context(arena: std.mem.Allocator, pairs: []const [2][]const u8) !Context {
    var params: value.ObjectMap = .empty;
    for (pairs) |pair| {
        const item: Value = if (std.mem.eql(u8, pair[1], "true")) value.boolean(true) else value.str(pair[1]);
        try params.put(arena, pair[0], item);
    }
    return .{
        .arena = arena,
        .env = .{ .gpa = testing.allocator, .io = testing.io },
        .cli = &test_cli,
        .params = params,
    };
}

fn readBack(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(max_config_bytes));
}

test "skills add writes a generated SKILL.md under the skills directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try TestDir.init(arena);
    defer dir.tmp.cleanup();

    var ctx = try context(arena, &.{.{ "dir", dir.path }});
    const out = try skillsAdd(&ctx);
    try testing.expect(out.object.get("installed").?.bool);
    const path = out.object.get("path").?.string;
    try testing.expect(std.mem.endsWith(u8, path, "guillotine/SKILL.md"));
    const text = try readBack(arena, path);
    try testing.expect(std.mem.startsWith(u8, text, "---\nname: guillotine\n"));
    try testing.expect(std.mem.indexOf(u8, text, "## guillotine sim") != null);
    try testing.expectEqual(@as(i64, @intCast(text.len)), out.object.get("bytes").?.integer);
    try testing.expect(out.object.get("next").?.array.items.len > 0);

    // Running it again replaces the file with the same content.
    var again = try context(arena, &.{.{ "dir", dir.path }});
    _ = try skillsAdd(&again);
    try testing.expectEqualStrings(text, try readBack(arena, path));
}

test "skills add --global needs HOME" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try context(arena_state.allocator(), &.{.{ "global", "true" }});
    try testing.expectError(error.CommandFailed, skillsAdd(&ctx));
    try testing.expectEqualStrings("NO_HOME", ctx.failure.?.code);
}

test "mcp add prints the generic JSON config without writing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try context(arena_state.allocator(), &.{});
    const out = try mcpAdd(&ctx);
    try testing.expect(!out.object.get("registered").?.bool);
    try testing.expect(out.object.get("path") == null);
    const server = out.object.get("config").?.object.get("mcpServers").?.object.get("guillotine").?.object;
    try testing.expectEqualStrings("guillotine", server.get("command").?.string);
    try testing.expectEqualStrings("--mcp", server.get("args").?.array.items[0].string);
}

test "mcp add --client claude merges into .mcp.json and keeps other servers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try TestDir.init(arena);
    defer dir.tmp.cleanup();
    const path = try std.fs.path.join(arena, &.{ dir.path, ".mcp.json" });
    try Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = "{\"mcpServers\":{\"other\":{\"command\":\"other\"}},\"keep\":1}",
    });

    var dry = try context(arena, &.{ .{ "client", "claude" }, .{ "dir", dir.path }, .{ "dry-run", "true" } });
    const preview = try mcpAdd(&dry);
    try testing.expect(!preview.object.get("registered").?.bool);
    try testing.expect(std.mem.indexOf(u8, try readBack(arena, path), "guillotine") == null);

    var ctx = try context(
        arena,
        &.{ .{ "client", "claude" }, .{ "dir", dir.path }, .{ "command", "/opt/guillotine" } },
    );
    const out = try mcpAdd(&ctx);
    try testing.expect(out.object.get("registered").?.bool);
    const config = try std.json.parseFromSliceLeaky(Value, arena, try readBack(arena, path), .{});
    try testing.expectEqual(@as(i64, 1), config.object.get("keep").?.integer);
    const servers = config.object.get("mcpServers").?.object;
    try testing.expect(servers.get("other") != null);
    try testing.expectEqualStrings("/opt/guillotine", servers.get("guillotine").?.object.get("command").?.string);
}

test "mcp add --client cursor creates .cursor/mcp.json and refuses invalid JSON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try TestDir.init(arena);
    defer dir.tmp.cleanup();
    var ctx = try context(arena, &.{ .{ "client", "cursor" }, .{ "dir", dir.path } });
    const out = try mcpAdd(&ctx);
    const path = out.object.get("path").?.string;
    try testing.expect(std.mem.endsWith(u8, path, ".cursor/mcp.json"));
    try testing.expect(std.mem.indexOf(u8, try readBack(arena, path), "\"--mcp\"") != null);

    try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{broken" });
    var broken = try context(arena, &.{ .{ "client", "cursor" }, .{ "dir", dir.path } });
    try testing.expectError(error.CommandFailed, mcpAdd(&broken));
    try testing.expectEqualStrings("INVALID_CONFIG", broken.failure.?.code);
    try testing.expectEqualStrings("{broken", try readBack(arena, path));
}

test "mcp add --client codex appends one TOML table and is idempotent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try TestDir.init(arena);
    defer dir.tmp.cleanup();
    const path = try std.fs.path.join(arena, &.{ dir.path, ".codex", "config.toml" });
    try Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
    try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "model = \"x\"" });

    var ctx = try context(arena, &.{ .{ "client", "codex" }, .{ "dir", dir.path } });
    const out = try mcpAdd(&ctx);
    try testing.expect(out.object.get("registered").?.bool);
    const text = try readBack(arena, path);
    try testing.expectEqualStrings(
        "model = \"x\"\n\n[mcp_servers.guillotine]\ncommand = \"guillotine\"\nargs = [\"--mcp\"]\n",
        text,
    );

    var again = try context(arena, &.{ .{ "client", "codex" }, .{ "dir", dir.path } });
    const second = try mcpAdd(&again);
    try testing.expect(!second.object.get("registered").?.bool);
    try testing.expect(second.object.get("already_present").?.bool);
    try testing.expectEqualStrings(text, try readBack(arena, path));
}

test "completions returns a script for each shell and rejects others" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "bash", "zsh", "fish" }) |shell| {
        var ctx = try context(arena, &.{.{ "shell", shell }});
        const out = try completions(&ctx);
        try testing.expect(std.mem.indexOf(u8, out.string, "guillotine") != null);
    }
    var bad = try context(arena, &.{.{ "shell", "tcsh" }});
    try testing.expectError(error.CommandFailed, completions(&bad));
}
