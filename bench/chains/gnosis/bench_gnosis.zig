const std = @import("std");
const chains = @import("chains");
const workload = @import("workload.zig");

pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &out.interface;
    try writer.writeAll("| Workload | Gas |");
    for (chains.EvmProfile.ALL) |profile| try writer.print(" {s} (ns) |", .{profile.slug()});
    try writer.writeAll("\n|---|---:|---:|---:|---:|---:|---:|---:|---:|\n");
    for (workload.fixtures) |fixture| {
        var reference: workload.State = undefined;
        inline for (chains.EvmProfile.ALL, 0..) |profile, index| {
            const sample = try workload.run(init.io, profile, fixture);
            if (index == 0) {
                reference = sample.state;
                try writer.print("| {s} | {d} |", .{ fixture.name, reference.gas });
            } else if (!std.meta.eql(reference, sample.state)) return error.ProfileMismatch;
            try writer.print(" {d} |", .{sample.median_ns});
        }
        try writer.writeByte('\n');
    }
    try writer.writeAll("Exact profile parity across all fixtures and samples.\n");
    try writer.flush();
}
