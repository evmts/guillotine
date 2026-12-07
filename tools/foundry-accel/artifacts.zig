//! Reads a Foundry project: the `foundry.toml` settings the accelerator honours
//! and every compiled contract artifact under the `out` directory.
const std = @import("std");
const abi = @import("abi.zig");

pub const Kind = enum { setup, unit, fuzz, invariant, other };

pub const Function = struct {
    name: []const u8,
    /// Canonical signature, e.g. `testFuzz_Add(uint8,uint8)`.
    signature: []const u8,
    selector: [4]u8,
    params: []const abi.Param,
    /// First parameter type the ABI encoder does not support, if any.
    unsupported_type: ?[]const u8,
    /// False for `view` and `pure` functions.
    mutates: bool,
    kind: Kind,
};

/// A byte range of the runtime code that holds an immutable value.
pub const Range = struct { start: usize, len: usize };

pub const Contract = struct {
    /// `<source file>:<contract name>`, e.g. `Counter.t.sol:CounterTest`.
    label: []const u8,
    name: []const u8,
    creation: []const u8,
    runtime: []const u8,
    immutables: []const Range,
    /// True when the creation code still has unlinked library placeholders.
    unlinked: bool,
    functions: []const Function,

    pub fn find(self: *const Contract, name: []const u8) ?*const Function {
        for (self.functions) |*function| {
            if (std.mem.eql(u8, function.name, name) and function.params.len == 0) return function;
        }
        return null;
    }

    pub fn isSuite(self: *const Contract) bool {
        if (self.creation.len == 0 and !self.unlinked) return false;
        for (self.functions) |function| switch (function.kind) {
            .unit, .fuzz, .invariant => return true,
            .setup, .other => {},
        };
        return false;
    }

    /// Whether `code` is this contract's runtime code, ignoring immutable values.
    pub fn matchesRuntime(self: *const Contract, code: []const u8) bool {
        if (self.runtime.len == 0 or code.len != self.runtime.len) return false;
        var cursor: usize = 0;
        while (cursor < code.len) : (cursor += 1) {
            if (self.inImmutable(cursor)) continue;
            if (code[cursor] != self.runtime[cursor]) return false;
        }
        return true;
    }

    fn inImmutable(self: *const Contract, offset: usize) bool {
        for (self.immutables) |range| {
            if (offset >= range.start and offset - range.start < range.len) return true;
        }
        return false;
    }
};

/// The `foundry.toml` settings the accelerator reads, with Foundry's defaults.
pub const Config = struct {
    out: []const u8 = "out",
    fuzz_runs: u64 = 256,
    fuzz_seed: ?u64 = null,
    invariant_runs: u64 = 256,
    invariant_depth: u32 = 500,
};

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    config: Config,
    contracts: []const Contract,

    pub fn deinit(self: *Project) void {
        self.arena.deinit();
    }
};

pub const LoadError = error{ ArtifactsNotFound, NoArtifacts };

/// Load the project at `root`. `out_override` replaces the `out` setting.
pub fn load(gpa: std.mem.Allocator, io: std.Io, root: []const u8, out_override: ?[]const u8) !Project {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var root_dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer root_dir.close(io);

    var config = Config{};
    if (root_dir.readFileAlloc(io, "foundry.toml", allocator, .limited(1 << 20))) |text| {
        config = try parseConfig(allocator, text);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    if (out_override) |path| config.out = path;

    var out_dir = root_dir.openDir(io, config.out, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.ArtifactsNotFound,
        else => return err,
    };
    defer out_dir.close(io);
    var contracts: std.ArrayList(Contract) = .empty;
    var walker = try out_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".json")) continue;
        if (std.mem.startsWith(u8, entry.path, "build-info")) continue;
        const bytes = try out_dir.readFileAlloc(io, entry.path, gpa, .limited(256 << 20));
        defer gpa.free(bytes);
        const source = std.Io.Dir.path.basename(std.Io.Dir.path.dirname(entry.path) orelse "");
        const name = entry.basename[0 .. entry.basename.len - ".json".len];
        const contract = try parseArtifact(allocator, gpa, source, name, bytes) orelse continue;
        try contracts.append(allocator, contract);
    }
    if (contracts.items.len == 0) return error.NoArtifacts;
    std.mem.sort(Contract, contracts.items, {}, lessThanLabel);
    return .{ .arena = arena, .config = config, .contracts = contracts.items };
}

fn lessThanLabel(_: void, a: Contract, b: Contract) bool {
    return std.mem.lessThan(u8, a.label, b.label);
}

/// Parse the settings of the default profile. Understands `[profile.default]`,
/// `[fuzz]`, `[invariant]`, their `[profile.default.*]` forms, and inline tables
/// such as `fuzz = { runs = 1000 }`. Other profiles and keys are ignored.
pub fn parseConfig(allocator: std.mem.Allocator, text: []const u8) !Config {
    var config = Config{};
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            section = std.mem.trim(u8, line, "[] \t");
            if (std.mem.startsWith(u8, section, "profile.default.")) section = section["profile.default.".len..];
            continue;
        }
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
        if (value.len != 0 and value[0] == '{') {
            if (!std.mem.eql(u8, section, "profile.default")) continue;
            var pairs = std.mem.splitScalar(u8, std.mem.trim(u8, value, "{} \t"), ',');
            while (pairs.next()) |pair| {
                const inner = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const inner_key = std.mem.trim(u8, pair[0..inner], " \t");
                try applySetting(allocator, &config, key, inner_key, std.mem.trim(u8, pair[inner + 1 ..], " \t"));
            }
            continue;
        }
        try applySetting(allocator, &config, section, key, value);
    }
    return config;
}

