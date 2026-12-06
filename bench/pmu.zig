//! Cross-architecture hardware PMU and OS resource counter collector.
//!
//! - On Linux (`x86_64`, `aarch64`): opens hardware performance counters directly
//!   via `perf_event_open(2)` (`cycles`, `instructions`, `branches`, `branch_misses`,
//!   `cache_references`, `cache_misses`, `l1d_loads`, `l1d_load_misses`,
//!   `l1i_load_misses`, `dtlb_load_misses`). When blocked by `perf_event_paranoid`
//!   or container seccomp, degrades cleanly to `rusage` + hardware cycle ticks.
//! - On macOS (`aarch64` Apple Silicon, `x86_64`): collects `getrusage` page faults
//!   and context switches plus monotonic hardware ticks (`CNTVCT_EL0` / `RDTSC`).
//!   Pair with `scripts/arch-profile.py xctrace` for full Apple Silicon PMU counters.

const std = @import("std");
const builtin = @import("builtin");

pub const Backend = enum {
    linux_perf_event,
    rusage_plus_ticks,
    ticks_only,

    pub fn name(self: Backend) []const u8 {
        return switch (self) {
            .linux_perf_event => "linux_perf_event",
            .rusage_plus_ticks => "rusage_plus_ticks",
            .ticks_only => "ticks_only",
        };
    }
};

pub const Sample = struct {
    hw_ticks: u64 = 0,
    cycles: ?u64 = null,
    instructions: ?u64 = null,
    branches: ?u64 = null,
    branch_misses: ?u64 = null,
    cache_references: ?u64 = null,
    cache_misses: ?u64 = null,
    l1d_loads: ?u64 = null,
    l1d_load_misses: ?u64 = null,
    l1i_load_misses: ?u64 = null,
    dtlb_load_misses: ?u64 = null,
    minor_faults: u64 = 0,
    major_faults: u64 = 0,
    voluntary_csw: u64 = 0,
    involuntary_csw: u64 = 0,

    pub fn ipc(self: Sample) ?f64 {
        const cyc = self.cycles orelse return null;
        const ins = self.instructions orelse return null;
        if (cyc == 0) return null;
        return @as(f64, @floatFromInt(ins)) / @as(f64, @floatFromInt(cyc));
    }

    pub fn branchMissRatePct(self: Sample) ?f64 {
        const br = self.branches orelse return null;
        const miss = self.branch_misses orelse return null;
        if (br == 0) return null;
        return (@as(f64, @floatFromInt(miss)) / @as(f64, @floatFromInt(br))) * 100.0;
    }

    pub fn llcMissRatePct(self: Sample) ?f64 {
        const refs = self.cache_references orelse return null;
        const miss = self.cache_misses orelse return null;
        if (refs == 0) return null;
        return (@as(f64, @floatFromInt(miss)) / @as(f64, @floatFromInt(refs))) * 100.0;
    }

    pub fn l1dMissRatePct(self: Sample) ?f64 {
        const loads = self.l1d_loads orelse return null;
        const miss = self.l1d_load_misses orelse return null;
        if (loads == 0) return null;
        return (@as(f64, @floatFromInt(miss)) / @as(f64, @floatFromInt(loads))) * 100.0;
    }
};

pub inline fn readHwTicks() u64 {
    return switch (builtin.cpu.arch) {
        .x86_64 => blk: {
            var lo: u32 = undefined;
            var hi: u32 = undefined;
            asm volatile ("rdtsc"
                : [lo] "={eax}" (lo),
                  [hi] "={edx}" (hi),
            );
            break :blk (@as(u64, hi) << 32) | @as(u64, lo);
        },
        .aarch64 => blk: {
            var cnt: u64 = undefined;
            asm volatile ("mrs %[cnt], cntvct_el0"
                : [cnt] "=r" (cnt),
            );
            break :blk cnt;
        },
        else => 0,
    };
}

const RusageSnapshot = struct {
    minflt: i64 = 0,
    majflt: i64 = 0,
    nvcsw: i64 = 0,
    nivcsw: i64 = 0,
    available: bool = false,
};

fn readRusage() RusageSnapshot {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        if (comptime @hasDecl(std.c, "getrusage") and @hasDecl(std.c, "rusage")) {
            var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
            const rusage_self: c_int = 0;
            if (std.c.getrusage(rusage_self, &ru) == 0) {
                return .{
                    .minflt = @intCast(ru.minflt),
                    .majflt = @intCast(ru.majflt),
                    .nvcsw = @intCast(ru.nvcsw),
                    .nivcsw = @intCast(ru.nivcsw),
                    .available = true,
                };
            }
        }
    }
    return .{};
}

fn diffPos(after: i64, before: i64) u64 {
    if (after <= before) return 0;
    return @intCast(after - before);
}

// Linux perf_event_open constants and ABI struct (stable uapi/linux/perf_event.h)
const PERF_TYPE_HARDWARE: u32 = 0;
const PERF_TYPE_HW_CACHE: u32 = 3;

