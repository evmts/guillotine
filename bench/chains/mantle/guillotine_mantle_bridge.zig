const std = @import("std");
const workload = @import("workload.zig");
pub const std_options: std.Options = .{ .log_level = .err };

export fn mantle_bench(profile: u8, fixture: usize, result: ?*workload.Sample) i32 {
    const out = result orelse return -1;
    if (fixture >= workload.fixtures.len) return -1;
    var threaded = std.Io.Threaded.init_single_threaded;
    const run = workload.fixtures[fixture];
    out.* = (switch (profile) {
        0 => workload.run(threaded.io(), .portable, run),
        1 => workload.run(threaded.io(), .optimized, run),
        2 => workload.run(threaded.io(), .jit_aggressive, run),
        else => return -1,
    }) catch |err| {
        std.log.err("Mantle benchmark failed: {s}", .{@errorName(err)});
        return -2;
    };
    return 0;
}
