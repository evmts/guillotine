//! Text and JSON reports of a finished run.
const std = @import("std");
const campaign = @import("campaign.zig");
const runner = @import("runner.zig");

fn label(status: campaign.Status) []const u8 {
    return switch (status) {
        .pass => "PASS",
        .fail => "FAIL",
        .unsupported => "SKIP",
    };
}

fn writeCounters(writer: *std.Io.Writer, entry: runner.Entry, tally: *const campaign.Tally) !void {
    switch (entry.function.kind) {
        .unit => try writer.print("(gas: {d})", .{tally.meanGas()}),
        .fuzz => try writer.print("(runs: {d}, rejects: {d}, gas mean: {d}, min: {d}, max: {d})", .{
            tally.runs,
            tally.rejects,
            tally.meanGas(),
            if (tally.gas_samples == 0) 0 else tally.gas_min,
            tally.gas_max,
        }),
        else => try writer.print("(runs: {d}, calls: {d}, reverts: {d})", .{ tally.runs, tally.calls, tally.reverts }),
    }
}

fn writeIndented(writer: *std.Io.Writer, heading: []const u8, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    try writer.print("       {s}: {s}\n", .{ heading, lines.first() });
    while (lines.next()) |line| try writer.print("       {s}\n", .{line});
}

/// Executions per second over the wall-clock time of the run.
pub fn throughput(summary: *const runner.Summary) u64 {
    return @intCast(@as(u128, summary.execs) * std.time.ns_per_s / summary.elapsed_ns);
}

pub fn writeText(writer: *std.Io.Writer, summary: *const runner.Summary, options: *const campaign.Options) !void {
    try writer.print("guillotine-foundry: {d} tests, jit={s}, threads={d}, seed={d}\n", .{
        summary.plan.len,
        if (options.jit) "on" else "off",
        options.threads,
        options.seed,
    });
    var previous: ?*const anyopaque = null;
    for (summary.plan, summary.results) |entry, *tally| {
        if (previous != @as(*const anyopaque, entry.contract)) try writer.print("\n{s}\n", .{entry.contract.label});
        previous = entry.contract;
        try writer.print("[{s}] {s} ", .{ label(tally.status), entry.function.signature });
        try writeCounters(writer, entry, tally);
        try writer.writeAll("\n");
        if (tally.status == .pass) continue;
        try writeIndented(writer, "reason", tally.reason);
        if (tally.counterexample.len != 0) try writeIndented(writer, "counterexample", tally.counterexample);
    }
    const ms = summary.elapsed_ns / std.time.ns_per_ms;
    try writer.print("\nResult: {d} passed, {d} failed, {d} unsupported | {d} execs in {d}.{d:0>3}s = {d} execs/s", .{
        summary.count(.pass),
        summary.count(.fail),
        summary.count(.unsupported),
        summary.execs,
        ms / 1000,
        ms % 1000,
        throughput(summary),
    });
    try writer.print(" | native frames: {d}\n", .{summary.native_frames});
}

pub fn writeJson(writer: *std.Io.Writer, summary: *const runner.Summary, options: *const campaign.Options) !void {
    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("jit");
    try json.write(options.jit);
    try json.objectField("threads");
    try json.write(options.threads);
    try json.objectField("seed");
    try json.write(options.seed);
    try json.objectField("execs");
    try json.write(summary.execs);
    try json.objectField("elapsed_ns");
    try json.write(summary.elapsed_ns);
    try json.objectField("execs_per_second");
    try json.write(throughput(summary));
    try json.objectField("native_frames");
    try json.write(summary.native_frames);
    try json.objectField("tests");
    try json.beginArray();
    for (summary.plan, summary.results) |entry, *tally| {
        try json.write(.{
            .contract = entry.contract.label,
            .signature = entry.function.signature,
            .kind = @tagName(entry.function.kind),
            .status = @tagName(tally.status),
            .runs = tally.runs,
            .rejects = tally.rejects,
            .calls = tally.calls,
            .reverts = tally.reverts,
            .gas_mean = tally.meanGas(),
            .gas_min = if (tally.gas_samples == 0) 0 else tally.gas_min,
            .gas_max = tally.gas_max,
            .reason = tally.reason,
            .counterexample = tally.counterexample,
        });
    }
    try json.endArray();
    try json.endObject();
    try writer.writeAll("\n");
}
