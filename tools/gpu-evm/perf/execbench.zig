//! Times the execution kernel alone on a generated workload. Every transaction is its own group,
//! the settle passes do not run and nothing is committed, so repetitions see the same state.
//!
//!   dev.sh run perf/execbench.zig shaders/exec_interp.metal -- workload=erc20 txs=65536 lanes=10240
//!
//! Arguments (name=value): workload, txs, lanes (a list: 5120,10240), reps, seed, heavy, budget,
//! sort=1 orders the groups by code and selector, lib=FILE takes the kernels from another metallib,
//! trace=N prints the times of the first N passes instead (they show how the GPU clock rises),
//! stack, mem, accts, slots, journal, frames, logs, code: caps of the lane class.
const std = @import("std");
const gpu = @import("gpu");
const execlib = @import("execlib.zig");
const Clock = @import("clock.zig").Clock;
const abi = gpu.abi;
const Caps = execlib.Caps;

const Options = struct {
    workload: []const u8 = "erc20",
    txs: u32 = 65536,
    lanes: []const u8 = "10240",
    reps: u32 = 5,
    seed: u64 = 1,
    heavy: u32 = 0,
    sort: u32 = 0,
    group: u32 = 32,
    trace: u32 = 0,
    lib: []const u8 = "",
    label: []const u8 = "",
    caps: Caps = .{},
};

/// Sets the field `name` of `target` from its text. False when there is no such field.
fn set(target: anytype, name: []const u8, text: []const u8) !bool {
    const info = @typeInfo(@TypeOf(target.*)).@"struct";
    inline for (info.field_names, info.field_types) |field, T| {
        if (T != Caps and std.mem.eql(u8, name, field)) {
            @field(target, field) = if (T == []const u8) text else try std.fmt.parseInt(T, text, 0);
            return true;
        }
    }
    return false;
}

fn parse(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    for (args) |arg| {
        const eq = std.mem.findScalar(u8, arg, '=') orelse return error.BadArgument;
        if (try set(&o, arg[0..eq], arg[eq + 1 ..])) continue;
        if (!try set(&o.caps, arg[0..eq], arg[eq + 1 ..])) return error.BadArgument;
    }
    return o;
}

fn order(a: std.mem.Allocator, o: Options, e: *const execlib.Encoded, state: *const gpu.state.State) ![]u32 {
    const out = try a.alloc(u32, e.txs.len);
    for (out, 0..) |*w, i| w.* = @intCast(i);
    if (o.sort == 0) return out;
    const keys = try a.alloc(u128, e.txs.len);
    for (keys, e.txs, 0..) |*key, tx, i| {
        const code = if (state.findAccount(tx.to)) |rec| rec.code else 0;
        const selector = std.mem.readInt(u32, e.data.items[tx.data_off..][0..4], .big);
        key.* = @as(u128, code) << 96 | @as(u128, selector) << 64 | @as(u128, tx.data_len) << 32 | i;
    }
    std.mem.sortUnstable(u128, keys, {}, std.sort.asc(u128));
    for (out, keys) |*w, key| w.* = @truncate(key);
    return out;
}

fn report(io: std.Io, o: Options, bench: *execlib.Bench, expect: []const gpu.types.Class) !void {
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(io, &buffer);
    const out = &file.interface;
    var lanes = std.mem.splitScalar(u8, o.lanes, ',');
    while (lanes.next()) |text| {
        const n = try std.fmt.parseInt(u32, text, 10);
        const pass = try bench.best(n, o.reps);
        const sums: execlib.Sums = .of(bench.results());
        var wrong: u32 = 0;
        var first: u32 = 0;
        for (bench.results(), expect) |r, want| {
            if (@as(gpu.types.Status, @fromBackingInt(r.status)).class() == want) continue;
            if (wrong == 0) first = r.status;
            wrong += 1;
        }
        const ns: f64 = @floatFromInt(pass.ns);
        const t: f64 = @floatFromInt(o.txs);
        const steps: f64 = @floatFromInt(sums.steps);
        try out.print("{s:<14} {s:<20} lanes {d:>6} {d:>8.3} ms {d:>8.3} M tx/s {d:>7.3} G steps/s {d:>7.2} Ggas/s ", .{
            o.workload, o.label, n, ns / 1e6, t / ns * 1e3, steps / ns, @as(f64, @floatFromInt(sums.gas)) / ns,
        });
        try out.print("{d:>6.0} steps/tx, {d} dispatches, clock {d:.3} ms, {d} wrong", .{
            steps / t, pass.dispatches, @as(f64, @floatFromInt(pass.clock)) / 1e6, wrong,
        });
        if (wrong != 0) try out.print(" (first status {d})", .{first});
        try out.print("\n", .{});
    }
    try out.flush();
}

fn trace(io: std.Io, o: Options, bench: *execlib.Bench, lanes: u32) !void {
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(io, &buffer);
    var busy: f64 = 0;
    for (0..o.trace) |i| {
        const pass = try bench.run(lanes);
        const ms = @as(f64, @floatFromInt(pass.ns)) / 1e6;
        const reference = @as(f64, @floatFromInt(pass.clock)) / 1e6;
        busy += ms + reference;
        try file.interface.print("pass {d:>4} {d:>8.3} ms, reference {d:>6.3} ms, busy {d:>8.1} ms\n", .{
            i, ms, reference, busy,
        });
    }
    try file.interface.flush();
}

fn most(text: []const u8) !u32 {
    var out: u32 = 32;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |n| out = @max(out, try std.fmt.parseInt(u32, n, 10));
    return out;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const o = try parse(args[1..]);
    var dev = try gpu.device.Device.init(init.gpa);
    defer dev.deinit();
    const metallib = if (o.lib.len == 0) @embedFile("metallib") else //
        try std.Io.Dir.cwd().readFileAlloc(init.io, o.lib, a, .unlimited);
    var lib = try dev.library(metallib);
    defer lib.deinit();
    var exec = dev.pipeline(lib, "exec", &.{ 2, o.heavy }) catch |err| {
        std.log.err("{s}", .{dev.diagnostics()});
        return err;
    };
    defer exec.deinit();
    exec.group = o.group;

    const workload = gpu.workloads.find(o.workload) orelse return error.UnknownWorkload;
    var generator = try gpu.workloads.Generator.init(init.gpa, workload, .{ .txs = o.txs, .batches = 1, .seed = o.seed });
    defer generator.deinit();
    var state = try gpu.state.State.init(init.gpa, dev, .{ .accounts = o.txs * 6, .slots = o.txs * 6 });
    defer state.deinit();
    try state.load(try generator.accounts(a));
    const batch = try generator.next(a);
    const encoded = try execlib.encode(a, batch.txs.items);
    var clock: Clock = try .init(&dev);
    defer clock.deinit();
    var bench: execlib.Bench = try .init(init.gpa, &dev, .{
        .clock = &clock,
        .lib = lib,
        .exec = exec,
        .state = &state,
        .block = batch.block,
        .encoded = &encoded,
        .order = try order(a, o, &encoded, &state),
        .caps = o.caps,
        .lanes = try most(o.lanes),
    });
    defer bench.deinit();
    if (o.trace != 0) return trace(init.io, o, &bench, try most(o.lanes));
    try report(init.io, o, &bench, batch.expect.items);
}
