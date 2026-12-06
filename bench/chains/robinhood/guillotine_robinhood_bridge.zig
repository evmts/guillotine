//! The comparator calls the same archive replay and parity checks as the seven-profile sweep.
const std = @import("std");
const replay = @import("replay.zig");

export fn grobinhood_replay(workload: u8, out: ?*replay.Stats) c_int {
    const dest = out orelse return -1;
    const w = std.enums.fromInt(replay.Workload, workload) orelse return -1;
    var threaded = std.Io.Threaded.init_single_threaded;
    dest.* = replay.measure(.optimized, w, threaded.io()) catch |err| {
        std.log.err("optimized/{s} replay failed: {s}", .{ @tagName(w), @errorName(err) });
        return -2;
    };
    return 0;
}
