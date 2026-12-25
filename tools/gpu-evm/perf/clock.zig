//! A clock reference for timings. The GPU raises its clock only after about 30 ms of steady load and
//! lowers it again when the load stops, which changes every timing by up to a factor of three.
//! A fixed amount of arithmetic, run right before the work, shows the clock at that moment.
const std = @import("std");
const gpu = @import("gpu");

pub const Clock = struct {
    lib: gpu.device.Library,
    pipeline: gpu.device.Pipeline,
    out: gpu.device.Buffer,

    const threads = 1 << 16;
    /// Time of the reference work at the full clock of an M4 Pro (1578 MHz), in nanoseconds.
    pub const full_ns = 198_000;
    const source =
        \\#include <metal_stdlib>
        \\kernel void burn(device uint* o [[buffer(0)]], uint t [[thread_position_in_grid]]) {
        \\    uint x = t;
        \\    for (uint i = 0; i < 2000u; ++i) x = x * 33u + i;
        \\    o[t & 63u] = x;
        \\}
    ;

    pub fn init(dev: *gpu.device.Device) !Clock {
        var lib = try dev.compile(source);
        errdefer lib.deinit();
        var pipeline = try dev.pipeline(lib, "burn", &.{});
        errdefer pipeline.deinit();
        return .{ .lib = lib, .pipeline = pipeline, .out = try dev.buffer(256) };
    }

    pub fn deinit(self: *Clock) void {
        self.out.deinit();
        self.pipeline.deinit();
        self.lib.deinit();
        self.* = undefined;
    }

    /// Keeps the GPU busy without a gap until it reaches the full clock, for two seconds at most.
    pub fn ramp(self: *Clock, dev: *gpu.device.Device) !void {
        const units = 5;
        var queue: [4]gpu.device.Commands = undefined;
        for (&queue) |*c| c.* = try self.begin(dev, units);
        var busy: u64 = 0;
        var n: usize = 0;
        while (busy < 2 * std.time.ns_per_s) : (n += 1) {
            const ns = (try queue[n % 4].wait()).gpu_ns;
            busy += ns;
            queue[n % 4] = try self.begin(dev, units);
            if (ns * 100 < full_ns * units * 102) break;
        }
        for (0..4) |i| _ = try queue[(n + 1 + i) % 4].wait();
    }

    /// Queues the reference work. Wait for it after the work that follows it.
    pub fn start(self: *Clock, dev: *gpu.device.Device) !gpu.device.Commands {
        return self.begin(dev, 1);
    }

    fn begin(self: *Clock, dev: *gpu.device.Device, units: u32) !gpu.device.Commands {
        var commands = try dev.begin();
        for (0..units) |_| commands.dispatch(self.pipeline, self.out, &.{ 0, 0, 0, 0 }, threads);
        commands.commit();
        return commands;
    }
};

/// One timed pass and the time of the reference work before it.
pub const Sample = struct { ns: u64, clock: u64 };

/// The fastest of the passes that ran at the highest clock seen (within 5 percent).
pub fn fastest(samples: []const Sample) Sample {
    var top: u64 = std.math.maxInt(u64);
    for (samples) |s| top = @min(top, s.clock);
    var out: Sample = .{ .ns = std.math.maxInt(u64), .clock = top };
    for (samples) |s| {
        if (s.clock * 20 <= top * 21 and s.ns < out.ns) out = s;
    }
    return out;
}
