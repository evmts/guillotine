//! Facts about the machine that a measurement depends on, and how busy it is with other work.
const std = @import("std");
const builtin = @import("builtin");

pub const Host = struct {
    /// Commit, followed by `+changes` when tools/gpu-evm differs from it.
    revision: []const u8,
    date: []const u8,
    machine: []const u8,
    cpu: []const u8,
    cores: u32,
    performance_cores: u32,
    memory_gib: u64,
    os: []const u8,
    /// Driver class of the GPU and its number of cores.
    gpu: []const u8,
    gpu_cores: u32,
    zig: []const u8 = builtin.zig_version_string,
    /// Optimization mode of the benchmark and the engine's host code.
    mode: []const u8 = @tagName(builtin.mode),
    shader_flags: []const u8 = "-std=metal3.2 -O2",
};

fn capture(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (result.term != .exited or result.term.exited != 0) return error.HostCommandFailed;
    return std.mem.trim(u8, result.stdout, " \r\n");
}

pub fn describe(arena: std.mem.Allocator, io: std.Io) !Host {
    const keys = try capture(arena, io, &.{
        "/usr/sbin/sysctl", "-n",
        "hw.model",         "machdep.cpu.brand_string",
        "hw.physicalcpu",   "hw.perflevel0.physicalcpu",
        "hw.memsize",
    });
    var lines = std.mem.tokenizeScalar(u8, keys, '\n');
    const machine = lines.next() orelse return error.HostCommandFailed;
    const cpu = lines.next() orelse return error.HostCommandFailed;
    const cores = lines.next() orelse return error.HostCommandFailed;
    const fast = lines.next() orelse return error.HostCommandFailed;
    const memory = lines.next() orelse return error.HostCommandFailed;
    const graphics = try capture(arena, io, &.{ "/usr/sbin/ioreg", "-r", "-d", "1", "-w", "0", "-c", "IOAccelerator" });
    const commit = try capture(arena, io, &.{ "/usr/bin/git", "rev-parse", "HEAD" });
    const changes = try capture(arena, io, &.{ "/usr/bin/git", "status", "--porcelain", "--", "tools/gpu-evm" });
    return .{
        .revision = if (changes.len == 0) commit else try std.fmt.allocPrint(arena, "{s}+changes", .{commit}),
        .date = try capture(arena, io, &.{ "/bin/date", "-u", "+%Y-%m-%dT%H:%M:%SZ" }),
        .machine = machine,
        .cpu = cpu,
        .cores = try std.fmt.parseInt(u32, cores, 10),
        .performance_cores = try std.fmt.parseInt(u32, fast, 10),
        .memory_gib = (try std.fmt.parseInt(u64, memory, 10)) >> 30,
        .gpu = try property(graphics, "\"IOClass\" = \"", "\""),
        .gpu_cores = try std.fmt.parseInt(u32, try property(graphics, "\"gpu-core-count\" = ", "\n"), 10),
        .os = try capture(arena, io, &.{ "/usr/bin/sw_vers", "-productVersion" }),
    };
}

/// The text between `key` and `end` in the output of ioreg.
fn property(text: []const u8, key: []const u8, end: []const u8) ![]const u8 {
    const at = std.mem.find(u8, text, key) orelse return error.NoGpuProperty;
    const value = text[at + key.len ..];
    return value[0 .. std.mem.find(u8, value, end) orelse value.len];
}

/// Load caused by other processes, sampled while this one sleeps.
pub const Load = struct {
    /// One-minute load average.
    average: f64,
    /// Share of all CPU cores in use, 0 to 1.
    cpu: f64,
    /// Utilization that the GPU driver reports, 0 to 1.
    gpu: f64,
    /// Cores that did any work during the sample.
    cores_used: u32,
    /// Clock of the core that runs this program, in GHz. A slow clock here means that the system keeps
    /// the program on efficiency cores or limits the power.
    clock_ghz: f64,

    /// Above this, other work changes the result.
    pub fn busy(self: Load) bool {
        return self.cpu > 0.1 or self.gpu > 0.1;
    }
};

extern "c" fn getloadavg(out: [*]f64, count: c_int) c_int;
extern "c" fn mach_host_self() c_uint;
extern "c" fn host_processor_info(c_uint, flavor: c_int, cores: *c_uint, info: *[*][4]c_uint, count: *c_uint) c_int;

const max_cores = 128;

/// Busy and idle ticks of every core.
const Ticks = struct {
    cores: u32,
    busy: [max_cores]c_uint,
    idle: [max_cores]c_uint,

    fn read() !Ticks {
        var self: Ticks = undefined;
        var info: [*][4]c_uint = undefined;
        var count: c_uint = 0;
        // PROCESSOR_CPU_LOAD_INFO: user, system, idle and nice ticks. The kernel maps one page per call.
        const failure = host_processor_info(mach_host_self(), 2, &self.cores, &info, &count);
        if (failure != 0) return error.HostStatisticsFailed;
        self.cores = @min(self.cores, max_cores);
        for (info[0..self.cores], self.busy[0..self.cores], self.idle[0..self.cores]) |core, *busy, *idle| {
            busy.* = core[0] +% core[1] +% core[3];
            idle.* = core[2];
        }
        return self;
    }
};

/// Eight additions, each of which needs the result of the one before.
const chain =
    \\add %[x], %[x], #1
    \\add %[x], %[x], #1
    \\add %[x], %[x], #1
    \\add %[x], %[x], #1
    \\add %[x], %[x], #1
    \\add %[x], %[x], #1
    \\add %[x], %[x], #1
    \\add %[x], %[x], #1
;

/// Measures the clock with additions that take one cycle each. Null on other processors.
fn clock() ?f64 {
    if (builtin.cpu.arch != .aarch64) return null;
    const rounds = 8_000_000;
    var x: u64 = 0;
    const start = threadTime();
    for (0..rounds) |_| asm volatile (chain
        : [x] "+r" (x),
    );
    const ns = threadTime() - start;
    return @as(f64, rounds * 8) / @as(f64, @floatFromInt(@max(ns, 1)));
}

/// Processor time of the calling thread in nanoseconds: without the time that other work took from it.
pub fn threadTime() u64 {
    var at: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &at) != 0) return 0;
    return @as(u64, @intCast(at.sec)) * std.time.ns_per_s + @as(u64, @intCast(at.nsec));
}

pub fn load(arena: std.mem.Allocator, io: std.Io) !Load {
    const before: Ticks = try .read();
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    const after: Ticks = try .read();
    var busy: u64 = 0;
    var all: u64 = 0;
    var used: u32 = 0;
    for (0..after.cores) |i| {
        const work = after.busy[i] -% before.busy[i];
        busy += work;
        all += work + (after.idle[i] -% before.idle[i]);
        used += @intFromBool(work > 0);
    }
    var average: [1]f64 = undefined;
    if (getloadavg(&average, 1) != 1) return error.HostStatisticsFailed;
    return .{
        .average = average[0],
        .cpu = @as(f64, @floatFromInt(busy)) / @as(f64, @floatFromInt(@max(all, 1))),
        .cores_used = used,
        .clock_ghz = clock() orelse 0,
        .gpu = try utilization(arena, io),
    };
}

fn utilization(arena: std.mem.Allocator, io: std.Io) !f64 {
    const text = try capture(arena, io, &.{ "/usr/sbin/ioreg", "-r", "-d", "1", "-w", "0", "-c", "IOAccelerator" });
    const digits = try property(text, "\"Device Utilization %\"=", ",");
    return @as(f64, @floatFromInt(try std.fmt.parseInt(u32, digits, 10))) / 100.0;
}
