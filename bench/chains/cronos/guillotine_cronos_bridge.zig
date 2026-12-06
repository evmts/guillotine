//! In-process C ABI for the independent revm comparator.

const std = @import("std");
const workloads = @import("workloads.zig");

export fn gcronos_fixture(index: usize) ?*const workloads.Fixture {
    if (index >= workloads.fixtures.len) return null;
    return &workloads.fixtures[index];
}

export fn gcronos_bench(index: usize, profile: u8, out: *workloads.Result) c_int {
    const sample = gcronos_fixture(index) orelse return -1;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const allocator = std.heap.smp_allocator;
    out.* = (switch (profile) {
        0 => workloads.run(.portable, io, allocator, sample.*),
        1 => workloads.run(.optimized, io, allocator, sample.*),
        2 => workloads.run(.keccak_cached, io, allocator, sample.*),
        3 => workloads.run(.jit_aggressive, io, allocator, sample.*),
        else => return -1,
    }) catch |err| {
        std.log.err("Cronos benchmark failed: {s}", .{@errorName(err)});
        return -2;
    };
    return 0;
}