const PERF_COUNT_HW_CPU_CYCLES: u64 = 0;
const PERF_COUNT_HW_INSTRUCTIONS: u64 = 1;
const PERF_COUNT_HW_CACHE_REFERENCES: u64 = 2;
const PERF_COUNT_HW_CACHE_MISSES: u64 = 3;
const PERF_COUNT_HW_BRANCH_INSTRUCTIONS: u64 = 4;
const PERF_COUNT_HW_BRANCH_MISSES: u64 = 5;

const PERF_COUNT_HW_CACHE_L1D: u64 = 0;
const PERF_COUNT_HW_CACHE_L1I: u64 = 1;
const PERF_COUNT_HW_CACHE_DTLB: u64 = 3;
const PERF_COUNT_HW_CACHE_OP_READ: u64 = 0;
const PERF_COUNT_HW_CACHE_RESULT_ACCESS: u64 = 0;
const PERF_COUNT_HW_CACHE_RESULT_MISS: u64 = 1;

fn cacheConfig(cache: u64, op: u64, result: u64) u64 {
    return cache | (op << 8) | (result << 16);
}

const PERF_EVENT_IOC_ENABLE: u32 = 0x2400;
const PERF_EVENT_IOC_DISABLE: u32 = 0x2401;
const PERF_EVENT_IOC_RESET: u32 = 0x2403;

const PerfEventAttr = extern struct {
    type: u32 = 0,
    size: u32 = @sizeOf(PerfEventAttr),
    config: u64 = 0,
    sample_period_or_freq: u64 = 0,
    sample_type: u64 = 0,
    read_format: u64 = 0,
    flags: u64 = 0,
    wakeup_events_or_watermark: u32 = 0,
    bp_type: u32 = 0,
    config1_or_bp_addr: u64 = 0,
    config2_or_bp_len: u64 = 0,
    branch_sample_type: u64 = 0,
    sample_regs_user: u64 = 0,
    sample_stack_user: u32 = 0,
    clockid: i32 = 0,
    sample_regs_intr: u64 = 0,
    aux_watermark: u32 = 0,
    sample_max_stack: u16 = 0,
    reserved_2: u16 = 0,
    aux_sample_size: u32 = 0,
    reserved_3: u32 = 0,
    sig_data: u64 = 0,
    config3: u64 = 0,
};

const EventSpec = struct {
    ev_type: u32,
    config: u64,
};

const linux_events = [_]EventSpec{
    .{ .ev_type = PERF_TYPE_HARDWARE, .config = PERF_COUNT_HW_CPU_CYCLES },
    .{ .ev_type = PERF_TYPE_HARDWARE, .config = PERF_COUNT_HW_INSTRUCTIONS },
    .{ .ev_type = PERF_TYPE_HARDWARE, .config = PERF_COUNT_HW_BRANCH_INSTRUCTIONS },
    .{ .ev_type = PERF_TYPE_HARDWARE, .config = PERF_COUNT_HW_BRANCH_MISSES },
    .{ .ev_type = PERF_TYPE_HARDWARE, .config = PERF_COUNT_HW_CACHE_REFERENCES },
    .{ .ev_type = PERF_TYPE_HARDWARE, .config = PERF_COUNT_HW_CACHE_MISSES },
    .{ .ev_type = PERF_TYPE_HW_CACHE, .config = cacheConfig(PERF_COUNT_HW_CACHE_L1D, PERF_COUNT_HW_CACHE_OP_READ, PERF_COUNT_HW_CACHE_RESULT_ACCESS) },
    .{ .ev_type = PERF_TYPE_HW_CACHE, .config = cacheConfig(PERF_COUNT_HW_CACHE_L1D, PERF_COUNT_HW_CACHE_OP_READ, PERF_COUNT_HW_CACHE_RESULT_MISS) },
    .{ .ev_type = PERF_TYPE_HW_CACHE, .config = cacheConfig(PERF_COUNT_HW_CACHE_L1I, PERF_COUNT_HW_CACHE_OP_READ, PERF_COUNT_HW_CACHE_RESULT_MISS) },
    .{ .ev_type = PERF_TYPE_HW_CACHE, .config = cacheConfig(PERF_COUNT_HW_CACHE_DTLB, PERF_COUNT_HW_CACHE_OP_READ, PERF_COUNT_HW_CACHE_RESULT_MISS) },
};

