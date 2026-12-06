//! In-repository EVM benchmarks. No network, Solidity compiler, zbench, or
//! external evm-benchmarks checkout is used at runtime.
const std = @import("std");
const builtin = @import("builtin");
const evm = @import("guillotine");
const loop_evm = @import("guillotine_loop");
const build = @import("bench_options");
const cli = @import("cli.zig");
const workloads = @import("workloads.zig");
const engine = @import("engine.zig");
const report = @import("report.zig");

// Suppress routine core warnings during measurements; execution errors remain visible.
pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) void {
    run(init.io, init.minimal.args) catch |err| {
        var buffer: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buffer);
        stderr.interface.print("guillotine-bench: {s} (use --help for usage)\n", .{@errorName(err)}) catch std.process.exit(2);
        stderr.interface.flush() catch std.process.exit(2);
        std.process.exit(1);
    };
}

fn run(io: std.Io, process_args: std.process.Args) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const args = try process_args.toSlice(allocator);
    const options = try cli.parse(args[1..]);
    var buffer: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const writer = &stdout.interface;
    if (options.help) {
        try writer.writeAll(cli.usage);
        try writer.flush();
        return;
    }
    if (builtin.mode != .fast) return error.ReleaseFastRequired;
    const suite = try workloads.build(allocator);
    var rows: std.ArrayList(report.Row) = .empty;
    defer rows.deinit(allocator);
    var matched: usize = 0;
    var compare_gas_mismatch = false;
    for (suite) |workload| {
        if (!cli.matches(workload.name, options.filter)) continue;
        matched += 1;
        const fused_row = execute(io, evm, true, false, workload, options);
        try rows.append(allocator, fused_row);
        if (options.compare) {
            var no_fusion_row = execute(io, evm, false, false, workload, options);
            if (std.mem.eql(u8, fused_row.status, "ok") and
                std.mem.eql(u8, no_fusion_row.status, "ok") and
                fused_row.gas_used != no_fusion_row.gas_used)
            {
                no_fusion_row.status = "failed";
                no_fusion_row.reason = "CompareGasMismatch";
                compare_gas_mismatch = true;
            }
            try rows.append(allocator, no_fusion_row);
            if (comptime build.loop_available) {
                var loop_row = execute(io, loop_evm, false, true, workload, options);
                if (std.mem.eql(u8, fused_row.status, "ok") and
                    std.mem.eql(u8, loop_row.status, "ok") and
                    fused_row.gas_used != loop_row.gas_used)
                {
                    loop_row.status = "failed";
                    loop_row.reason = "CompareGasMismatch";
                    compare_gas_mismatch = true;
                }
                try rows.append(allocator, loop_row);
            } else {
                var row = base(workload, false, true);
                row.status = "unavailable";
                row.reason = "a module with verified disable_tailcall_dispatch support was not supplied";
                try rows.append(allocator, row);
            }
        }
    }
    if (matched == 0) return error.NoMatchingBenchmarks;
    try report.markdown(writer, rows.items);
    try writer.flush();
    try report.writeJson(io, options.json, .{ .timestamp_unix = std.Io.Timestamp.now(io, .real).toSeconds(), .hardfork = build.hardfork, .gas_limit = engine.suite_gas_limit, .iterations = options.iterations, .warmup = options.warmup, .results = rows.items });
    var failed = false;
    var unavailable = false;
    for (rows.items) |row| {
        failed = failed or std.mem.eql(u8, row.status, "failed");
        unavailable = unavailable or std.mem.eql(u8, row.status, "unavailable");
    }
    if (compare_gas_mismatch) return error.CompareGasMismatch;
    if (failed) return error.BenchmarkFailed;
    if (unavailable) return error.BenchmarkUnavailable;
}

fn base(workload: workloads.Workload, fusion: bool, loop: bool) report.Row {
    return .{
        .name = workload.name,
        .category = workload.category,
        .hardfork = switch (workload.profile) {
            inline else => |profile| engine.hardforkName(profile),
        },
        .gas_limit = switch (workload.profile) {
            inline else => |profile| engine.gasLimit(profile),
        },
        .mode = if (loop) "loop" else if (fusion) "tailcall+fusions" else "tailcall-no-fusions",
        .enable_fusion = fusion,
        .disable_tailcall_dispatch = loop,
        .operations_per_call = workload.operations,
    };
}

fn execute(io: std.Io, comptime implementation: type, comptime fusion: bool, comptime loop: bool, workload: workloads.Workload, options: cli.Options) report.Row {
    return switch (workload.profile) {
        inline else => |profile| executeProfile(io, implementation, fusion, loop, profile, workload, options),
    };
}

fn executeProfile(io: std.Io, comptime implementation: type, comptime fusion: bool, comptime loop: bool, comptime profile: workloads.Profile, workload: workloads.Workload, options: cli.Options) report.Row {
    var row = base(workload, fusion, loop);
    const Runner = engine.Runner(implementation, fusion, profile);
    if (Runner.available(workload)) |reason| {
        row.status = "unavailable";
        row.reason = reason;
        return row;
    }
    // Use a reclaiming allocator: large iteration counts must not retain
    // every owned call result as an arena would.
    var runner = Runner.init(std.heap.smp_allocator, io, workload, &row) catch |err| {
        if (row.stage == null) row.stage = "setup";
        row.reason = @errorName(err);
        return row;
    };
    defer runner.deinit(workload);
    runner.measure(io, workload, options, &row) catch |err| {
        row.stage = runner.stage;
        row.reason = @errorName(err);
    };
    return row;
}
