//! Native stdio MCP server: newline-delimited JSON-RPC 2.0 over stdin/stdout.
//!
//! `tools/list` is generated from the same command registry as `--help`, and
//! `tools/call` runs a command in-process through `framework.invoke`, the path the
//! command line uses. Nothing is spawned and no runtime is loaded.
const std = @import("std");
const framework = @import("framework.zig");
const format = @import("format.zig");
const manifest = @import("manifest.zig");
const value = @import("value.zig");

const Value = value.Value;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Protocol revision answered when the client does not name one.
pub const protocol_version = "2025-06-18";
/// Longest accepted request line. Contract bytecode is at most 24 KiB (48 KiB of
/// hex), so this leaves room for large calldata while bounding memory.
const max_line_bytes = 16 * 1024 * 1024;

const parse_error = -32700;
const invalid_request = -32600;
const method_not_found = -32601;
const invalid_params = -32602;

fn response(arena: std.mem.Allocator, id: Value) !Value {
    var message = value.object();
    try value.put(arena, &message, "jsonrpc", value.str("2.0"));
    try value.put(arena, &message, "id", id);
    return message;
}

fn errorResponse(arena: std.mem.Allocator, id: Value, code: i64, message_text: []const u8) !Value {
    var message = try response(arena, id);
    var failure = value.object();
    try value.put(arena, &failure, "code", Value{ .integer = code });
    try value.put(arena, &failure, "message", value.str(message_text));
    try value.put(arena, &message, "error", failure);
    return message;
}

fn resultResponse(arena: std.mem.Allocator, id: Value, result: Value) !Value {
    var message = try response(arena, id);
    try value.put(arena, &message, "result", result);
    return message;
}

fn initializeResult(arena: std.mem.Allocator, cli: *const framework.Cli, params: ?Value) !Value {
    const requested = if (params) |given| value.get(given, "protocolVersion") else null;
    const version = if (requested != null and requested.? == .string) requested.?.string else protocol_version;
    var result = value.object();
    try value.put(arena, &result, "protocolVersion", value.str(version));
    var capabilities = value.object();
    try value.put(arena, &capabilities, "tools", value.object());
    try value.put(arena, &result, "capabilities", capabilities);
    var info = value.object();
    try value.put(arena, &info, "name", value.str(cli.name));
    try value.put(arena, &info, "version", value.str(cli.version));
    try value.put(arena, &result, "serverInfo", info);
    try value.put(arena, &result, "instructions", value.str(cli.description));
    return result;
}

fn toolsList(arena: std.mem.Allocator, cli: *const framework.Cli) !Value {
    var tools = value.array(arena);
    for (cli.commands) |*command| {
        if (!command.tool) continue;
        var tool = value.object();
        try value.put(arena, &tool, "name", value.str(command.name));
        try value.put(arena, &tool, "description", value.str(command.description));
        try value.put(arena, &tool, "inputSchema", try manifest.inputSchema(arena, command));
        try value.push(&tools, tool);
    }
    var result = value.object();
    try value.put(arena, &result, "tools", tools);
    return result;
}

/// Run the tool named in `params`. A failed command is a successful JSON-RPC
/// response with `isError: true`, as MCP specifies, so the model can read the error.
fn toolsCall(
    arena: std.mem.Allocator,
    env: framework.Env,
    cli: *const framework.Cli,
    id: Value,
    params: ?Value,
) !Value {
    const given = params orelse return errorResponse(arena, id, invalid_params, "tools/call needs params");
    const name = value.get(given, "name") orelse return errorResponse(
        arena,
        id,
        invalid_params,
        "tools/call needs a tool name",
    );
    if (name != .string) return errorResponse(arena, id, invalid_params, "tool name must be a string");
    const command = cli.find(name.string);
    if (command == null or !command.?.tool) {
        const text = try std.fmt.allocPrint(arena, "unknown tool '{s}'", .{name.string});
        return errorResponse(arena, id, invalid_params, text);
    }
    const arguments: value.ObjectMap = if (value.get(given, "arguments")) |args| switch (args) {
        .object => |fields| fields,
        .null => .empty,
        else => return errorResponse(arena, id, invalid_params, "tool arguments must be an object"),
    } else .empty;

    const outcome = framework.invoke(arena, env, cli, command.?, arguments);
    var payload = value.object();
    if (outcome.failure) |failure| {
        try value.put(arena, &payload, "error", try framework.failureValue(arena, failure));
    } else {
        payload = if (outcome.data == .object) outcome.data else wrapped: {
            var holder = value.object();
            try value.put(arena, &holder, "result", outcome.data);
            break :wrapped holder;
        };
    }
    var block = value.object();
    try value.put(arena, &block, "type", value.str("text"));
    try value.put(arena, &block, "text", value.str(try format.renderAlloc(arena, payload, .toon)));
    var content = value.array(arena);
    try value.push(&content, block);
    var result = value.object();
    try value.put(arena, &result, "content", content);
    try value.put(arena, &result, "structuredContent", payload);
    try value.put(arena, &result, "isError", value.boolean(!outcome.ok()));
    return resultResponse(arena, id, result);
}

