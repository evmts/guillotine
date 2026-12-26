//! Output of the benchmark: a table for people and one JSON object per result for scripts.
const std = @import("std");
const gpu = @import("gpu");
const stats = @import("bench_stats.zig");
const bench_run = @import("bench_run.zig");
const Host = @import("bench_host.zig").Host;
const Load = @import("bench_host.zig").Load;
const Lap = @import("bench_engine.zig").Lap;
const Summary = stats.Summary;
const Shape = gpu.workloads.shape.Shape;

pub const definitions =
    \\What the numbers mean
    \\  batch time, GPU   wall time from transactions in ordinary caller memory to decoded receipts in ordinary
    \\                    memory and a committed state. Included: encoding, copies, grouping, submission, waiting,
    \\                    repeated rounds after conflicts, settlement, fee credit, decoding of receipts, logs
    \\                    and output.
    \\  batch time, CPU   the same without converting transactions and receipts between the types of this tool and
    \\                    those of Guillotine: validation, execution, settlement. This favors the CPU. For the
    \\                    one-thread engines the processor time of the thread counts when it is smaller, so other
    \\                    work on the machine does not make them slow.
    \\  device            time of the command buffers on the GPU timeline, part of the batch time.
    \\  not included      sender recovery, RLP decoding, state root, generation of the transactions, warm-up batches,
    \\                    loading the state, verification.
    \\  tx/s, gas/s       from the median batch time.
    \\  verified          status class, gas, refund, output, logs and created address of every receipt and the complete
    \\                    post-state equal the one-thread CPU run, whose storage equals the generator's own model.
    \\
;

/// Median, minimum, 5th and 95th percentile of one field over all measured batches.
const Time = enum { charged, total, encode, execute, decode, device, kernel, group, wait, settle };

fn summary(arena: std.mem.Allocator, laps: []const Lap, comptime field: Time) !Summary {
    const values = try arena.alloc(u64, laps.len);
    for (values, laps) |*value, lap| value.* = switch (field) {
        .charged => lap.charged(),
        .total => lap.total_ns,
        .encode => lap.encode_ns,
        .execute => lap.execute_ns,
        .decode => lap.decode_ns,
        .device => lap.device_ns,
        .kernel => lap.kernel_ns,
        .group => lap.group_ns,
        .wait => lap.wait_ns,
        .settle => lap.settle_ns,
    };
    return .of(values);
}

