//! Persistent worker threads for block execution. The thread that dispatches a
//! job runs it as worker 0, so a pool of `count` workers owns `count - 1`
//! threads and never runs more threads than it was asked for. Pool threads
//! start once, poll for `spin_ns` between jobs, then park on a futex. The pool
//! keeps the Block-STM tables of the previous block.
const std = @import("std");
const scheduler = @import("scheduler.zig");
const Atomic = std.atomic.Value;

pub const WorkerPool = struct {
    /// Default of `spin_ns`: about what one park and wake costs, so polling
    /// first is never worse than twice the better choice.
    pub const default_spin_ns: u64 = 100 * std.time.ns_per_us;
    /// Stack of a pool thread. The dispatching thread runs worker 0 on its own
    /// stack, which must be deep enough for the job (an EVM call stack).
    pub const stack_size = 32 * 1024 * 1024;
    /// Polls between two clock readings of a waiting thread.
    const polls_per_clock = 64;

    allocator: std.mem.Allocator,
    io: std.Io,
    /// Workers 1 and up. Worker 0 is the dispatching thread.
    threads: []std.Thread,
    /// Tables one block leaves behind for the next.
    state: scheduler.Retained,
    /// How long an idle worker polls for the next job before it parks in the
    /// kernel. A longer window saves wake-ups on dedicated cores; on shared
    /// cores a polling worker uses up its time slice and is preempted when
    /// work arrives. Zero parks at once. Safe to update between dispatches.
    spin_ns: Atomic(u64) = .init(default_spin_ns),
    generation: Atomic(u32) align(std.atomic.cache_line) = .init(0),
    pending: Atomic(u32) align(std.atomic.cache_line) = .init(0),
    stopping: Atomic(bool) = .init(false),
    context: *anyopaque = undefined,
    function: *const fn (*anyopaque, usize) void = undefined,
    limit: usize = 0,

    /// A pool of `count` workers: `count - 1` threads and the dispatching thread.
    /// `allocator` must support concurrent allocations. One caller dispatches at a time.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, count: usize) !*WorkerPool {
        if (count == 0) return error.InvalidThreadCount;
        const self = try allocator.create(WorkerPool);
        errdefer allocator.destroy(self);
        const threads = try allocator.alloc(std.Thread, count - 1);
        errdefer allocator.free(threads);
        self.* = .{ .allocator = allocator, .io = io, .threads = threads[0..0], .state = .init(allocator) };
        errdefer self.state.deinit();
        errdefer self.join();
        for (threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{ .stack_size = stack_size }, loop, .{ self, index + 1 });
            self.threads = threads[0 .. index + 1];
        }
        return self;
    }

    pub fn deinit(self: *WorkerPool) void {
        const allocator = self.allocator;
        self.join();
        self.state.deinit();
        allocator.free(self.threads.ptr[0..self.threads.len]);
        allocator.destroy(self);
    }

    fn join(self: *WorkerPool) void {
        self.stopping.store(true, .release);
        _ = self.generation.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.generation.raw, std.math.maxInt(u32));
        for (self.threads) |thread| thread.join();
    }

    /// Number of workers, the dispatching thread included.
    pub fn size(self: *const WorkerPool) usize {
        return self.threads.len + 1;
    }

    /// Read the idle polling window in nanoseconds atomically.
    pub fn getSpinNs(self: *const WorkerPool) u64 {
        return self.spin_ns.load(.monotonic);
    }

    /// Update the idle polling window in nanoseconds atomically (race-free against idle workers).
    pub fn setSpinNs(self: *WorkerPool, ns: u64) void {
        self.spin_ns.store(ns, .monotonic);
    }

    /// Run `function(context, index)` on the first `count` workers and return
    /// once every one of them has finished. The caller runs index 0.
    pub fn dispatch(
        self: *WorkerPool,
        count: usize,
        context: *anyopaque,
        function: *const fn (*anyopaque, usize) void,
    ) void {
        if (count == 0) return;
        self.context = context;
        self.function = function;
        self.limit = @min(count, self.size());
        const helpers: u32 = @intCast(self.threads.len);
        self.pending.store(helpers, .release);
        _ = self.generation.fetchAdd(1, .release);
        if (helpers != 0) self.io.futexWake(u32, &self.generation.raw, helpers);
        function(context, 0);
        var polls: u32 = 0;
        var started: ?u64 = null;
        while (true) {
            const left = self.pending.load(.acquire);
            if (left == 0) return;
            if (!self.keepPolling(&polls, &started)) {
                self.io.futexWaitUncancelable(u32, &self.pending.raw, left);
                started = null;
            }
        }
    }

    /// One poll of a waiting thread. False once it polled for `spin_ns`.
    fn keepPolling(self: *const WorkerPool, polls: *u32, started: *?u64) bool {
        polls.* +%= 1;
        if (polls.* % polls_per_clock != 0) {
            std.atomic.spinLoopHint();
            return true;
        }
        const now = self.clock();
        const since = started.* orelse now;
        started.* = since;
        return now -| since < self.spin_ns.load(.monotonic);
    }

    fn clock(self: *const WorkerPool) u64 {
        return @intCast(@max(std.Io.Timestamp.now(self.io, .awake).nanoseconds, 0));
    }

    fn next(self: *WorkerPool, seen: u32) u32 {
        var polls: u32 = 0;
        var started: ?u64 = null;
        while (true) {
            const now = self.generation.load(.acquire);
            if (now != seen) return now;
            if (!self.keepPolling(&polls, &started)) {
                self.io.futexWaitUncancelable(u32, &self.generation.raw, seen);
                started = null;
            }
        }
    }

    fn loop(self: *WorkerPool, index: usize) void {
        var seen: u32 = 0;
        while (true) {
            seen = self.next(seen);
            if (self.stopping.load(.acquire)) return;
            if (index < self.limit) self.function(self.context, index);
            // Wake the dispatcher on the last completion: it sleeps on the count.
            if (self.pending.fetchSub(1, .acq_rel) == 1) self.io.futexWake(u32, &self.pending.raw, 1);
        }
    }
};