/// Validate the wire envelope before dispatching any command.
fn validEnvelope(message: Value) bool {
    const version = value.get(message, "jsonrpc") orelse return false;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return false;
    if (value.get(message, "id")) |id| {
        switch (id) {
            .string, .integer, .float, .number_string, .null => {},
            else => return false,
        }
    }
    if (value.get(message, "params")) |params| {
        if (params != .object and params != .array) return false;
    }
    return true;
}

/// Answer one JSON-RPC message. Returns null for a notification, which gets no reply.
pub fn handle(
    arena: std.mem.Allocator,
    env: framework.Env,
    cli: *const framework.Cli,
    line: []const u8,
) error{OutOfMemory}!?Value {
    const message = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try errorResponse(arena, .null, parse_error, "parse error: the line is not valid JSON"),
    };
    if (message != .object) return try errorResponse(arena, .null, invalid_request, "a request must be a JSON object");
    const id = value.get(message, "id");
    if (!validEnvelope(message)) {
        const safe_id: Value = if (id) |given| switch (given) {
            .string, .integer, .float, .number_string => given,
            else => .null,
        } else .null;
        return try errorResponse(arena, safe_id, invalid_request, "invalid JSON-RPC 2.0 envelope");
    }
    const method = value.get(message, "method") orelse {
        // A response to a request this server never sent: nothing to answer.
        if (value.get(message, "result") != null or value.get(message, "error") != null) return null;
        return try errorResponse(arena, id orelse .null, invalid_request, "request has no method");
    };
    if (method != .string) return try errorResponse(arena, id orelse .null, invalid_request, "method must be a string");
    const request_id = id orelse return null;
    const params = value.get(message, "params");
    const name = method.string;
    if (std.mem.eql(u8, name, "initialize")) {
        return try resultResponse(arena, request_id, try initializeResult(arena, cli, params));
    }
    if (std.mem.eql(u8, name, "ping")) return try resultResponse(arena, request_id, value.object());
    if (std.mem.eql(u8, name, "tools/list")) return try resultResponse(arena, request_id, try toolsList(arena, cli));
    if (std.mem.eql(u8, name, "tools/call")) return try toolsCall(arena, env, cli, request_id, params);
    const text = try std.fmt.allocPrint(arena, "method not found: {s}", .{name});
    return try errorResponse(arena, request_id, method_not_found, text);
}

pub const ServeError = error{ OutOfMemory, ReadFailed, WriteFailed };

/// Read one line into `line`. Returns false at end of input with nothing read.
fn readLine(input: *Reader, line: *Writer.Allocating) ServeError!bool {
    const count = input.streamDelimiterLimit(&line.writer, '\n', .limited(max_line_bytes)) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        error.WriteFailed => return error.OutOfMemory,
        // An oversized line cannot be resynchronized: stop serving.
        error.StreamTooLong => return error.ReadFailed,
    };
    const more = if (input.peekByte()) |_| true else |err| switch (err) {
        error.EndOfStream => false,
        error.ReadFailed => return error.ReadFailed,
    };
    if (more) input.toss(1);
    return more or count > 0;
}

/// Serve until `input` ends. Each request gets its own arena, released after
/// its response is flushed, so a long session does not accumulate memory.
pub fn serve(env: framework.Env, cli: *const framework.Cli, input: *Reader, output: *Writer) ServeError!void {
    while (true) {
        var arena_state = std.heap.ArenaAllocator.init(env.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var line = Writer.Allocating.init(arena);
        if (!try readLine(input, &line)) return;
        const text = std.mem.trim(u8, line.written(), " \t\r");
        if (text.len == 0) continue;
        const reply = try handle(arena, env, cli, text) orelse continue;
        try std.json.Stringify.value(reply, .{}, output);
        try output.writeByte('\n');
        try output.flush();
    }
}

const testing = std.testing;

fn echoRun(ctx: *framework.Context) anyerror!Value {
    if (ctx.flag("explode")) return ctx.fail("BOOM", "exploded", .{});
    var out = value.object();
    try value.put(ctx.arena, &out, "text", value.str(ctx.str("text") orelse ""));
    return out;
}

const test_cli = framework.Cli{
    .name = "guillotine",
    .version = "9.9.9",
    .description = "test server",
    .commands = &.{
        .{
            .name = "echo",
            .description = "Echo text",
            .options = &.{
                .{ .name = "text", .description = "Text", .required = true },
                .{ .name = "explode", .kind = .boolean, .description = "Fail" },
            },
            .run = echoRun,
        },
        .{ .name = "skills add", .description = "Built-in", .tool = false, .run = echoRun },
    },
};

fn testEnv() framework.Env {
    return .{ .gpa = testing.allocator, .io = testing.io };
}

fn ask(arena: std.mem.Allocator, line: []const u8) !?Value {
    return handle(arena, testEnv(), &test_cli, line);
}

test "initialize echoes the client protocol version and advertises tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = (try ask(arena,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{}}}
    )).?;
    try testing.expectEqualStrings("2.0", reply.object.get("jsonrpc").?.string);
    try testing.expectEqual(@as(i64, 1), reply.object.get("id").?.integer);
    const result = reply.object.get("result").?.object;
    try testing.expectEqualStrings("2024-11-05", result.get("protocolVersion").?.string);
    try testing.expect(result.get("capabilities").?.object.get("tools") != null);
    try testing.expectEqualStrings("guillotine", result.get("serverInfo").?.object.get("name").?.string);
    try testing.expectEqualStrings("9.9.9", result.get("serverInfo").?.object.get("version").?.string);

    const bare = (try ask(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\"}")).?;
    try testing.expectEqualStrings(
        protocol_version,
        bare.object.get("result").?.object.get("protocolVersion").?.string,
    );
}

