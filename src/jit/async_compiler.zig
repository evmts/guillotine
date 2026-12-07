//! Background asynchronous Tier 2 JIT compilation pool.
//!
//! Workers run pure CPU code generation (`compiler.assembleNativeBytes`) with
//! thread-local scratch arenas, never touching `ExecPool`, `MAP_JIT`, or
//! `JitCache` tables. Finished machine-code byte buffers are returned to the
//! owning execution thread via a lock-guarded completion queue, checked with a
//! single atomic load (`hasCompleted`) on the hot lookup path.
//!
//! The execution thread never waits for a worker. `submitEx` and `tryDrain`
//! take the queue lock with one attempt and give up when a worker holds it,
//! because the kernel may have preempted that worker for a whole time slice.
//! A refused submission is repeated by a later lookup and a refused drain by
//! the next one. Workers lower their own scheduling priority (Linux nice 10),
//! so execution runs first when the pool shares its cores.
//!
//! Ownership:
//! - `submit` duplicates `code` into `Job.code_copy`; on queue full, a busy
//!   lock or OOM it returns `false` without blocking the execution thread.
//! - A worker takes ownership of `Job.code_copy`, produces `Result.native` (or
//!   `null` when ineligible/failed), and moves both into `completed`.
//! - `drain` and `tryDrain` transfer ownership of every `Result` to the caller,
//!   which must call `Result.deinit(allocator)` (or take ownership of `code_copy`).
//! - `deinit` signals shutdown, joins every worker, and frees all unconsumed
//!   pending jobs and completed results.

const std = @import("std");
const builtin = @import("builtin");
const compiler = @import("compiler.zig");
const options_mod = @import("options.zig");
const template = @import("template.zig");
const audit = @import("audit.zig");
const invariant = @import("invariant.zig");

const Atomic = std.atomic.Value;
const Options = options_mod.Options;

inline fn readTicks() u64 {
    return switch (comptime builtin.cpu.arch) {
        .x86_64 => blk: {
            var lo: u32 = undefined;
            var hi: u32 = undefined;
            asm volatile ("rdtsc"
                : [lo] "={eax}" (lo),
                  [hi] "={edx}" (hi),
            );
            break :blk (@as(u64, hi) << 32) | lo;
        },
        .aarch64 => asm volatile ("mrs %[ret], cntvct_el0"
            : [ret] "=r" (-> u64),
        ),
        else => audit.nowNs(),
    };
}

pub const max_workers: usize = 8;
pub const default_queue_capacity: usize = 256;
/// Nice value of a compile worker on Linux. A worker already nicer keeps its value.
pub const worker_nice: i32 = 10;
const worker_stack_size: usize = 4 * 1024 * 1024;
const scratch_retain_limit: usize = 2 * 1024 * 1024;

pub const JobSpec = struct {
    hash: [32]u8,
    tag: u64,
    hot_tag: u64,
    options: Options,
    options_bits: u64,
    hits: u32,
    work_per_hit: u32 = 1,
    priority: u64 = 0,
    is_template: bool = false,
    family_idx: u16 = template.none_u16,
    param_mask: template.ParamMask = .{},
    record_ticks: bool = false,
    record_compile_timing: bool = false,
};

pub const Job = struct {
    hash: [32]u8,
    tag: u64,
    hot_tag: u64,
    options: Options,
    options_bits: u64,
    hits: u32,
    work_per_hit: u32 = 1,
    priority: u64 = 0,
    is_template: bool = false,
    family_idx: u16 = template.none_u16,
    param_mask: template.ParamMask = .{},
    record_ticks: bool = false,
    record_compile_timing: bool = false,
    code_copy: []u8,

    pub fn deinit(self: *Job, allocator: std.mem.Allocator) void {
        if (self.code_copy.len != 0) allocator.free(self.code_copy);
        self.code_copy = &.{};
    }
};

