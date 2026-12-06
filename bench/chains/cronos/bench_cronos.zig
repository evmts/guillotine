//! Cronos mainnet on all seven Guillotine execution profiles.

const std = @import("std");
const Profile = @import("chains").EvmProfile;
const workloads = @import("workloads.zig");

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    try out.writeAll("# Cronos mainnet (25, Smarturn) profile sweep\n\n| Workload | Gas |");
    for (Profile.ALL) |profile| try out.print(" {s} (ns) |", .{profile.slug()});
    try out.writeAll("\n| --- | ---: |");
    for (Profile.ALL) |_| try out.writeAll(" ---: |");
    try out.writeByte('\n');

    for (workloads.fixtures) |fixture| {
        var results: [Profile.ALL.len]workloads.Result = undefined;
        inline for (Profile.ALL, 0..) |profile, i| {
            results[i] = try workloads.run(profile, init.io, std.heap.smp_allocator, fixture);
            if (i != 0 and !std.meta.eql(results[0].state, results[i].state)) {
                std.log.err("Cronos parity mismatch on {s} with {s}", .{ fixture.name, profile.slug() });
                return error.ParityMismatch;
            }
        }
        try out.print("| {s} | {d} |", .{ fixture.name, results[0].state.gas_used });
        for (results) |result| try out.print(" {d:.1} |", .{result.median_ns});
        try out.writeByte('\n');
    }
    try out.writeAll("\n0-tolerance parity passed for all 7 workloads and all 7 profiles.\n");
    try out.flush();
}
