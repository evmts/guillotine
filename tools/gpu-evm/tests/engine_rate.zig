//! Times the phases of the engine on a generated workload.
//!
//!     engine_rate [workload=erc20] [txs=65536] [batches=12] [mode=sync|pipe|abi] [profile=1] [lanes=N] [threads=N]
//!
//! The first two batches warm caches, tables and lane classes and do not count.
const std = @import("std");
const gpu = @import("gpu");
const engine = gpu.engine;
const now = gpu.schedule.threads.now;

const Args = struct {
    workload: []const u8 = "erc20",
    txs: u32 = 1 << 16,
    batches: u32 = 12,
    mode: enum { sync, pipe } = .sync,
    profile: bool = false,
    lanes: u32 = 0,
    budget: u32 = 0,
    threads: u32 = 0,
    raw: bool = false,
};

const Lap = struct { encode: u64 = 0, execute: u64 = 0, decode: u64 = 0, stats: engine.Stats = .{} };

fn parse(process: std.process.Init) !Args {
    var args: Args = .{};
    var it = try process.minimal.args.iterateAllocator(process.gpa);
    defer it.deinit();
    _ = it.skip();
    while (it.next()) |arg| {
        const at = std.mem.indexOfScalar(u8, arg, '=') orelse return error.BadArgument;
        const name, const value = .{ arg[0..at], arg[at + 1 ..] };
        if (std.mem.eql(u8, name, "workload")) {
            args.workload = try process.arena.allocator().dupe(u8, value);
        } else if (std.mem.eql(u8, name, "mode")) {
            args.mode = std.meta.stringToEnum(@TypeOf(args.mode), value) orelse return error.BadArgument;
        } else if (std.mem.eql(u8, name, "profile")) {
            args.profile = value[0] == '1';
        } else if (std.mem.eql(u8, name, "raw")) {
            args.raw = value[0] == '1';
        } else inline for (.{ "txs", "batches", "lanes", "budget", "threads" }) |number| {
            if (std.mem.eql(u8, name, number)) @field(args, number) = try std.fmt.parseInt(u32, value, 10);
        }
    }
    return args;
}

pub fn main(process: std.process.Init) !void {
    const args = try parse(process);
    const gpa = process.gpa;
    const arena = process.arena.allocator();
    const workload = gpu.workloads.find(args.workload) orelse return error.UnknownWorkload;
    var generator: gpu.workloads.Generator = try .init(gpa, workload, .{ .txs = args.txs, .batches = args.batches });
    defer generator.deinit();
    const accounts = try generator.accounts(arena);
    const batches = try arena.alloc(gpu.workloads.Batch, args.batches);
    var data: usize = 0;
    for (batches) |*batch| {
        batch.* = try generator.next(arena);
        var size: usize = 0;
        for (batch.txs.items) |tx| size += tx.data.len;
        data = @max(data, size);
    }
    var slots: usize = 0;
    for (accounts) |account| slots += account.storage.len;
    var options: engine.Options = .{
        .accounts = @intCast(accounts.len * 2 + args.txs),
        .slots = @intCast(slots * 2 + args.txs),
        .max_txs = args.txs,
        .data_bytes = @intCast(data),
        .profile = args.profile,
        .threads = args.threads,
    };
    if (args.lanes != 0) options.classes[0].lanes = args.lanes;
    if (args.budget != 0) options.classes[0].budget = args.budget;
    var e: engine.Engine = try .init(gpa, options);
    defer e.deinit();
    try e.load(accounts);
    const laps = try arena.alloc(Lap, args.batches);
    const total = switch (args.mode) {
        .sync => try sync(&e, gpa, batches, laps, args),
        .pipe => try pipelined(&e, gpa, batches, laps, args),
    };
    const post = try e.dump(arena);
    const wrong = try generator.check(post);
    report(args, laps[warm..], total, accounts.len, slots, e.memory());
    if (wrong) |w| std.debug.print("WRONG STATE: {any}\n", .{w}) else std.debug.print("state as the model predicts\n", .{});
}

const warm = 2;

fn sync(e: *engine.Engine, gpa: std.mem.Allocator, batches: []gpu.workloads.Batch, laps: []Lap, args: Args) !u64 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var begin: u64 = 0;
    for (batches, laps, 0..) |*batch, *lap, i| {
        if (i == warm) begin = now();
        _ = arena.reset(.retain_capacity);
        const a = now();
        const encoded = try e.encode(batch.txs.items);
        const b = now();
        const outcome = try e.execute(encoded, batch.block);
        const c = now();
        if (outcome == .refused) return error.Refused;
        try consume(e, arena.allocator(), outcome, args.raw);
        lap.* = .{ .encode = b - a, .execute = c - b, .decode = now() - c, .stats = outcome.committed };
    }
    return now() - begin;
}