pub const Result = struct {
    hash: [32]u8,
    tag: u64,
    hot_tag: u64,
    options: Options,
    options_bits: u64,
    hits: u32,
    work_per_hit: u32 = 1,
    is_template: bool = false,
    family_idx: u16 = template.none_u16,
    param_mask: template.ParamMask = .{},
    compile_ticks: u64 = 0,
    compile_ns: u64 = 0,
    code_copy: []u8,
    native: ?compiler.NativeBytes,
    failed: bool = false,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        if (self.native) |*n| n.deinit(allocator);
        self.native = null;
        if (self.code_copy.len != 0) allocator.free(self.code_copy);
        self.code_copy = &.{};
    }
};

pub const AsyncCompiler = if (builtin.single_threaded or builtin.target.os.tag == .freestanding) struct {
    pub fn init(_: std.mem.Allocator, _: usize, _: usize) !*@This() {
        return error.ThreadsUnavailable;
    }
    pub fn deinit(_: *@This()) void {}
    pub fn submit(_: *@This(), _: [32]u8, _: u64, _: u64, _: Options, _: u64, _: u32, _: []const u8) bool {
        return false;
    }
    pub fn submitEx(_: *@This(), _: JobSpec, _: []const u8) bool {
        return false;
    }
    pub fn hasCompleted(_: *const @This()) bool {
        return false;
    }
    pub fn drain(_: *@This(), _: std.mem.Allocator, _: *std.ArrayList(Result)) !void {}
    pub fn tryDrain(_: *@This(), _: std.mem.Allocator, _: *std.ArrayList(Result)) !bool {
        return true;
    }
    pub fn waitIdle(_: *@This()) void {}
} else struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    threads: []std.Thread,
    queue_cap: usize,

    lock: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
    pending: std.ArrayList(Job) = .empty,
    completed: std.ArrayList(Result) = .empty,
    /// Number of accepted in-flight jobs whose completion slots are already reserved
    /// in `completed` capacity, guaranteeing `pushResult` never allocates or fails.
    reserved_completed: usize = 0,

    work_seq: Atomic(u32) align(std.atomic.cache_line) = .init(0),
    in_flight: Atomic(u32) align(std.atomic.cache_line) = .init(0),
    completed_ready: Atomic(bool) align(std.atomic.cache_line) = .init(false),
    stopping: Atomic(bool) = .init(false),
    submit_failures: Atomic(u64) = .init(0),
    compile_failures: Atomic(u64) = .init(0),
    /// Submissions and drains the execution thread gave up because a worker held the lock.
    contended: Atomic(u64) = .init(0),
    /// Workers that could not lower their scheduling priority.
    priority_failures: Atomic(u32) = .init(0),

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    fn acquire(mutex: *std.atomic.Mutex) void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    /// Creates a background pool with `worker_count` threads (clamped to `[1, max_workers]`).
    /// `allocator` must be thread-safe (`smp_allocator`, `c_allocator`, or `std.testing.allocator`).
    pub fn init(allocator: std.mem.Allocator, worker_count: usize, queue_cap: usize) !*Self {
        if (worker_count == 0 or worker_count > max_workers) return error.InvalidConfig;
        const cap = if (queue_cap == 0) default_queue_capacity else queue_cap;
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        const threads = try allocator.alloc(std.Thread, worker_count);
        errdefer allocator.free(threads);
        self.* = .{
            .allocator = allocator,
            .threads = threads[0..0],
            .queue_cap = cap,
        };
        errdefer self.shutdownAndFreeQueues();
        for (threads, 0..) |*thread, idx| {
            thread.* = try std.Thread.spawn(.{ .stack_size = worker_stack_size }, workerLoop, .{self});
            self.threads = threads[0 .. idx + 1];
        }
        invariant.assert(self.threads.len == worker_count, "AsyncCompiler init: thread count mismatch");
        return self;
    }

    fn shutdownAndFreeQueues(self: *Self) void {
        self.stopping.store(true, .release);
        _ = self.work_seq.fetchAdd(1, .release);
        io().futexWake(u32, &self.work_seq.raw, std.math.maxInt(u32));
        for (self.threads) |thread| thread.join();
        invariant.assert(self.in_flight.load(.acquire) == self.pending.items.len, "AsyncCompiler: in_flight mismatch");
        invariant.assert(self.reserved_completed == self.pending.items.len, "AsyncCompiler: reserved mismatch");
        for (self.pending.items) |*job| job.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        for (self.completed.items) |*res| res.deinit(self.allocator);
        self.completed.deinit(self.allocator);
    }

    pub fn deinit(self: *Self) void {
        const allocator = self.allocator;
        const threads_ptr = self.threads.ptr;
        const threads_len = self.threads.len;
        self.shutdownAndFreeQueues();
        allocator.free(threads_ptr[0..threads_len]);
        allocator.destroy(self);
    }

    /// Non-blocking hot-path check for finished background compilations.
    pub inline fn hasCompleted(self: *const Self) bool {
        return self.completed_ready.load(.acquire);
    }

    /// Enqueues `code` for background compilation. Returns `false` if the queue is
    /// full or allocation fails; never blocks the execution thread.
    pub fn submit(
        self: *Self,
        hash: [32]u8,
        tag: u64,
        hot_tag: u64,
        options: Options,
        options_bits: u64,
        hits: u32,
        code: []const u8,
    ) bool {
        return self.submitEx(.{
            .hash = hash,
            .tag = tag,
            .hot_tag = hot_tag,
            .options = options,
            .options_bits = options_bits,
            .hits = hits,
        }, code);
    }

    /// Priority- and template-aware job submission. Returns `false` if the queue
    /// is full, a worker holds the queue lock, or allocation fails. It never
    /// waits: the caller submits again on a later lookup.
    pub fn submitEx(self: *Self, spec: JobSpec, code: []const u8) bool {
        if (self.in_flight.load(.acquire) >= self.queue_cap) return false;
        if (!self.lock.tryLock()) {
            _ = self.contended.fetchAdd(1, .monotonic);
            return false;
        }
        if (self.pending.items.len >= self.queue_cap) {
            self.lock.unlock();
            return false;
        }
        // Pre-reserve completion and pending capacity before duping bytecode so
        // contended or full submissions never allocate/free `code_copy`, and so
        // the worker's `pushResult` is infallible (never stranding `queued = true`).
        self.completed.ensureUnusedCapacity(self.allocator, self.reserved_completed + 1) catch {
            self.lock.unlock();
            _ = self.submit_failures.fetchAdd(1, .monotonic);
            return false;
        };
        self.pending.ensureUnusedCapacity(self.allocator, 1) catch {
            self.lock.unlock();
            _ = self.submit_failures.fetchAdd(1, .monotonic);
            return false;
        };
        const code_copy = self.allocator.dupe(u8, code) catch {
            self.lock.unlock();
            _ = self.submit_failures.fetchAdd(1, .monotonic);
            return false;
        };
        self.pending.appendAssumeCapacity(.{
            .hash = spec.hash,
            .tag = spec.tag,
            .hot_tag = spec.hot_tag,
            .options = spec.options,
            .options_bits = spec.options_bits,
            .hits = spec.hits,
            .work_per_hit = spec.work_per_hit,
            .priority = spec.priority,
            .is_template = spec.is_template,
            .family_idx = spec.family_idx,
            .param_mask = spec.param_mask,
            .record_ticks = spec.record_ticks,
            .record_compile_timing = spec.record_compile_timing,
            .code_copy = code_copy,
        });
        self.reserved_completed += 1;
        invariant.assert(
            self.completed.capacity - self.completed.items.len >= self.reserved_completed,
            "AsyncCompiler submitEx: completed cap below reserved",
        );
        _ = self.in_flight.fetchAdd(1, .release);
        self.lock.unlock();
        _ = self.work_seq.fetchAdd(1, .release);
        io().futexWake(u32, &self.work_seq.raw, 1);
        return true;
    }

    /// Moves all finished results into `out` and resets the `completed_ready` flag.
    /// Waits for the queue lock: call it only after `waitIdle`, when no worker
    /// can hold the lock for longer than one empty poll.
    pub fn drain(self: *Self, out_alloc: std.mem.Allocator, out: *std.ArrayList(Result)) !void {
        acquire(&self.lock);
        defer self.lock.unlock();
        try self.moveCompleted(out_alloc, out);
    }

    /// `drain` for the execution thread. Returns `false` and moves nothing when
    /// a worker holds the queue lock; `hasCompleted` stays true, so the next
    /// lookup tries again.
    pub fn tryDrain(self: *Self, out_alloc: std.mem.Allocator, out: *std.ArrayList(Result)) !bool {
        if (!self.lock.tryLock()) {
            _ = self.contended.fetchAdd(1, .monotonic);
            return false;
        }
        defer self.lock.unlock();
        try self.moveCompleted(out_alloc, out);
        return true;
    }

    /// The caller holds `lock`. On OOM `completed` keeps every result.
    fn moveCompleted(self: *Self, out_alloc: std.mem.Allocator, out: *std.ArrayList(Result)) !void {
        const n = self.completed.items.len;
        if (n == 0) {
            self.completed_ready.store(false, .release);
            return;
        }
        try out.ensureUnusedCapacity(out_alloc, n);
        out.appendSliceAssumeCapacity(self.completed.items);
        self.completed.clearRetainingCapacity();
        self.completed_ready.store(false, .release);
    }

    /// Blocks until every submitted job has finished compiling (for deterministic tests).
    pub fn waitIdle(self: *Self) void {
        while (true) {
            const left = self.in_flight.load(.acquire);
            if (left == 0) return;
            io().futexWaitUncancelable(u32, &self.in_flight.raw, left);
        }
    }

    fn popJob(self: *Self) ?Job {
        acquire(&self.lock);
        defer self.lock.unlock();
        const items = self.pending.items;
        if (items.len == 0) return null;
        invariant.assert(self.reserved_completed >= items.len, "AsyncCompiler popJob: reserved below pending");
        var best_idx: usize = 0;
        var best_prio: u64 = items[0].priority;
        for (items[1..], 1..) |job, idx| {
            if (job.priority > best_prio) {
                best_prio = job.priority;
                best_idx = idx;
            }
        }
        return self.pending.swapRemove(best_idx);
    }

    fn pushResult(self: *Self, result: Result) void {
        acquire(&self.lock);
        self.reserved_completed -= 1;
        self.completed.appendAssumeCapacity(result);
        self.completed_ready.store(true, .release);
        self.lock.unlock();
    }

    /// Lets the execution thread run first when the pool shares its cores.
    /// Returns false when the kernel refused the change.
    fn lowerPriority() bool {
        if (comptime builtin.target.os.tag != .linux) return true;
        const linux = std.os.linux;
        const process: usize = 0;
        const caller: usize = 0;
        // The raw system call reports `20 - nice`, so a result is never negative.
        const current = linux.syscall2(.getpriority, process, caller);
        if (linux.errno(current) != .SUCCESS) return false;
        if (current <= 20 - worker_nice) return true;
        const nice: usize = @intCast(worker_nice);
        return linux.errno(linux.syscall3(.setpriority, process, caller, nice)) == .SUCCESS;
    }

    fn workerLoop(self: *Self) void {
        if (!lowerPriority()) _ = self.priority_failures.fetchAdd(1, .monotonic);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        while (true) {
            if (self.stopping.load(.acquire)) return;
            const seq = self.work_seq.load(.acquire);
            if (self.popJob()) |job| {
                var failed = false;
                const t0: u64 = if (job.record_compile_timing) audit.nowNs() else 0;
                const tick0: u64 = if (job.record_ticks) readTicks() else 0;
                const native = (if (job.is_template)
                    compiler.assembleTemplateNativeBytes(
                        self.allocator,
                        scratch.allocator(),
                        job.code_copy,
                        job.options,
                        &job.param_mask,
                        true,
                    )
                else
                    compiler.assembleNativeBytes(
                        self.allocator,
                        scratch.allocator(),
                        job.code_copy,
                        job.options,
                    )) catch blk: {
                    failed = true;
                    _ = self.compile_failures.fetchAdd(1, .monotonic);
                    break :blk null;
                };
                const compile_ticks: u64 = if (job.record_ticks and native != null and !failed) readTicks() -| tick0 else 0;
                const compile_ns: u64 = if (job.record_compile_timing and native != null and !failed) audit.nowNs() -| t0 else 0;
                _ = scratch.reset(.{ .retain_with_limit = scratch_retain_limit });
                self.pushResult(.{
                    .hash = job.hash,
                    .tag = job.tag,
                    .hot_tag = job.hot_tag,
                    .options = job.options,
                    .options_bits = job.options_bits,
                    .hits = job.hits,
                    .work_per_hit = job.work_per_hit,
                    .is_template = job.is_template,
                    .family_idx = job.family_idx,
                    .param_mask = job.param_mask,
                    .compile_ticks = compile_ticks,
                    .compile_ns = compile_ns,
                    .code_copy = job.code_copy,
                    .native = native,
                    .failed = failed,
                });
                if (self.in_flight.fetchSub(1, .acq_rel) == 1) {
                    io().futexWake(u32, &self.in_flight.raw, std.math.maxInt(u32));
                }
                continue;
            }
            if (self.stopping.load(.acquire)) return;
            io().futexWaitUncancelable(u32, &self.work_seq.raw, seq);
        }
    }
};

