//! Every profile replays the same archive inputs and checks Nitro's gas, fees, output and application state.
const std = @import("std");
const chains = @import("chains");
const replay = @import("replay.zig");

pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    try out.writeAll("| Workload | Nitro gas |");
    for (chains.EvmProfile.ALL) |profile| try out.print(" {s} (ns) |", .{profile.slug()});
    try out.writeAll("\n|---|---:|");
    for (chains.EvmProfile.ALL) |_| try out.writeAll("---:|");
    try out.writeByte('\n');
    for (std.enums.values(replay.Workload)) |w| {
        try out.print("| {s} |", .{@tagName(w)});
        inline for (chains.EvmProfile.ALL, 0..) |profile, i| {
            const stats = try replay.measure(profile, w, init.io);
            if (i == 0) try out.print(" {d} |", .{stats.gas});
            try out.print(" {d} |", .{stats.median_ns});
        }
        try out.writeByte('\n');
        try out.flush();
    }
}
