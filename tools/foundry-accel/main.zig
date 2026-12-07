//! `guillotine-foundry`: run a Foundry project's unit, fuzz and invariant tests
//! on the Guillotine EVM from the artifacts `forge build` wrote.
const std = @import("std");
const artifacts = @import("artifacts.zig");
const campaign = @import("campaign.zig");
const report = @import("report.zig");
const runner = @import("runner.zig");

// Keep EVM warnings out of the report; execution errors are still reported.
pub const std_options: std.Options = .{ .log_level = .err };

pub const usage =
    \\Usage: guillotine-foundry [options]
    \\
    \\Runs the test*, testFuzz* and invariant* functions of a Foundry project on the
    \\Guillotine EVM. Reads the artifacts `forge build` wrote to the `out` directory.
    \\
    \\  --project <dir>         Foundry project root (default: .)
    \\  --out <dir>             Artifact directory, relative to the project (default: foundry.toml `out`)
    \\  --runs <n>              Fuzz runs per test (alias --fuzz-runs; default: foundry.toml, else 256)
    \\  --invariant-runs <n>    Call sequences per invariant (default: foundry.toml, else 256)
    \\  --depth <n>             Calls per invariant sequence (default: foundry.toml, else 500)
    \\  --threads <n>           Worker threads (default: logical CPU count)
    \\  --seed <n>              PRNG seed (default: foundry.toml `fuzz.seed`, else 0)
    \\  --jit / --no-jit        Tier 2 native JIT (default: on)
    \\  --senders <n>           Sender accounts for invariant calls, 1-16 (default: 4)
    \\  --shrink-limit <n>      Executions one counterexample shrink may spend (default: 4096)
    \\  --match-test <text>     Only tests whose name contains <text>
    \\  --match-contract <text> Only contracts whose name contains <text>
    \\  --json <path>           Also write a JSON report
    \\  --allow-unsupported     Exit 0 when the only non-passing tests are unsupported
    \\  -h, --help              Show this help
    \\
    \\Exit status: 0 all tests passed, 1 a test failed or is unsupported, 2 usage or I/O error.
    \\
;

pub const Cli = struct {
    project: []const u8 = ".",
    out: ?[]const u8 = null,
    json: ?[]const u8 = null,
    fuzz_runs: ?u64 = null,
    invariant_runs: ?u64 = null,
    depth: ?u32 = null,
    threads: ?u32 = null,
    seed: ?u64 = null,
    allow_unsupported: bool = false,
    help: bool = false,
    options: campaign.Options = .{},
};

const Args = struct {
    items: []const []const u8,
    index: usize = 0,
    inline_value: ?[]const u8 = null,

    /// The next flag, split from an inline `=value` when one is present.
    fn next(self: *Args) ?[]const u8 {
        if (self.index >= self.items.len) return null;
        const arg = self.items[self.index];
        self.index += 1;
        self.inline_value = null;
        if (!std.mem.startsWith(u8, arg, "--")) return arg;
        const equals = std.mem.indexOfScalar(u8, arg, '=') orelse return arg;
        self.inline_value = arg[equals + 1 ..];
        return arg[0..equals];
    }

    fn value(self: *Args) ![]const u8 {
        if (self.inline_value) |text| return text;
        if (self.index >= self.items.len) return error.MissingValue;
        self.index += 1;
        return self.items[self.index - 1];
    }

    fn number(self: *Args, comptime T: type) !T {
        return std.fmt.parseInt(T, try self.value(), 0) catch error.InvalidNumber;
    }
};

pub fn parse(items: []const []const u8) !Cli {
    var cli = Cli{};
    var args = Args{ .items = items };
    const is = std.mem.eql;
    while (args.next()) |flag| {
        if (is(u8, flag, "--project")) {
            cli.project = try args.value();
        } else if (is(u8, flag, "--out")) {
            cli.out = try args.value();
        } else if (is(u8, flag, "--json")) {
            cli.json = try args.value();
        } else if (is(u8, flag, "--runs") or is(u8, flag, "--fuzz-runs")) {
            cli.fuzz_runs = try args.number(u64);
        } else if (is(u8, flag, "--invariant-runs")) {
            cli.invariant_runs = try args.number(u64);
        } else if (is(u8, flag, "--depth")) {
            cli.depth = try args.number(u32);
        } else if (is(u8, flag, "--threads")) {
            cli.threads = try args.number(u32);
        } else if (is(u8, flag, "--seed")) {
            cli.seed = try args.number(u64);
        } else if (is(u8, flag, "--senders")) {
            cli.options.senders = try args.number(u8);
        } else if (is(u8, flag, "--shrink-limit")) {
            cli.options.shrink_limit = try args.number(u32);
        } else if (is(u8, flag, "--match-test")) {
            cli.options.match_test = try args.value();
        } else if (is(u8, flag, "--match-contract")) {
            cli.options.match_contract = try args.value();
        } else if (is(u8, flag, "--jit")) {
            cli.options.jit = true;
        } else if (is(u8, flag, "--no-jit")) {
            cli.options.jit = false;
        } else if (is(u8, flag, "--allow-unsupported")) {
            cli.allow_unsupported = true;
        } else if (is(u8, flag, "--help") or is(u8, flag, "-h")) {
            cli.help = true;
        } else return error.UnknownOption;
    }
    return cli;
}