test "notifications get no reply and ping gets an empty result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect((try ask(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);
    try testing.expect((try ask(arena, "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{}}")) == null);
    const pong = (try ask(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"p\",\"method\":\"ping\"}")).?;
    try testing.expectEqualStrings("p", pong.object.get("id").?.string);
    try testing.expectEqual(@as(usize, 0), pong.object.get("result").?.object.count());
}

test "tools/list exposes commands with input schemas and hides built-ins" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const reply = (try ask(arena_state.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    const tools = reply.object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(@as(usize, 1), tools.len);
    try testing.expectEqualStrings("echo", tools[0].object.get("name").?.string);
    const schema = tools[0].object.get("inputSchema").?.object;
    try testing.expectEqualStrings("object", schema.get("type").?.string);
    try testing.expectEqualStrings("text", schema.get("required").?.array.items[0].string);
}

test "tools/call returns TOON text and structured content" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const reply = (try ask(arena_state.allocator(),
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}
    )).?;
    const result = reply.object.get("result").?.object;
    try testing.expect(!result.get("isError").?.bool);
    try testing.expectEqualStrings("text: hi\n", result.get("content").?.array.items[0].object.get("text").?.string);
    try testing.expectEqualStrings("hi", result.get("structuredContent").?.object.get("text").?.string);
}

test "tools/call reports command failures as isError results" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const failed = (try ask(arena,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call",
        \\ "params":{"name":"echo","arguments":{"text":"x","explode":true}}}
    )).?;
    const result = failed.object.get("result").?.object;
    try testing.expect(result.get("isError").?.bool);
    try testing.expectEqualStrings(
        "BOOM",
        result.get("structuredContent").?.object.get("error").?.object.get("code").?.string,
    );

    const missing = (try ask(arena,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo"}}
    )).?;
    try testing.expect(missing.object.get("result").?.object.get("isError").?.bool);
}

test "protocol errors use JSON-RPC error codes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { line: []const u8, code: i64 }{
        .{ .line = "{not json", .code = parse_error },
        .{ .line = "[1,2]", .code = invalid_request },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":1}", .code = invalid_request },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/list\"}", .code = method_not_found },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}", .code = invalid_params },
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}",
            .code = invalid_params,
        },
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"skills add\"}}",
            .code = invalid_params,
        },
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
                "\"params\":{\"name\":\"echo\",\"arguments\":[]}}",
            .code = invalid_params,
        },
    };
    for (cases) |case| {
        const reply = (try ask(arena, case.line)).?;
        try testing.expectEqual(case.code, reply.object.get("error").?.object.get("code").?.integer);
    }
}

test "serve answers a session line by line and stops at end of input" {
    const session =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}
    ;
    var input = Reader.fixed(session);
    var output = Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    try serve(testEnv(), &test_cli, &input, &output.writer);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output.written(), "\n"), '\n');
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ids: [3]i64 = undefined;
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        const reply = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), line, .{});
        try testing.expect(reply.object.get("result") != null);
        if (count < ids.len) ids[count] = reply.object.get("id").?.integer;
    }
    try testing.expectEqual(@as(usize, 3), count);
    try testing.expectEqualSlices(i64, &.{ 1, 2, 3 }, &ids);
}

test "MCP rejects invalid JSON-RPC envelopes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const cases = [_][]const u8{
        \\{"id":1,"method":"ping"}
        ,
        \\{"jsonrpc":"1.0","id":1,"method":"ping"}
        ,
        \\{"jsonrpc":"2.0","id":{},"method":"ping"}
        ,
        \\{"jsonrpc":"2.0","id":1,"method":"ping","params":false}
        ,
        \\{}
        ,
    };
    for (cases) |line| {
        const response_value = try ask(arena_state.allocator(), line);
        try testing.expect(response_value != null);
        const reply = response_value.?;
        try testing.expect(reply.object.get("error") != null);
        try testing.expectEqual(invalid_request, reply.object.get("error").?.object.get("code").?.integer);
    }
}
