//! Host threads for data-parallel passes over a batch, and the clock of the statistics.
const std = @import("std");
const c = std.c;

/// Nanoseconds of a monotonic clock. Zero when the system has none.
pub fn now() u64 {
    var ts: c.timespec = undefined;
    const clock: c.clockid_t = if (@import("builtin").os.tag == .macos) .UPTIME_RAW else .MONOTONIC;
    if (c.clock_gettime(clock, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Polls before a thread goes to sleep: a few microseconds, so that short passes in a row do not
/// pay for a wakeup each.
const spins: u32 = 8000;

fn must(code: c.E) void {
    std.debug.assert(code == .SUCCESS);
}

/// Persistent workers. One thread at a time may call `run`.
pub const Pool = struct {
    allocator: std.mem.Allocator,
    shared: *Shared,
    threads: []std.Thread,

    const Call = *const fn (context: *anyopaque, worker: u32) void;
    const Shared = struct {
        mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
        wake: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
        idle: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
        /// Number of jobs so far; workers wait until it changes.
        ticket: std.atomic.Value(u32) = .init(0),
        /// Workers that still run the current job.
        busy: std.atomic.Value(u32) = .init(0),
        /// Workers asleep or entering `wake`.
        sleeping: std.atomic.Value(u32) = .init(0),
        /// Caller asleep or entering `idle`.
        waiting_idle: std.atomic.Value(bool) = .init(false),
        call: ?Call = null,
        context: ?*anyopaque = null,
    };

    /// Starts `width - 1` workers; the caller of `run` is the last one.
    pub fn init(allocator: std.mem.Allocator, count: u32) !Pool {
        const shared = try allocator.create(Shared);
        errdefer allocator.destroy(shared);
        shared.* = .{};
        const threads = try allocator.alloc(std.Thread, @max(count, 1) - 1);
        errdefer allocator.free(threads);
        var started: usize = 0;
        errdefer halt(shared, threads[0..started]);
        for (threads, 1..) |*thread, id| {
            thread.* = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, work, .{ shared, @as(u32, @intCast(id)) });
            started = id;
        }
        return .{ .allocator = allocator, .shared = shared, .threads = threads };
    }

    pub fn deinit(self: *Pool) void {
        halt(self.shared, self.threads);
        self.allocator.free(self.threads);
        self.allocator.destroy(self.shared);
        self.* = undefined;
    }

    /// Threads that take part in a `run`, the caller included.
    pub fn width(self: *const Pool) u32 {
        return @intCast(self.threads.len + 1);
    }

    /// Encoding and sender grouping wake the entire pool and wait for the last worker.
    /// Keep at least four encoding chunks or two grouping chunks per participant.
    pub fn parallelInput(self: *const Pool, count: usize) bool {
        const workers: usize = self.width();
        return workers > 1 and count > @max(8192, workers * 4096);
    }

    /// Runs `body(context, worker)` on every thread and returns when all of them are done.
    /// `context` is a mutable pointer. Workers share the work through atomics, see `Chunks`.
    pub fn run(self: *Pool, context: anytype, comptime body: fn (@TypeOf(context), u32) void) void {
        if (self.threads.len == 0) return body(context, 0);
        const Context = @TypeOf(context);
        const erased = struct {
            fn call(raw: *anyopaque, worker: u32) void {
                const typed: Context = @ptrCast(@alignCast(raw));
                body(typed, worker);
            }
        };
        const shared = self.shared;
        shared.busy.store(@intCast(self.threads.len), .release);
        shared.call = erased.call;
        shared.context = @ptrCast(context);
        announce(shared);
        body(context, 0);
        waitIdle(shared);
    }

    fn announce(shared: *Shared) void {
        _ = shared.ticket.fetchAdd(1, .seq_cst);
        if (shared.sleeping.load(.seq_cst) == 0) return;
        must(c.pthread_mutex_lock(&shared.mutex));
        must(c.pthread_cond_broadcast(&shared.wake));
        must(c.pthread_mutex_unlock(&shared.mutex));
    }

    fn halt(shared: *Shared, threads: []std.Thread) void {
        shared.call = null;
        announce(shared);
        for (threads) |thread| thread.join();
    }

    fn waitIdle(shared: *Shared) void {
        for (0..spins) |_| {
            if (shared.busy.load(.acquire) == 0) return;
            std.atomic.spinLoopHint();
        }
        must(c.pthread_mutex_lock(&shared.mutex));
        shared.waiting_idle.store(true, .seq_cst);
        while (shared.busy.load(.seq_cst) != 0) must(c.pthread_cond_wait(&shared.idle, &shared.mutex));
        shared.waiting_idle.store(false, .monotonic);
        must(c.pthread_mutex_unlock(&shared.mutex));
    }

    fn waitTicket(shared: *Shared, seen: u32) u32 {
        for (0..spins) |_| {
            const ticket = shared.ticket.load(.acquire);
            if (ticket != seen) return ticket;
            std.atomic.spinLoopHint();
        }
        must(c.pthread_mutex_lock(&shared.mutex));
        _ = shared.sleeping.fetchAdd(1, .seq_cst);
        while (shared.ticket.load(.seq_cst) == seen) must(c.pthread_cond_wait(&shared.wake, &shared.mutex));
        const ticket = shared.ticket.load(.acquire);
        _ = shared.sleeping.fetchSub(1, .monotonic);
        must(c.pthread_mutex_unlock(&shared.mutex));
        return ticket;
    }

    fn work(shared: *Shared, id: u32) void {
        var seen: u32 = 0;
        while (true) {
            seen = waitTicket(shared, seen);
            const call = shared.call orelse return;
            const context = shared.context orelse return;
            call(context, id);
            if (shared.busy.fetchSub(1, .seq_cst) != 1) continue;
            if (!shared.waiting_idle.load(.seq_cst)) continue;
            must(c.pthread_mutex_lock(&shared.mutex));
            must(c.pthread_cond_signal(&shared.idle));
            must(c.pthread_mutex_unlock(&shared.mutex));
        }
    }
};

/// Hands out consecutive pieces of [0, len) to the threads of one `run`.
pub const Chunks = struct {
    next: std.atomic.Value(usize) = .init(0),
    len: usize,
    step: usize,

    pub const Range = struct { first: usize, last: usize };

    pub fn take(self: *Chunks) ?Range {
        const first = self.next.fetchAdd(self.step, .monotonic);
        if (first >= self.len) return null;
        return .{ .first = first, .last = @min(first + self.step, self.len) };
    }
};

test "every worker takes part and every chunk is handed out once" {
    var pool = try Pool.init(std.testing.allocator, 4);
    defer pool.deinit();
    const Sum = struct {
        chunks: Chunks,
        seen: [1000]std.atomic.Value(u32) = @splat(.init(0)),
        workers: std.atomic.Value(u32) = .init(0),

        fn body(self: *@This(), worker: u32) void {
            _ = self.workers.fetchOr(@as(u32, 1) << @intCast(worker), .monotonic);
            while (self.chunks.take()) |range| {
                for (self.seen[range.first..range.last]) |*n| _ = n.fetchAdd(1, .monotonic);
            }
        }
    };
    for (0..200) |_| {
        var sum: Sum = .{ .chunks = .{ .len = 1000, .step = 7 } };
        pool.run(&sum, Sum.body);
        try std.testing.expectEqual(@as(u32, 15), sum.workers.load(.monotonic));
        for (&sum.seen) |*n| try std.testing.expectEqual(@as(u32, 1), n.load(.monotonic));
    }
}

test "pool wakes workers reliably across both spin and sleep transitions" {
    var pool = try Pool.init(std.testing.allocator, 4);
    defer pool.deinit();
    const Ping = struct {
        count: std.atomic.Value(u32) = .init(0),
        delay: bool = false,

        fn body(self: *@This(), worker: u32) void {
            if (self.delay and worker == 1) {
                var ts: c.timespec = .{ .sec = 0, .nsec = 500_000 };
                _ = c.nanosleep(&ts, null);
            }
            _ = self.count.fetchAdd(1, .monotonic);
        }
    };
    for (0..40) |i| {
        if (i % 5 == 0) {
            var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
            _ = c.nanosleep(&ts, null);
        }
        var ping: Ping = .{ .delay = i % 7 == 0 };
        pool.run(&ping, Ping.body);
        try std.testing.expectEqual(@as(u32, 4), ping.count.load(.monotonic));
    }
}

test "input passes amortize every worker wakeup and keep a serial floor" {
    for ([_]u32{ 1, 2, 4, 8 }) |width| {
        var pool = try Pool.init(std.testing.allocator, width);
        defer pool.deinit();
        const boundary = @max(8192, width * 4096);
        try std.testing.expect(!pool.parallelInput(boundary));
        try std.testing.expectEqual(width > 1, pool.parallelInput(boundary + 1));
        try std.testing.expect(!pool.parallelInput(4096));
    }
}
