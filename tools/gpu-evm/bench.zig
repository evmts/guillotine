//! Benchmark of the GPU EVM against the CPU EVM of this repository.
//!
//!     tools/gpu-evm/ref/build.sh
//!     export GE_OPT=ReleaseFast GE_LINK=.scratch/ref/libguillotine_ref.dylib
//!     tools/gpu-evm/dev.sh run bench.zig shaders/exec_interp.metal shaders/settle.metal -- --help
const std = @import("std");
const gpu = @import("gpu");
const bench_args = @import("bench_args.zig");
const bench_host = @import("bench_host.zig");
const bench_report = @import("bench_report.zig");
const bench_run = @import("bench_run.zig");

const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    args: bench_args.Args,
    host: bench_host.Host,
    load: bench_host.Load,
    out: *std.Io.Writer,
    json: ?*std.Io.Writer,
    incomplete: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    defer out.flush() catch |e| std.log.err("cannot write the report: {t}", .{e});
    const argv = try init.minimal.args.toSlice(arena);
    const args = bench_args.parse(arena, argv, out) catch |e| switch (e) {
        error.BadArguments => return 2,
        else => return e,
    };
    if (args.help) {
        try out.writeAll(bench_args.usage);
        try out.writeAll(bench_report.definitions);
        return 0;
    }
    if (args.list) return list(out);
    const host = try bench_host.describe(arena, init.io);
    const load = try bench_host.load(arena, init.io);
    if (args.require_idle and load.busy()) {
        try out.print("the machine is busy: {d:.0}% CPU, {d:.0}% GPU\n", .{ load.cpu * 100, load.gpu * 100 });
        return 3;
    }
    try bench_report.header(out, host, load);
    var session: Session = .{
        .gpa = std.heap.c_allocator,
        .io = init.io,
        .args = args,
        .host = host,
        .load = load,
        .out = out,
        .json = null,
    };
    const path = args.json orelse {
        try cases(&session);
        try out.writeAll(bench_report.definitions);
        return @intFromBool(session.incomplete);
    };
    const file = try std.Io.Dir.cwd().createFile(init.io, path, .{ .truncate = false });
    defer file.close(init.io);
    var json_buffer: [4096]u8 = undefined;
    var json: std.Io.File.Writer = .init(file, init.io, &json_buffer);
    try json.seekTo(try file.length(init.io));
    session.json = &json.interface;
    try cases(&session);
    try json.interface.flush();
    try out.writeAll(bench_report.definitions);
    return @intFromBool(session.incomplete);
}

fn list(out: *std.Io.Writer) !u8 {
    for (&gpu.workloads.all) |workload| {
        try out.print("{s:<14} {s}\n", .{ workload.name, workload.about });
        try out.print("{s:<14}   conflicts: {s}\n", .{ "", workload.conflicts });
    }
    return 0;
}

fn cases(session: *Session) !void {
    const args = session.args;
    for (args.workloads) |workload| {
        for (args.txs) |txs| {
            for (args.conflicts, 0..) |conflict, i| {
                if (i > 0 and !workload.tunable) break;
                try measure(session, .{
                    .workload = workload,
                    .options = .{
                        .seed = args.seed,
                        .txs = txs,
                        .batches = args.warmup + args.batches,
                        .conflict = conflict,
                        .users = args.users,
                        .pools = args.pools,
                        .work = args.work,
                        .chain = args.chain,
                    },
                    .fork = args.fork,
                    .warmup = args.warmup,
                    .threads = if (args.threads == 0) session.host.cores else args.threads,
                    .tuning = args.tuning,
                    .lock = args.lock,
                });
            }
        }
    }
}

fn measure(session: *Session, case: bench_run.Case) !void {
    var scratch: std.heap.ArenaAllocator = .init(session.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var plan: bench_run.Plan = try .init(session.gpa, case);
    defer plan.deinit();
    bench_run.judge(session.gpa, session.io, &plan, session.out) catch |e| {
        try session.out.flush();
        return e;
    };
    try bench_report.caseHeader(session.out, &plan);
    for (session.args.engines) |kind| {
        const depths: []const u32 = if (kind.metal()) session.args.depths else &.{1};
        for (depths) |depth| try one(session, arena, &plan, .{ .kind = kind, .depth = depth });
    }
    if (session.args.profile) {
        try bench_report.dependencies(session.out, &plan);
        try bench_report.composition(session.out, &plan);
    }
    try session.out.writeAll("\n");
    try session.out.flush();
}

fn one(session: *Session, arena: std.mem.Allocator, plan: *bench_run.Plan, method: bench_run.Method) !void {
    const result = bench_run.measure(session.gpa, session.io, plan, method, session.out) catch |e| {
        session.incomplete = true;
        try session.out.print("  {t:<13} no result: {t}\n", .{ method.kind, e });
        try session.out.flush();
        return;
    };
    if (!hasCoverage(result)) {
        session.incomplete = true;
        try session.out.writeAll("  gpu-jit       no result: no compiled transactions in measured batches\n");
        return;
    }
    try bench_report.row(session.out, arena, plan, result);
    if (session.args.profile and method.kind.metal()) try bench_report.breakdown(session.out, arena, result);
    if (session.json) |json| {
        try bench_report.json(json, arena, session.host, session.load, session.args.note, plan, result);
    }
}

/// Only measured batches can support a compiled throughput claim.
fn hasCoverage(result: bench_run.Result) bool {
    if (result.kind != .@"gpu-jit") return true;
    for (result.laps) |lap| {
        if (lap.compiled != 0) return true;
    }
    return false;
}

test "benchmark requires compiled work for GPU JIT rows only" {
    const Lap = @import("bench_engine.zig").Lap;
    var laps = [_]Lap{ .{ .interpreted = 32 }, .{ .interpreted = 32 } };
    var result: bench_run.Result = .{ .kind = .@"gpu-jit", .threads = 1, .laps = &laps };
    try std.testing.expect(!hasCoverage(result));
    for ([_]u64{ 1, 2, 31, 32 }) |n| {
        laps[1] = .{ .compiled = n, .interpreted = 32 - n };
        try std.testing.expect(hasCoverage(result));
    }
    result.laps = &.{};
    try std.testing.expect(!hasCoverage(result));
    for (std.enums.values(@import("bench_engine.zig").Kind)) |kind| {
        if (kind == .@"gpu-jit") continue;
        result.kind = kind;
        try std.testing.expect(hasCoverage(result));
    }
}