/// Fill the options the command line left unset from `foundry.toml`.
pub fn resolve(cli: Cli, config: artifacts.Config, cpu_count: u32) campaign.Options {
    var options = cli.options;
    options.fuzz_runs = cli.fuzz_runs orelse config.fuzz_runs;
    options.invariant_runs = cli.invariant_runs orelse config.invariant_runs;
    options.depth = cli.depth orelse config.invariant_depth;
    options.seed = cli.seed orelse config.fuzz_seed orelse 0;
    options.threads = @max(1, cli.threads orelse cpu_count);
    return options;
}

pub fn main(init: std.process.Init) void {
    const code = run(init) catch |err| blk: {
        var buffer: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buffer);
        const hint = switch (err) {
            error.ArtifactsNotFound, error.NoArtifacts => " (run `forge build` first, or pass --project/--out)",
            else => " (use --help for usage)",
        };
        stderr.interface.print("guillotine-foundry: {s}{s}\n", .{ @errorName(err), hint }) catch std.process.exit(2);
        stderr.interface.flush() catch std.process.exit(2);
        break :blk 2;
    };
    std.process.exit(code);
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cli = try parse(args[1..]);
    var buffer: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const writer = &stdout.interface;
    if (cli.help) {
        try writer.writeAll(usage);
        try writer.flush();
        return 0;
    }
    var project = try artifacts.load(gpa, io, cli.project, cli.out);
    defer project.deinit();
    const cpu_count: u32 = @intCast(@min(try std.Thread.getCpuCount(), 256));
    const options = resolve(cli, project.config, cpu_count);
    var summary = try runner.run(gpa, io, &project, &options);
    defer summary.deinit();
    try report.writeText(writer, &summary, &options);
    try writer.flush();
    if (cli.json) |path| {
        var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
        defer file.deinit(io);
        var file_buffer: [4096]u8 = undefined;
        var file_writer = file.file.writer(io, &file_buffer);
        try report.writeJson(&file_writer.interface, &summary, &options);
        try file_writer.interface.flush();
        try file.replace(io);
    }
    if (summary.count(.fail) != 0) return 1;
    if (summary.count(.unsupported) != 0 and !cli.allow_unsupported) return 1;
    return 0;
}

test "parse accepts spaced and inline values and both run aliases" {
    const cli = try parse(&.{
        "--project", "p",                "--fuzz-runs=10000", "--threads", "8",
        "--no-jit",  "--match-test=Fee", "--seed",            "0x2a",
    });
    try std.testing.expectEqualStrings("p", cli.project);
    try std.testing.expectEqual(@as(?u64, 10000), cli.fuzz_runs);
    try std.testing.expectEqual(@as(?u32, 8), cli.threads);
    try std.testing.expectEqual(@as(?u64, 42), cli.seed);
    try std.testing.expect(!cli.options.jit);
    try std.testing.expectEqualStrings("Fee", cli.options.match_test.?);
}

test "parse rejects unknown options, missing values and bad numbers" {
    try std.testing.expectError(error.UnknownOption, parse(&.{"--bogus"}));
    try std.testing.expectError(error.MissingValue, parse(&.{"--runs"}));
    try std.testing.expectError(error.InvalidNumber, parse(&.{ "--runs", "many" }));
}

test "resolve prefers the command line over foundry.toml and never returns zero threads" {
    const config = artifacts.Config{ .fuzz_runs = 512, .fuzz_seed = 7, .invariant_runs = 64, .invariant_depth = 24 };
    const from_config = resolve(.{}, config, 0);
    try std.testing.expectEqual(@as(u64, 512), from_config.fuzz_runs);
    try std.testing.expectEqual(@as(u64, 7), from_config.seed);
    try std.testing.expectEqual(@as(u32, 24), from_config.depth);
    try std.testing.expectEqual(@as(u32, 1), from_config.threads);
    const from_cli = resolve(.{ .fuzz_runs = 9, .seed = 1, .threads = 3, .depth = 5 }, config, 16);
    try std.testing.expectEqual(@as(u64, 9), from_cli.fuzz_runs);
    try std.testing.expectEqual(@as(u64, 1), from_cli.seed);
    try std.testing.expectEqual(@as(u32, 3), from_cli.threads);
    try std.testing.expectEqual(@as(u32, 5), from_cli.depth);
}
