//! Mantle Arsia profile sweep. Times are median nanoseconds per transaction.
const std = @import("std");
const chains = @import("chains");
const workload = @import("workload.zig");

pub const std_options: std.Options = .{ .log_level = .err };
const profiles = chains.EvmProfile.ALL;
const Row = struct { gas: u64, times: [profiles.len]u64 };

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    var json = false;
    while (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--json")) return error.UnknownArgument;
        json = true;
    }
    var rows: [workload.fixtures.len]Row = undefined;
    for (workload.fixtures, &rows) |fixture, *row| {
        var reference: workload.State = undefined;
        inline for (profiles, 0..) |profile, index| {
            const sample = try workload.run(init.io, profile, fixture);
            if (index == 0) {
                reference = sample.state;
                row.gas = reference.gas;
            } else if (!std.meta.eql(reference, sample.state)) {
                std.log.err("Mantle parity mismatch on {s} with {s}", .{ fixture.name, profile.slug() });
                return error.ProfileMismatch;
            }
            row.times[index] = sample.median_ns;
        }
    }
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    const w = &out.interface;
    if (json) {
        try w.writeAll("{\"chain\":\"mantle\",\"chain_id\":5000,\"spec\":\"arsia\",\"parity_ok\":true,\"workloads\":[");
        for (workload.fixtures, rows, 0..) |f, row, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{{\"name\":\"{s}\",\"gas_used\":{d},\"profiles\":{{", .{ f.name, row.gas });
            for (profiles, row.times, 0..) |profile, ns, j| {
                if (j != 0) try w.writeByte(',');
                try w.print("\"{s}\":{{\"median_ns\":{d}}}", .{ profile.slug(), ns });
            }
            try w.writeAll("}}");
        }
        try w.writeAll("]}\n");
    } else {
        try w.writeAll("| Workload | Gas |");
        for (profiles) |profile| try w.print(" {s} (ns) |", .{profile.slug()});
        try w.writeAll("\n|---|---:|---:|---:|---:|---:|---:|---:|---:|\n");
        for (workload.fixtures, rows) |f, row| {
            try w.print("| {s} | {d} |", .{ f.name, row.gas });
            for (row.times) |ns| try w.print(" {d} |", .{ns});
            try w.writeByte('\n');
        }
        try w.writeAll("Exact profile parity across all fixtures and samples.\n");
    }
    try w.flush();
}
