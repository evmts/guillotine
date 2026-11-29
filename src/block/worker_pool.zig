//! Persistent worker threads for block execution. Threads start once, park on a
//! futex between jobs and keep the Block-STM tables of the previous block.
const std = @import("std");
const scheduler = @import("scheduler.zig");
const Atomic = std.atomic.Value;

pub const WorkerPool = struct {
    /// Polls of the wake word before a waiter parks in the kernel.
    const spin_limit = 2000;
    const stack_size = 32 * 1024 * 1024;

    allocator: std.mem.Allocator,
    io: std.Io,
    threads: []std.Thread,
    /// Tables one block leaves behind for the next.
    state: scheduler.Retained,
    generation: Atomic(u32) align(std.atomic.cache_line) = .init(0),
    pending: Atomic(u32) align(std.atomic.cache_line) = .init(0),
    stopping: Atomic(bool) = .init(false),
    context: *anyopaque = undefined,
    function: *const fn (*anyopaque, usize) void = undefined,
    limit: usize = 0,

    /// `allocator` must support concurrent allocations. One caller dispatches at a time.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, count: usize) !*WorkerPool {
        if (count == 0) return error.InvalidThreadCount;
        const self = try allocator.create(WorkerPool);
        errdefer allocator.destroy(self);
        const threads = try allocator.alloc(std.Thread, count);
        errdefer allocator.free(threads);
        self.* = .{ .allocator = allocator, .io = io, .threads = threads[0..0], .state = .init(allocator) };
        errdefer self.state.deinit();
        errdefer self.join();
        for (threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{ .stack_size = stack_size }, loop, .{ self, index });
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

    pub fn size(self: *const WorkerPool) usize {
        return self.threads.len;
    }

    /// Run `function(context, index)` on the first `count` workers and return
    /// once every one of them has finished.
    pub fn dispatch(
        self: *WorkerPool,
        count: usize,
        context: *anyopaque,
        function: *const fn (*anyopaque, usize) void,
    ) void {
        self.context = context;
        self.function = function;
        self.limit = @min(count, self.threads.len);
        const total: u32 = @intCast(self.threads.len);
        self.pending.store(total, .release);
        _ = self.generation.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.generation.raw, total);
        var spins: u32 = 0;
        while (true) {
            const left = self.pending.load(.acquire);
            if (left == 0) return;
            if (spins < spin_limit) {
                spins += 1;
                std.atomic.spinLoopHint();
                continue;
            }
            self.io.futexWaitUncancelable(u32, &self.pending.raw, left);
        }
    }

    fn next(self: *WorkerPool, seen: u32) u32 {
        var spins: u32 = 0;
        while (true) {
            const now = self.generation.load(.acquire);
            if (now != seen) return now;
            if (spins < spin_limit) {
                spins += 1;
                std.atomic.spinLoopHint();
                continue;
            }
            self.io.futexWaitUncancelable(u32, &self.generation.raw, seen);
        }
    }

    fn loop(self: *WorkerPool, index: usize) void {
        var seen: u32 = 0;
        while (true) {
            seen = self.next(seen);
            if (self.stopping.load(.acquire)) return;
            if (index < self.limit) self.function(self.context, index);
            // Wake the dispatcher on every completion: it re-reads the count.
            _ = self.pending.fetchSub(1, .acq_rel);
            self.io.futexWake(u32, &self.pending.raw, 1);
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
