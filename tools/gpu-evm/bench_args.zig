//! Command line of the benchmark.
const std = @import("std");
const gpu = @import("gpu");
const Engine = @import("bench_engine.zig").Kind;

pub const usage =
    \\Runs generated transaction batches on the GPU EVM and on the CPU EVM of this repository.
    \\
    \\  --list                    list the workloads
    \\  --workload NAME[,NAME]    workloads, or `all` (default: mainnet)
    \\  --engine NAME[,NAME]      engines to measure (default: gpu,serial,parallel); see below
    \\  --txs N[,N]               transactions per batch (default: 16384)
    \\  --conflict P[,P]          percent of the transactions that share one hot spot (default: 0)
    \\  --depth N[,N]             batches in progress at the same time on the GPU engines (default: 1)
    \\  --batches N               measured batches, at least 10 (default: 12)
    \\  --warmup N                batches that run before the measurement (default: 3)
    \\  --users N                 sending accounts (default: 4 per transaction of a batch)
    \\  --pools N                 pools, markets or factories (default: see --list)
    \\  --work N                  size of the compute workloads
    \\  --chain N                 consecutive transactions per sender (ether workloads)
    \\  --threads N               threads of the parallel CPU engines (default: all cores)
    \\  --host-threads N          host threads of the GPU engine (default: the engine decides)
    \\  --lanes N                 lanes of the smallest lane class (default: the engine decides)
    \\  --split                   time the execution kernels apart from the settle kernels
    \\  --fork NAME               cancun, prague or osaka (default: osaka)
    \\  --seed N                  seed of the generator (default: 1)
    \\  --json FILE               append one JSON object per result
    \\  --note TEXT               stored with every JSON object
    \\  --profile                 list the kinds of transactions with their share and gas
    \\  --lock DIR                keep other programs that use the lock files in DIR off the GPU while it is measured
    \\  --require-idle            stop when other processes keep the machine busy
    \\
    \\Engines: gpu (Metal, interpreter), gpu-jit (Metal, compiled contracts), serial, serial-jit (Guillotine,
    \\one thread), parallel, parallel-jit (Guillotine, Block-STM), shards, shards-jit (Guillotine, one EVM per
    \\thread; only for batches without conflicts). The first CPU reference is always `serial`: receipts and
    \\post-state of every other engine must equal its result before a number is printed.
    \\
;

pub const Args = struct {
    list: bool = false,
    help: bool = false,
    workloads: []const *const gpu.workloads.Workload = &.{},
    engines: []const Engine = &.{ .gpu, .serial, .parallel },
    txs: []const u32 = &.{16384},
    conflicts: []const u32 = &.{0},
    depths: []const u32 = &.{1},
    batches: u32 = 12,
    warmup: u32 = 3,
    users: u32 = 0,
    pools: u32 = 0,
    work: u32 = 0,
    chain: u32 = 0,
    threads: u32 = 0,
    tuning: @import("bench_engine.zig").Tuning = .{},
    fork: gpu.types.Fork = .osaka,
    seed: u64 = 1,
    json: ?[]const u8 = null,
    note: []const u8 = "",
    lock: ?[]const u8 = null,
    require_idle: bool = false,
    profile: bool = false,
};

/// Fails with `error.BadArguments` after writing the reason to `out`.
pub fn parse(arena: std.mem.Allocator, argv: []const [:0]const u8, out: *std.Io.Writer) !Args {
    var args: Args = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const name = argv[i];
        if (flag(&args, name)) continue;
        i += 1;
        if (i == argv.len) return fail(out, name, "needs a value");
        option(arena, &args, name, argv[i]) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return fail(out, name, @errorName(e)),
        };
    }
    if (args.workloads.len == 0) args.workloads = &.{gpu.workloads.find("mainnet").?};
    if (args.batches < 10) return fail(out, "--batches", "at least 10 batches make a measurement");
    return args;
}

fn fail(out: *std.Io.Writer, name: []const u8, reason: []const u8) error{ BadArguments, WriteFailed } {
    try out.print("{s}: {s}\n", .{ name, reason });
    return error.BadArguments;
}