test "AsyncCompiler compiles contracts off-thread without leaks or races" {
    if (!compiler.native_supported or builtin.single_threaded) return;
    const allocator = std.testing.allocator;
    const pool = try AsyncCompiler.init(allocator, 2, 32);
    defer pool.deinit();

    // Simple valid bytecode: PUSH1 7 PUSH1 3 ADD PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
    const code = [_]u8{ 0x60, 0x07, 0x60, 0x03, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const opts = Options{};
    const opts_bits = opts.bits();

    for (0..12) |i| {
        var hash: [32]u8 = @splat(0);
        hash[0] = @intCast(i + 1);
        // `submit` is intentionally non-blocking (`tryLock`) so the execution thread
        // never stalls behind a worker popping or pushing results; retry briefly when
        // a worker holds the queue lock rather than failing on lock contention.
        var submitted = false;
        for (0..1_000_000) |_| {
            if (pool.submit(hash, i + 1, i + 1, opts, opts_bits, 4, &code)) {
                submitted = true;
                break;
            }
            try std.testing.expectEqual(@as(u64, 0), pool.submit_failures.load(.monotonic));
            std.atomic.spinLoopHint();
        }
        try std.testing.expect(submitted);
    }
    pool.waitIdle();
    try std.testing.expect(pool.hasCompleted());

    var results: std.ArrayList(Result) = .empty;
    defer {
        for (results.items) |*r| r.deinit(allocator);
        results.deinit(allocator);
    }
    try pool.drain(allocator, &results);
    try std.testing.expectEqual(@as(usize, 12), results.items.len);
    try std.testing.expect(!pool.hasCompleted());
    for (results.items) |*r| {
        try std.testing.expect(!r.failed);
        try std.testing.expect(r.native != null);
        try std.testing.expect(r.native.?.code.len > 0);
    }
}

test "AsyncCompiler never makes the execution thread wait for the queue lock" {
    if (!compiler.native_supported or builtin.single_threaded) return;
    const allocator = std.testing.allocator;
    const pool = try AsyncCompiler.init(allocator, 1, 8);
    defer pool.deinit();
    const code = [_]u8{ 0x60, 0x07, 0x60, 0x03, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const opts = Options{};
    var results: std.ArrayList(Result) = .empty;
    defer {
        for (results.items) |*r| r.deinit(allocator);
        results.deinit(allocator);
    }

    // One finished job waits in the completion queue.
    try std.testing.expect(pool.submit(@splat(1), 1, 1, opts, opts.bits(), 4, &code));
    pool.waitIdle();
    try std.testing.expect(pool.hasCompleted());

    // The test holds the lock the way a preempted worker would. Both calls
    // must return at once without allocating: if either waited, this test
    // would never finish.
    AsyncCompiler.acquire(&pool.lock);
    try std.testing.expect(!pool.submit(@splat(2), 2, 2, opts, opts.bits(), 4, &code));
    try std.testing.expect(!try pool.tryDrain(allocator, &results));
    pool.lock.unlock();
    try std.testing.expectEqual(@as(usize, 0), results.items.len);
    try std.testing.expect(pool.hasCompleted());
    try std.testing.expectEqual(@as(u64, 2), pool.contended.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.submit_failures.load(.monotonic));

    // With the lock free again the same calls succeed and nothing was lost.
    try std.testing.expect(pool.submit(@splat(2), 2, 2, opts, opts.bits(), 4, &code));
    pool.waitIdle();
    try std.testing.expect(try pool.tryDrain(allocator, &results));
    try std.testing.expectEqual(@as(usize, 2), results.items.len);
    try std.testing.expect(!pool.hasCompleted());
    for (results.items) |*r| try std.testing.expect(r.native != null);
    try std.testing.expectEqual(@as(u32, 0), pool.priority_failures.load(.monotonic));
}

test "AsyncCompiler handles OOM on submit and deinit with undrained results without leaking" {
    if (!compiler.native_supported or builtin.single_threaded) return;
    const allocator = std.testing.allocator;
    const code = [_]u8{ 0x60, 0x07, 0x60, 0x03, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const opts = Options{};
    const opts_bits = opts.bits();

    // 1. Deinit while completed results are still undrained must free every buffer cleanly.
    {
        const pool = try AsyncCompiler.init(allocator, 2, 16);
        defer pool.deinit();
        for (0..6) |i| {
            var hash: [32]u8 = @splat(0);
            hash[0] = @intCast(i + 1);
            var submitted = false;
            for (0..1_000_000) |_| {
                if (pool.submit(hash, i + 1, i + 1, opts, opts_bits, 4, &code)) {
                    submitted = true;
                    break;
                }
                try std.testing.expectEqual(@as(u64, 0), pool.submit_failures.load(.monotonic));
                std.atomic.spinLoopHint();
            }
            try std.testing.expect(submitted);
        }
        pool.waitIdle();
        try std.testing.expect(pool.hasCompleted());
        // Intentionally do NOT drain — pool.deinit() must reclaim all results & code copies.
    }

    // 2. Contended submit performs zero allocations (fails tryLock before duping bytecode).
    {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = std.math.maxInt(usize) });
        const pool = try AsyncCompiler.init(failing.allocator(), 1, 8);
        defer pool.deinit();
        const allocs_before = failing.alloc_index;
        AsyncCompiler.acquire(&pool.lock);
        const hash: [32]u8 = @splat(0xCC);
        try std.testing.expect(!pool.submit(hash, 1, 1, opts, opts_bits, 1, &code));
        pool.lock.unlock();
        try std.testing.expectEqual(allocs_before, failing.alloc_index);
        try std.testing.expectEqual(@as(u64, 1), pool.contended.load(.acquire));
        try std.testing.expectEqual(@as(u64, 0), pool.submit_failures.load(.acquire));
    }

    // 2. OOM during submit must return false, increment submit_failures, and leak zero bytes.
    {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = std.math.maxInt(usize) });
        const pool = try AsyncCompiler.init(failing.allocator(), 1, 8);
        defer pool.deinit();
        // Force immediate OOM on the very next allocation (`dupe` or `ensureUnusedCapacity`).
        // Retry if the freshly-spawned worker briefly holds `pool.lock` in `popJob()`.
        failing.fail_index = failing.alloc_index;
        const hash: [32]u8 = @splat(0xEE);
        for (0..1_000_000) |_| {
            try std.testing.expect(!pool.submit(hash, 1, 1, opts, opts_bits, 1, &code));
            if (pool.submit_failures.load(.acquire) >= 1) break;
            std.atomic.spinLoopHint();
        }
        const fails_after_oom = pool.submit_failures.load(.acquire);
        try std.testing.expect(fails_after_oom >= 1);
        // Restore allocation and verify the pool remains healthy and drains cleanly.
        failing.fail_index = std.math.maxInt(usize);
        var submitted = false;
        for (0..1_000_000) |_| {
            if (pool.submit(hash, 2, 2, opts, opts_bits, 1, &code)) {
                submitted = true;
                break;
            }
            try std.testing.expectEqual(fails_after_oom, pool.submit_failures.load(.acquire));
            std.atomic.spinLoopHint();
        }
        try std.testing.expect(submitted);
        pool.waitIdle();
        var results: std.ArrayList(Result) = .empty;
        defer {
            for (results.items) |*r| r.deinit(failing.allocator());
            results.deinit(allocator);
        }
        try pool.drain(allocator, &results);
        try std.testing.expectEqual(@as(usize, 1), results.items.len);
        try std.testing.expect(!results.items[0].failed);
    }
}