pub const Collector = struct {
    backend: Backend,
    fds: [linux_events.len]i32 = @splat(-1),
    status_note: []const u8,
    start_ticks: u64 = 0,
    start_rusage: RusageSnapshot = .{},

    pub fn init() Collector {
        var self = Collector{
            .backend = .ticks_only,
            .status_note = "ticks_only",
        };
        const ru = readRusage();
        if (ru.available) {
            self.backend = .rusage_plus_ticks;
            self.status_note = if (builtin.os.tag == .macos)
                "rusage+cntvct (run scripts/arch-profile.py xctrace for Apple Silicon HW PMU)"
            else
                "rusage+ticks";
        }
        if (comptime builtin.os.tag == .linux) {
            var opened: usize = 0;
            var saw_eacces = false;
            for (linux_events, 0..) |ev, i| {
                var attr = PerfEventAttr{
                    .type = ev.ev_type,
                    .config = ev.config,
                    // bit 0: disabled=1, bit 5: exclude_kernel=1, bit 6: exclude_hv=1
                    .flags = (1 << 0) | (1 << 5) | (1 << 6),
                };
                const rc = std.os.linux.syscall5(
                    .perf_event_open,
                    @intFromPtr(&attr),
                    0, // pid = current thread
                    @as(usize, @bitCast(@as(isize, -1))), // any cpu
                    @as(usize, @bitCast(@as(isize, -1))), // standalone fd
                    0, // flags
                );
                const signed: isize = @bitCast(rc);
                if (signed >= 0) {
                    self.fds[i] = @intCast(signed);
                    opened += 1;
                } else if (signed == -13 or signed == -1) {
                    saw_eacces = true;
                }
            }
            if (opened > 0) {
                self.backend = .linux_perf_event;
                self.status_note = "linux perf_event_open HW PMU active";
            } else if (saw_eacces) {
                self.status_note = "perf_event_open denied (perf_event_paranoid > 2); using rusage+ticks";
            }
        }
        return self;
    }

    pub fn deinit(self: *Collector) void {
        if (comptime builtin.os.tag == .linux) {
            for (&self.fds) |*fd| {
                if (fd.* >= 0) {
                    _ = std.os.linux.close(fd.*);
                    fd.* = -1;
                }
            }
        }
    }

    pub fn start(self: *Collector) void {
        if (comptime builtin.os.tag == .linux) {
            for (self.fds) |fd| {
                if (fd >= 0) {
                    _ = std.os.linux.ioctl(fd, PERF_EVENT_IOC_RESET, 0);
                    _ = std.os.linux.ioctl(fd, PERF_EVENT_IOC_ENABLE, 0);
                }
            }
        }
        self.start_rusage = readRusage();
        self.start_ticks = readHwTicks();
    }

    pub fn stop(self: *Collector) Sample {
        const end_ticks = readHwTicks();
        if (comptime builtin.os.tag == .linux) {
            for (self.fds) |fd| {
                if (fd >= 0) {
                    _ = std.os.linux.ioctl(fd, PERF_EVENT_IOC_DISABLE, 0);
                }
            }
        }
        const end_rusage = readRusage();
        var sample = Sample{
            .hw_ticks = end_ticks -% self.start_ticks,
            .minor_faults = diffPos(end_rusage.minflt, self.start_rusage.minflt),
            .major_faults = diffPos(end_rusage.majflt, self.start_rusage.majflt),
            .voluntary_csw = diffPos(end_rusage.nvcsw, self.start_rusage.nvcsw),
            .involuntary_csw = diffPos(end_rusage.nivcsw, self.start_rusage.nivcsw),
        };
        if (comptime builtin.os.tag == .linux) {
            var vals: [linux_events.len]?u64 = @splat(null);
            for (self.fds, 0..) |fd, i| {
                if (fd >= 0) {
                    var count: u64 = 0;
                    const n = std.os.linux.read(fd, std.mem.asBytes(&count).ptr, @sizeOf(u64));
                    if (n == @sizeOf(u64)) vals[i] = count;
                }
            }
            sample.cycles = vals[0];
            sample.instructions = vals[1];
            sample.branches = vals[2];
            sample.branch_misses = vals[3];
            sample.cache_references = vals[4];
            sample.cache_misses = vals[5];
            sample.l1d_loads = vals[6];
            sample.l1d_load_misses = vals[7];
            sample.l1i_load_misses = vals[8];
            sample.dtlb_load_misses = vals[9];
        }
        return sample;
    }
};

test "pmu collector initializes, measures, and computes derived metrics cleanly" {
    var col = Collector.init();
    defer col.deinit();
    col.start();
    var acc: u64 = 0;
    for (0..4096) |i| {
        acc +%= @as(u64, i) *% 2654435761;
    }
    std.mem.doNotOptimizeAway(&acc);
    const s = col.stop();
    try std.testing.expect(s.minor_faults < 10_000_000);

    const synth = Sample{
        .cycles = 1000,
        .instructions = 2500,
        .branches = 200,
        .branch_misses = 10,
        .cache_references = 500,
        .cache_misses = 25,
        .l1d_loads = 1000,
        .l1d_load_misses = 40,
    };
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), synth.ipc().?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), synth.branchMissRatePct().?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), synth.llcMissRatePct().?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), synth.l1dMissRatePct().?, 1e-6);
}