fn flag(args: *Args, name: []const u8) bool {
    if (std.mem.eql(u8, name, "--list")) {
        args.list = true;
    } else if (std.mem.eql(u8, name, "--help") or std.mem.eql(u8, name, "-h")) {
        args.help = true;
    } else if (std.mem.eql(u8, name, "--require-idle")) {
        args.require_idle = true;
    } else if (std.mem.eql(u8, name, "--profile")) {
        args.profile = true;
    } else if (std.mem.eql(u8, name, "--split")) {
        args.tuning.split = true;
    } else {
        return false;
    }
    return true;
}

fn option(arena: std.mem.Allocator, args: *Args, name: []const u8, value: []const u8) !void {
    const Name = enum {
        workload,
        engine,
        txs,
        conflict,
        depth,
        batches,
        warmup,
        users,
        pools,
        work,
        chain,
        threads,
        @"host-threads",
        lanes,
        fork,
        seed,
        json,
        note,
        lock,
    };
    if (!std.mem.startsWith(u8, name, "--")) return error.UnknownOption;
    switch (std.meta.stringToEnum(Name, name[2..]) orelse return error.UnknownOption) {
        .workload => args.workloads = try workloads(arena, value),
        .engine => args.engines = try names(Engine, arena, value),
        .txs => args.txs = try numbers(arena, value, 1, 1 << 20),
        .conflict => args.conflicts = try numbers(arena, value, 0, 100),
        .depth => args.depths = try numbers(arena, value, 1, 3),
        .batches => args.batches = try number(value, 1, 10_000),
        .warmup => args.warmup = try number(value, 1, 1000),
        .users => args.users = try number(value, 64, 1 << 23),
        .pools => args.pools = try number(value, 1, 1 << 20),
        .work => args.work = try number(value, 1, 1 << 16),
        .chain => args.chain = try number(value, 1, 1 << 16),
        .threads => args.threads = try number(value, 1, 256),
        .@"host-threads" => args.tuning.host_threads = try number(value, 1, 64),
        .lanes => args.tuning.lanes = 32 * try number(value, 32, 1 << 16) / 32,
        .fork => args.fork = std.meta.stringToEnum(gpu.types.Fork, value) orelse return error.UnknownFork,
        .seed => args.seed = try std.fmt.parseInt(u64, value, 10),
        .json => args.json = value,
        .note => args.note = value,
        .lock => args.lock = value,
    }
}

fn number(text: []const u8, low: u32, high: u32) !u32 {
    const value = try std.fmt.parseInt(u32, text, 10);
    if (value < low or value > high) return error.OutOfRange;
    return value;
}

fn numbers(arena: std.mem.Allocator, text: []const u8, low: u32, high: u32) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    var items = std.mem.tokenizeScalar(u8, text, ',');
    while (items.next()) |item| try out.append(arena, try number(item, low, high));
    if (out.items.len == 0) return error.EmptyList;
    return out.items;
}

fn names(comptime T: type, arena: std.mem.Allocator, text: []const u8) ![]const T {
    var out: std.ArrayList(T) = .empty;
    var items = std.mem.tokenizeScalar(u8, text, ',');
    while (items.next()) |item| {
        try out.append(arena, std.meta.stringToEnum(T, item) orelse return error.UnknownName);
    }
    if (out.items.len == 0) return error.EmptyList;
    return out.items;
}

fn workloads(arena: std.mem.Allocator, text: []const u8) ![]const *const gpu.workloads.Workload {
    var out: std.ArrayList(*const gpu.workloads.Workload) = .empty;
    if (std.mem.eql(u8, text, "all")) {
        for (&gpu.workloads.all) |*workload| try out.append(arena, workload);
        return out.items;
    }
    var items = std.mem.tokenizeScalar(u8, text, ',');
    while (items.next()) |item| {
        try out.append(arena, gpu.workloads.find(item) orelse return error.UnknownWorkload);
    }
    if (out.items.len == 0) return error.EmptyList;
    return out.items;
}