fn consume(e: *engine.Engine, arena: std.mem.Allocator, outcome: engine.Outcome, raw: bool) !void {
    if (raw) {
        const view = try e.view(outcome);
        std.mem.doNotOptimizeAway(view.receipts.ptr);
    } else {
        const receipts = try e.receipts(arena, outcome);
        std.mem.doNotOptimizeAway(receipts.ptr);
    }
}

fn pipelined(e: *engine.Engine, gpa: std.mem.Allocator, batches: []gpu.workloads.Batch, laps: []Lap, args: Args) !u64 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var begin: u64 = 0;
    for (batches[0..warm], laps[0..warm]) |*batch, *lap| {
        const outcome = try e.execute(try e.encode(batch.txs.items), batch.block);
        lap.* = .{ .stats = outcome.committed };
    }
    begin = now();
    var done: usize = warm;
    for (warm..batches.len) |i| {
        const a = now();
        const encoded = try e.encode(batches[i].txs.items);
        laps[i].encode = now() - a;
        try e.submit(encoded, batches[i].block);
        if (e.pending() < 2) continue;
        done = try drain(e, &arena, laps, done, args);
    }
    while (e.pending() != 0) done = try drain(e, &arena, laps, done, args);
    return now() - begin;
}

fn drain(e: *engine.Engine, arena: *std.heap.ArenaAllocator, laps: []Lap, done: usize, args: Args) !usize {
    _ = arena.reset(.retain_capacity);
    const outcome = try e.finish();
    if (outcome == .refused) return error.Refused;
    const c = now();
    try consume(e, arena.allocator(), outcome, args.raw);
    laps[done].decode = now() - c;
    laps[done].execute = outcome.committed.wall_ns;
    laps[done].stats = outcome.committed;
    return done + 1;
}

fn report(args: Args, laps: []const Lap, total: u64, accounts: usize, slots: usize, memory: u64) void {
    const n: f64 = @floatFromInt(laps.len);
    const ms = struct {
        fn of(sum: u64, count: f64) f64 {
            return @as(f64, @floatFromInt(sum)) / count / 1e6;
        }
    }.of;
    var sum: Lap = .{};
    for (laps) |lap| {
        sum.encode += lap.encode;
        sum.execute += lap.execute;
        sum.decode += lap.decode;
        inline for (.{ "gpu_ns", "exec_ns", "group_ns", "wait_ns", "settle_ns", "steps", "gas", "bytes_in" }) |name| {
            @field(sum.stats, name) += @field(lap.stats, name);
        }
        inline for (.{ "rounds", "groups", "conflicts", "retries", "launches" }) |name| {
            @field(sum.stats, name) += @field(lap.stats, name);
        }
    }
    const s = &sum.stats;
    const txs = n * @as(f64, @floatFromInt(args.txs));
    std.debug.print("{s} txs={d} mode={t} accounts={d} slots={d} memory={d} MB\n", .{
        args.workload, args.txs, args.mode, accounts, slots, memory >> 20,
    });
    std.debug.print("  end to end {d:.2} M tx/s ({d:.2} ms per batch), device {d:.2} M tx/s\n", .{
        txs / @as(f64, @floatFromInt(total)) * 1e3,
        ms(total, n),
        txs / @as(f64, @floatFromInt(s.gpu_ns)) * 1e3,
    });
    std.debug.print("  ms: encode {d:.3} group {d:.3} wait {d:.3} (gpu {d:.3}, exec {d:.3}) settle {d:.3} execute {d:.3} decode {d:.3}\n", .{
        ms(sum.encode, n), ms(s.group_ns, n),  ms(s.wait_ns, n),   ms(s.gpu_ns, n),
        ms(s.exec_ns, n),  ms(s.settle_ns, n), ms(sum.execute, n), ms(sum.decode, n),
    });
    std.debug.print("  per batch: rounds {d:.1} groups {d:.0} conflicts {d:.0} retries {d:.0} launches {d:.1}, steps/tx {d:.0}\n", .{
        @as(f64, @floatFromInt(s.rounds)) / n,
        @as(f64, @floatFromInt(s.groups)) / n,
        @as(f64, @floatFromInt(s.conflicts)) / n,
        @as(f64, @floatFromInt(s.retries)) / n,
        @as(f64, @floatFromInt(s.launches)) / n,
        @as(f64, @floatFromInt(s.steps)) / txs,
    });
}