fn total(laps: []const Lap, comptime field: []const u8) u64 {
    var sum: u64 = 0;
    for (laps) |lap| sum += @field(lap, field);
    return sum;
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

pub fn header(out: *std.Io.Writer, host: Host, load: Load) !void {
    try out.print("{s}, {s}, {d} CPU cores ({d} fast), {d} GPU cores ({s}), {d} GiB, macOS {s}\n", .{
        host.machine, host.cpu, host.cores, host.performance_cores, host.gpu_cores, host.gpu, host.memory_gib, host.os,
    });
    try out.print("revision {s}, {s}, Zig {s} {s}, shaders {s}\n", .{
        host.revision, host.date, host.zig, host.mode, host.shader_flags,
    });
    try out.print("other load: {d:.0}% of the CPU ({d} of {d} cores), {d:.0}% of the GPU, load average {d:.1}{s}\n", .{
        load.cpu * 100,
        load.cores_used,
        host.cores,
        load.gpu * 100,
        load.average,
        if (load.busy()) "  ** MACHINE BUSY: these numbers are not a benchmark result **" else "",
    });
    try out.print("this program runs on a core with a clock of {d:.2} GHz\n\n", .{load.clock_ghz});
}

pub fn caseHeader(out: *std.Io.Writer, plan: *const bench_run.Plan) !void {
    const case = plan.case;
    try out.print("{s}: {s}\n", .{ case.workload.name, case.workload.about });
    try out.print("  {d} transactions per batch, {d} batches after {d} warm-up batches, {d} accounts, {d} slots\n", .{
        case.options.txs,    case.options.batches - case.warmup, case.warmup,
        plan.setup.accounts, plan.setup.slots,
    });
    try out.print("  seed {d}, {t}, {d} gas per transaction, conflicts: {s}", .{
        case.options.seed, case.fork, plan.profile.gasPerTx(), case.workload.conflicts,
    });
    if (case.workload.tunable) try out.print(" (--conflict {d})", .{case.options.conflict});
    try out.writeAll("\n");
    try out.writeAll("  engine   threads/depth        tx/s     Mgas/s  median ms    min    p05    p95" ++
        "  device ms device%  rounds conflicts\n");
}

pub fn row(out: *std.Io.Writer, arena: std.mem.Allocator, plan: *const bench_run.Plan, result: bench_run.Result) !void {
    const time = try summary(arena, result.laps, .charged);
    const device = try summary(arena, result.laps, .device);
    const txs = plan.case.options.txs;
    const gas = total(result.laps, "gas") / result.laps.len;
    const width = if (result.kind.metal()) result.depth else result.threads;
    try out.print("  {t:<13} {d:>7} {d:>11.0} {d:>10.1}", .{
        result.kind, width, stats.rate(txs, time.median), stats.rate(gas, time.median) / 1e6,
    });
    try out.print(" {d:>10.3} {d:>6.2} {d:>6.2} {d:>6.2}", .{
        ms(time.median), ms(time.min), ms(time.p05), ms(time.p95),
    });
    if (result.kind.metal()) {
        const n: f64 = @floatFromInt(result.laps.len);
        try out.print(" {d:>10.3} {d:>6.0}% {d:>7.1} {d:>9.0}", .{
            ms(device.median),
            100 * ms(device.median) / ms(@max(time.median, 1)),
            @as(f64, @floatFromInt(total(result.laps, "rounds"))) / n,
            @as(f64, @floatFromInt(total(result.laps, "conflicts"))) / n,
        });
    }
    try out.print("{s}\n", .{if (result.gaps) "  (receipts checked between batches)" else ""});
    try out.flush();
}

/// Where the time of a batch goes on the host and on the device, medians in milliseconds.
pub fn breakdown(out: *std.Io.Writer, arena: std.mem.Allocator, result: bench_run.Result) !void {
    const names = [_]Time{ .encode, .group, .wait, .settle, .decode, .device, .kernel };
    try out.writeAll("               ");
    inline for (names) |name| {
        try out.print(" {t} {d:.3}", .{ name, ms((try summary(arena, result.laps, name)).median) });
    }
    const n = result.laps.len;
    try out.print("\n                steps {d}, groups {d}, retries {d}, command buffers {d}", .{
        total(result.laps, "steps") / n,   total(result.laps, "groups") / n,
        total(result.laps, "retries") / n, total(result.laps, "launches") / n,
    });
    try out.print(", KiB in {d}, KiB out {d}\n", .{
        total(result.laps, "bytes_in") / n / 1024, total(result.laps, "bytes_out") / n / 1024,
    });
}

/// One line of JSON with everything that is needed to repeat and to judge the measurement.
pub fn json(
    out: *std.Io.Writer,
    arena: std.mem.Allocator,
    host: Host,
    load: Load,
    note: []const u8,
    plan: *const bench_run.Plan,
    result: bench_run.Result,
) !void {
    const case = plan.case;
    const laps = result.laps;
    const time = try summary(arena, laps, .charged);
    const gas = total(laps, "gas") / laps.len;
    try std.json.Stringify.value(.{
        .workload = case.workload.name,
        .engine = @tagName(result.kind),
        .engine_config = result.kind.describe(),
        .threads = result.threads,
        .depth = result.depth,
        .tuning = case.tuning,
        .txs = case.options.txs,
        .conflict = case.options.conflict,
        .fork = @tagName(case.fork),
        .options = case.options,
        .warmup = case.warmup,
        .batches = laps.len,
        .verified = true,
        .tx_per_s = stats.rate(case.options.txs, time.median),
        .gas_per_s = stats.rate(gas, time.median),
        .gas_per_tx = plan.profile.gasPerTx(),
        .batch_ns = time,
        .total_ns = try summary(arena, laps, .total),
        .encode_ns = try summary(arena, laps, .encode),
        .execute_ns = try summary(arena, laps, .execute),
        .decode_ns = try summary(arena, laps, .decode),
        .device_ns = try summary(arena, laps, .device),
        .kernel_ns = try summary(arena, laps, .kernel),
        .group_ns = try summary(arena, laps, .group),
        .wait_ns = try summary(arena, laps, .wait),
        .settle_ns = try summary(arena, laps, .settle),
        .retries = total(laps, "retries"),
        .launches = total(laps, "launches"),
        .steps = total(laps, "steps") / laps.len,
        .rounds = total(laps, "rounds"),
        .groups = total(laps, "groups") / laps.len,
        .conflicts = total(laps, "conflicts") / laps.len,
        .interpreted = total(laps, "interpreted") / laps.len,
        .compiled = total(laps, "compiled") / laps.len,
        .bytes_in = total(laps, "bytes_in") / laps.len,
        .bytes_out = total(laps, "bytes_out") / laps.len,
        .model_groups = plan.exact,
        .model_groups_commuting = plan.commuting,
        .accounts = plan.setup.accounts,
        .slots = plan.setup.slots,
        .gaps = result.gaps,
        .busy = load.busy(),
        .load = load,
        .host = host,
        .note = note,
    }, .{}, out);
    try out.writeAll("\n");
}

/// Dependencies in the first measured batch, as the model of the generator sees them.
pub fn dependencies(out: *std.Io.Writer, plan: *const bench_run.Plan) !void {
    const shapes = [_]struct { []const u8, Shape }{
        .{ "every write conflicts", plan.exact },
        .{ "additions commute", plan.commuting },
    };
    try out.writeAll("  dependencies            groups  largest group  its gas" ++
        "  gas / largest group  gas / longest chain\n");
    for (shapes) |item| {
        const name, const shape = item;
        const share = 100 * @as(f64, @floatFromInt(shape.largest_gas)) / @as(f64, @floatFromInt(@max(shape.gas, 1)));
        try out.print("  {s:<22} {d:>7} {d:>14} {d:>7.1}% {d:>20.0} {d:>20.0}\n", .{
            name, shape.groups, shape.largest_txs, share, shape.groupSpeedup(), shape.pathSpeedup(),
        });
    }
}

/// How the gas is distributed and how often every kind of transaction occurs in the measured batches.
pub fn composition(out: *std.Io.Writer, plan: *const bench_run.Plan) !void {
    const profile = &plan.profile;
    try out.print("  gas: {d:.1}% of the transactions up to 21,000, {d:.1}% up to 50,000, {d:.1}% up to 200,000\n", .{
        profile.percent(profile.transfers), profile.percent(profile.small), profile.percent(profile.medium),
    });
    if (profile.parts.count() < 2) return;
    try out.writeAll("  kind                        share  gas each  share of gas\n");
    for (profile.parts.keys(), profile.parts.values()) |label, part| {
        const gas_share = 100 * @as(f64, @floatFromInt(part.gas)) / @as(f64, @floatFromInt(@max(profile.gas, 1)));
        try out.print("  {s:<26} {d:>5.1}% {d:>9} {d:>12.1}%\n", .{
            label, profile.percent(part.count), part.gas / part.count, gas_share,
        });
    }
}