fn stripComment(line: []const u8) []const u8 {
    var quoted = false;
    for (line, 0..) |c, index| {
        if (c == '"') quoted = !quoted;
        if (c == '#' and !quoted) return line[0..index];
    }
    return line;
}

fn applySetting(
    allocator: std.mem.Allocator,
    config: *Config,
    section: []const u8,
    key: []const u8,
    raw: []const u8,
) !void {
    const value = std.mem.trim(u8, raw, "\"'");
    const is = std.mem.eql;
    if (is(u8, section, "profile.default") and is(u8, key, "out")) {
        config.out = try allocator.dupe(u8, value);
    } else if (is(u8, section, "fuzz") and is(u8, key, "runs")) {
        config.fuzz_runs = try parseNumber(u64, value);
    } else if (is(u8, section, "fuzz") and is(u8, key, "seed")) {
        config.fuzz_seed = @truncate(try parseNumber(u256, value));
    } else if (is(u8, section, "invariant") and is(u8, key, "runs")) {
        config.invariant_runs = try parseNumber(u64, value);
    } else if (is(u8, section, "invariant") and is(u8, key, "depth")) {
        config.invariant_depth = try parseNumber(u32, value);
    }
}

fn parseNumber(comptime T: type, text: []const u8) !T {
    // TOML allows `_` between digits; `parseInt` with base 0 accepts it too.
    return std.fmt.parseInt(T, text, 0) catch error.InvalidFoundryToml;
}

/// Parse one artifact. Returns null for JSON files that are not contract
/// artifacts. `allocator` owns the result; `scratch` backs the JSON tree.
pub fn parseArtifact(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    source: []const u8,
    name: []const u8,
    bytes: []const u8,
) !?Contract {
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    const abi_json = root.get("abi") orelse return null;
    if (abi_json != .array) return null;

    var functions: std.ArrayList(Function) = .empty;
    for (abi_json.array.items) |item| {
        if (try parseFunction(allocator, item)) |function| try functions.append(allocator, function);
    }
    const creation_hex = bytecodeObject(root, "bytecode");
    const creation = try decodeHex(allocator, creation_hex);
    const runtime = try decodeHex(allocator, bytecodeObject(root, "deployedBytecode"));
    return .{
        .label = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ source, name }),
        .name = try allocator.dupe(u8, name),
        .creation = creation orelse &.{},
        .runtime = runtime orelse &.{},
        .immutables = try parseImmutables(allocator, root),
        .unlinked = creation == null,
        .functions = functions.items,
    };
}

fn bytecodeObject(root: std.json.ObjectMap, field: []const u8) []const u8 {
    const section = root.get(field) orelse return "";
    if (section != .object) return "";
    const object = section.object.get("object") orelse return "";
    return if (object == .string) object.string else "";
}

/// Decode `0x`-prefixed hex. Null means the text is not hex, which for
/// bytecode is an unlinked library placeholder (`__$...$__`).
fn decodeHex(allocator: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const digits = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
    if (digits.len % 2 != 0) return null;
    const out = try allocator.alloc(u8, digits.len / 2);
    _ = std.fmt.hexToBytes(out, digits) catch return null;
    return out;
}

fn parseImmutables(allocator: std.mem.Allocator, root: std.json.ObjectMap) ![]const Range {
    var ranges: std.ArrayList(Range) = .empty;
    const deployed = root.get("deployedBytecode") orelse return ranges.items;
    if (deployed != .object) return ranges.items;
    const references = deployed.object.get("immutableReferences") orelse return ranges.items;
    if (references != .object) return ranges.items;
    var it = references.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .array) continue;
        for (entry.value_ptr.array.items) |item| {
            if (item != .object) continue;
            const start = item.object.get("start") orelse continue;
            const len = item.object.get("length") orelse continue;
            if (start != .integer or len != .integer or start.integer < 0 or len.integer < 0) continue;
            try ranges.append(allocator, .{ .start = @intCast(start.integer), .len = @intCast(len.integer) });
        }
    }
    return ranges.items;
}

