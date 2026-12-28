//! Checks the documentation pages against the engine.
//!
//! Runs the getting-started examples, compares the options and defaults on the
//! configuration page with `EvmConfig`, and compares the chains on the
//! multi-chain page with the registry. The Zig build caches test runs and
//! does not know about the pages, so these tests read copies in `test/docs`.
//! `sdks/typescript/test/docs-pages.test.ts` fails when a page and its copy differ.
const std = @import("std");
const evm = @import("evm");

const testing = std.testing;

test {
    _ = @import("docs/getting_started.zig");
}

/// Prints the option that failed and returns the error for it.
fn wrong(name: []const u8, problem: []const u8) error{DocsDrift} {
    std.debug.print("docs/src/pages/guides/configuration.mdx: `{s}` {s}\n", .{ name, problem });
    return error.DocsDrift;
}

/// Evaluates `1024`, `30_000_000`, `0xFFFFFF` and products such as `32 * 1024`.
fn parseProduct(text: []const u8) !u64 {
    var product: u64 = 1;
    var factors = std.mem.splitSequence(u8, text, " * ");
    while (factors.next()) |factor| product *= try std.fmt.parseInt(u64, factor, 0);
    return product;
}

/// True when `documented` is how the page writes `value`.
fn isDefault(documented: []const u8, comptime value: anytype) bool {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .int, .comptime_int => value == (parseProduct(documented) catch return false),
        .bool => std.mem.eql(u8, documented, if (value) "true" else "false"),
        .@"enum" => std.mem.eql(u8, documented, "." ++ @tagName(value)),
        .@"union" => std.mem.eql(u8, documented, "." ++ @tagName(value)),
        .type => std.mem.eql(u8, documented, @typeName(value)) or std.mem.endsWith(u8, @typeName(value), documentedType(documented)),
        // `loop_quota`: the page states its Debug and ReleaseSafe value; other builds have none.
        .optional => if (value) |quota| isDefault(documented, quota) else true,
        .pointer => value.len == 0 and std.mem.eql(u8, documented, "&.{}"),
        else => false,
    };
}

/// `Database` is printed without its file; the type name carries the path.
fn documentedType(documented: []const u8) []const u8 {
    return if (std.mem.eql(u8, documented, "Database")) ".Database" else documented;
}

/// Defaults the page writes as an expression, compared here by hand.
const written_out = [_]struct { name: []const u8, default: []const u8 }{
    .{ .name = "eips", .default = "Eips{ .hardfork = Hardfork.DEFAULT }" },
    .{ .name = "fusion_profile", .default = ".default" },
    .{ .name = "tier_policy", .default = ".{}" },
    .{ .name = "tracer_config", .default = "TracerConfig.disabled" },
};

fn checkDefault(name: []const u8, documented: []const u8) !void {
    for (written_out) |entry| {
        if (!std.mem.eql(u8, entry.name, name)) continue;
        return if (std.mem.eql(u8, entry.default, documented)) {} else wrong(name, "has a different default");
    }
    const policy = "tier_policy.";
    if (std.mem.startsWith(u8, name, policy)) return checkField(evm.TierPolicy, name, name[policy.len..], documented);
    return checkField(evm.EvmConfig, name, name, documented);
}

fn checkField(comptime Config: type, name: []const u8, field: []const u8, documented: []const u8) !void {
    const defaults: Config = comptime .{};
    inline for (@typeInfo(Config).@"struct".field_names) |known| {
        if (std.mem.eql(u8, known, field)) {
            return if (isDefault(documented, comptime @field(defaults, known))) {} else wrong(name, "has a different default");
        }
    }
    return wrong(name, "is not an option");
}

test "configuration: the page lists every option with its real default" {
    var documented: std.StringHashMapUnmanaged(void) = .empty;
    defer documented.deinit(testing.allocator);

    var lines = std.mem.tokenizeScalar(u8, @embedFile("docs/evm_config_defaults.txt"), '\n');
    while (lines.next()) |line| {
        const separator = std.mem.indexOf(u8, line, " = ") orelse return error.MissingDefault;
        const option = line[0..separator];
        try checkDefault(option, line[separator + " = ".len ..]);
        try documented.put(testing.allocator, option, {});
    }

    // The values behind the defaults the page writes as expressions.
    const config: evm.EvmConfig = comptime .{};
    try testing.expectEqual(@TypeOf(config.eips.hardfork).OSAKA, comptime config.eips.hardfork);
    try testing.expectEqual(@TypeOf(config.fusion_profile).default, comptime config.fusion_profile);
    try testing.expectEqual(evm.TierPolicy{}, comptime config.tier_policy);
    try testing.expectEqual(@TypeOf(config.tracer_config).disabled, comptime config.tracer_config);

    inline for (@typeInfo(evm.EvmConfig).@"struct".field_names) |name| {
        if (!documented.contains(name)) return wrong(name, "is missing");
    }
    inline for (@typeInfo(evm.TierPolicy).@"struct".field_names) |name| {
        if (!documented.contains("tier_policy." ++ name)) return wrong("tier_policy." ++ name, "is missing");
    }
}

test "multi-chain: the page lists every registered chain with its real identity" {
    var documented = std.mem.splitScalar(u8, @embedFile("docs/chains.txt"), '\n');
    var drifted = false;
    inline for (evm.chains.registry.ChainId.ALL) |id| {
        const spec = comptime evm.chains.registry.specFor(id);
        var buffer: [128]u8 = undefined;
        const registered = try std.fmt.bufPrint(&buffer, "{s} {d} {s} {s} {s}", .{
            spec.name, spec.chain_id, spec.native_symbol, @tagName(spec.family), @tagName(spec.hardfork),
        });
        if (!std.mem.eql(u8, registered, documented.next() orelse "")) {
            std.debug.print("test/docs/chains.txt: expected `{s}`\n", .{registered});
            drifted = true;
        }
    }
    // The file ends with a newline, so one empty line remains.
    if (drifted or documented.rest().len != 0) return error.DocsDrift;
}