test "WorkerPool runs every job on the requested workers and reuses its threads" {
    const Job = struct {
        hits: [8]Atomic(u32) = @splat(.init(0)),

        fn run(context: *anyopaque, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.hits[index].fetchAdd(1, .monotonic);
        }
    };
    const pool = try WorkerPool.init(std.testing.allocator, std.testing.io, 4);
    defer pool.deinit();
    var job: Job = .{};
    for (0..100) |round| pool.dispatch(if (round % 2 == 0) 4 else 2, &job, Job.run);
    pool.dispatch(64, &job, Job.run);
    for (job.hits[0..2]) |*hit| try std.testing.expectEqual(101, hit.load(.monotonic));
    for (job.hits[2..4]) |*hit| try std.testing.expectEqual(51, hit.load(.monotonic));
    for (job.hits[4..]) |*hit| try std.testing.expectEqual(0, hit.load(.monotonic));
    try std.testing.expectError(error.InvalidThreadCount, WorkerPool.init(std.testing.allocator, std.testing.io, 0));
}

test "WorkerPool runs every dispatch whether idle workers park at once or keep polling" {
    const Job = struct {
        hits: [4]Atomic(u32) = @splat(.init(0)),

        fn run(context: *anyopaque, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.hits[index].fetchAdd(1, .monotonic);
        }
    };
    // Zero parks every worker in the kernel before the next dispatch arrives.
    // A minute keeps every worker polling for the whole test.
    for ([_]u64{ 0, 50 * std.time.ns_per_us, std.time.ns_per_min }) |spin_ns| {
        const pool = try WorkerPool.init(std.testing.allocator, std.testing.io, 3);
        defer pool.deinit();
        pool.setSpinNs(spin_ns);
        var job: Job = .{};
        for (0..200) |round| {
            pool.dispatch(3, &job, Job.run);
            // Give workers time to park when the window is short.
            if (round % 50 == 0) try std.testing.io.sleep(.fromMilliseconds(2), .awake);
        }
        for (job.hits[0..3]) |*hit| try std.testing.expectEqual(200, hit.load(.monotonic));
        try std.testing.expectEqual(0, job.hits[3].load(.monotonic));
    }
}

test "WorkerPool runs worker 0 on the dispatching thread and owns one thread less than its size" {
    const Job = struct {
        caller: std.Thread.Id,
        on_caller: [3]Atomic(u32) = @splat(.init(0)),
        elsewhere: [3]Atomic(u32) = @splat(.init(0)),

        fn run(context: *anyopaque, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const counts = if (std.Thread.getCurrentId() == self.caller) &self.on_caller else &self.elsewhere;
            _ = counts[index].fetchAdd(1, .monotonic);
        }
    };
    const alone = try WorkerPool.init(std.testing.allocator, std.testing.io, 1);
    defer alone.deinit();
    try std.testing.expectEqual(1, alone.size());
    try std.testing.expectEqual(0, alone.threads.len);
    var single: Job = .{ .caller = std.Thread.getCurrentId() };
    for (0..10) |_| alone.dispatch(5, &single, Job.run);
    alone.dispatch(0, &single, Job.run);
    try std.testing.expectEqual(10, single.on_caller[0].load(.monotonic));

    const pool = try WorkerPool.init(std.testing.allocator, std.testing.io, 3);
    defer pool.deinit();
    try std.testing.expectEqual(3, pool.size());
    try std.testing.expectEqual(2, pool.threads.len);
    var job: Job = .{ .caller = std.Thread.getCurrentId() };
    for (0..50) |_| pool.dispatch(3, &job, Job.run);
    try std.testing.expectEqual(50, job.on_caller[0].load(.monotonic));
    try std.testing.expectEqual(0, job.elsewhere[0].load(.monotonic));
    for (1..3) |index| {
        try std.testing.expectEqual(0, job.on_caller[index].load(.monotonic));
        try std.testing.expectEqual(50, job.elsewhere[index].load(.monotonic));
    }
}