fn parseFunction(allocator: std.mem.Allocator, item: std.json.Value) !?Function {
    if (item != .object) return null;
    const kind_json = item.object.get("type") orelse return null;
    if (kind_json != .string or !std.mem.eql(u8, kind_json.string, "function")) return null;
    const name_json = item.object.get("name") orelse return null;
    if (name_json != .string) return null;
    const name = try allocator.dupe(u8, name_json.string);

    var params: std.ArrayList(abi.Param) = .empty;
    var signature: std.ArrayList(u8) = .empty;
    try signature.appendSlice(allocator, name);
    try signature.append(allocator, '(');
    var unsupported: ?[]const u8 = null;
    const inputs = item.object.get("inputs");
    if (inputs != null and inputs.? == .array) for (inputs.?.array.items, 0..) |input, index| {
        const type_json = if (input == .object) input.object.get("type") else null;
        const type_name = if (type_json != null and type_json.? == .string) type_json.?.string else "tuple";
        if (index != 0) try signature.append(allocator, ',');
        try signature.appendSlice(allocator, type_name);
        if (abi.parseParam(type_name)) |param| {
            try params.append(allocator, param);
        } else |_| {
            if (unsupported == null) unsupported = try allocator.dupe(u8, type_name);
            try params.append(allocator, .bytes);
        }
    };
    try signature.append(allocator, ')');
    const mutability = item.object.get("stateMutability");
    const read_only = mutability != null and mutability.? == .string and
        (std.mem.eql(u8, mutability.?.string, "view") or std.mem.eql(u8, mutability.?.string, "pure"));
    return .{
        .name = name,
        .signature = signature.items,
        .selector = abi.selector(signature.items),
        .params = params.items,
        .unsupported_type = unsupported,
        .mutates = !read_only,
        .kind = classify(name, params.items.len),
    };
}

fn classify(name: []const u8, param_count: usize) Kind {
    if (std.mem.eql(u8, name, "setUp") and param_count == 0) return .setup;
    const stateful = std.mem.startsWith(u8, name, "invariant") or std.mem.startsWith(u8, name, "statefulFuzz");
    if (stateful and param_count == 0) return .invariant;
    if (!std.mem.startsWith(u8, name, "test")) return .other;
    return if (param_count == 0) .unit else .fuzz;
}

const testing = std.testing;

test "parseConfig reads sections, inline tables, comments and hex seeds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const config = try parseConfig(arena.allocator(),
        \\[profile.default]
        \\out = "artifacts" # custom
        \\invariant = { runs = 12, depth = 34 }
        \\[profile.ci.fuzz]
        \\runs = 999999
        \\[fuzz]
        \\runs = 1_000
        \\seed = "0x2a"
    );
    try testing.expectEqualStrings("artifacts", config.out);
    try testing.expectEqual(@as(u64, 1000), config.fuzz_runs);
    try testing.expectEqual(@as(?u64, 42), config.fuzz_seed);
    try testing.expectEqual(@as(u64, 12), config.invariant_runs);
    try testing.expectEqual(@as(u32, 34), config.invariant_depth);
}

test "parseConfig keeps Foundry defaults and rejects malformed numbers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const defaults = try parseConfig(arena.allocator(), "[profile.default]\nsrc = \"src\"\n");
    try testing.expectEqual(@as(u64, 256), defaults.fuzz_runs);
    try testing.expectEqual(@as(u32, 500), defaults.invariant_depth);
    try testing.expectError(error.InvalidFoundryToml, parseConfig(arena.allocator(), "[fuzz]\nruns = many\n"));
}

test "parseArtifact classifies functions and flags unsupported and unlinked inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const json =
        \\{"abi":[
        \\ {"type":"function","name":"setUp","inputs":[],"stateMutability":"nonpayable"},
        \\ {"type":"function","name":"test_A","inputs":[],"stateMutability":"view"},
        \\ {"type":"function","name":"testFuzz_B","stateMutability":"nonpayable",
        \\  "inputs":[{"type":"uint8"},{"type":"tuple"}]},
        \\ {"type":"function","name":"invariant_C","inputs":[],"stateMutability":"view"},
        \\ {"type":"event","name":"Ignored","inputs":[]}],
        \\ "bytecode":{"object":"0x60__$abc$__"},
        \\ "deployedBytecode":{"object":"0x6001aabb00","immutableReferences":{"7":[{"start":2,"length":2}]}}}
    ;
    const contract = (try parseArtifact(arena.allocator(), testing.allocator, "T.t.sol", "T", json)).?;
    try testing.expectEqualStrings("T.t.sol:T", contract.label);
    try testing.expect(contract.unlinked and contract.isSuite());
    try testing.expectEqual(@as(usize, 4), contract.functions.len);
    try testing.expectEqual(Kind.setup, contract.functions[0].kind);
    try testing.expect(!contract.functions[1].mutates);
    try testing.expectEqual(Kind.fuzz, contract.functions[2].kind);
    try testing.expectEqualStrings("tuple", contract.functions[2].unsupported_type.?);
    try testing.expectEqualStrings("testFuzz_B(uint8,tuple)", contract.functions[2].signature);
    try testing.expectEqual(Kind.invariant, contract.functions[3].kind);
    try testing.expect(contract.matchesRuntime(&.{ 0x60, 0x01, 0x11, 0x22, 0x00 }));
    try testing.expect(!contract.matchesRuntime(&.{ 0x60, 0x02, 0x11, 0x22, 0x00 }));
    const build_info = try parseArtifact(arena.allocator(), testing.allocator, "", "x", "{\"id\":1}");
    try testing.expectEqual(@as(?Contract, null), build_info);
}
