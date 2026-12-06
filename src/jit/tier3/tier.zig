//! Tier 3 scheduling for one `JitCache`: when LLVM compiles a contract and
//! on which thread.
//!
//! `sync` compiles on the calling thread, at the lookup that crosses the
//! threshold. `background` hands the bytecode to worker threads; the caller
//! keeps running Tier 2 code and collects finished programs with `take`, at
//! its next lookup. The cache then swaps the entry pointer of that contract.
//! No thread but the cache's owner ever touches a cache entry.
//!
//! Every worker owns one `Engine`. A code handle remembers its engine, and
//! `release` only queues the handle there, so no LLVM object is used by two
//! threads at once.

const std = @import("std");
const options_mod = @import("../options.zig");
const engine_mod = @import("engine.zig");

const Engine = engine_mod.Engine;
const log = std.log.scoped(.jit_tier3);

pub const Mode = enum(u8) { off, sync, background };

pub const Config = struct {
    mode: Mode = .off,
    /// Recent runs of a Tier 2 program before LLVM compiles it. The count
    /// is halved by every aging sweep of the cache (`decay_interval` lookups),
    /// so the threshold selects contracts that are hot now.
    threshold: u32 = 2048,
    /// When nonzero, the threshold grows by `code.len / bytes_per_hit`, so a
    /// large contract must be hotter before its longer compile pays off.
    bytes_per_hit: u32 = 0,
    /// Background worker threads (`background` mode).
    workers: u8 = 2,
    /// Jobs waiting for a worker; a full queue defers promotion.
    queue_capacity: u32 = 4096,
    /// LLVM is the only native tier: code compiles with it on admission.
    standalone: bool = false,
    engine: engine_mod.Config = .{ .preserve_stack = false },
};

/// Native code plus the engine that owns it.
pub const Handle = struct {
    code: engine_mod.Code,
    engine: *Engine,
};

pub const Key = struct { hash: [32]u8, options_bits: u64 };

const Job = struct {
    key: Key,
    options: options_mod.Options,
    code: []u8,
};

/// A finished background compilation. `handle` is null when the code was
/// ineligible or the compilation failed.
pub const Done = struct {
    key: Key,
    handle: ?Handle,
};

/// Cross-thread allocations: LLVM builds always link libc.
const shared = std.heap.c_allocator;

const Worker = struct {
    service: *Service,
    engine: *Engine,
    thread: ?std.Thread = null,
};

pub const Service = struct {
    config: Config,
    /// The engine of `sync` mode and of standalone compilation.
    local: ?*Engine = null,
    workers: []Worker = &.{},
    lock: std.c.pthread_mutex_t = .{},
    wake: std.c.pthread_cond_t = .{},
    /// Signalled whenever a worker posts a result.
    posted: std.c.pthread_cond_t = .{},
    jobs: std.ArrayList(Job) = .empty,
    done: std.ArrayList(Done) = .empty,
    /// Entries in `done`; isolated on its own cache line so hot-path polling
    /// by the owner never false-shares with worker mutations of `lock`/`jobs`.
    ready: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
    stopping: bool align(std.atomic.cache_line) = false,
    submitted: u64 = 0,
    finished: u64 = 0,

    /// Worker stacks are large: LLVM's code generator recurses over the CFG.
    const worker_stack = 256 * 1024 * 1024;

    pub fn create(config: Config) (engine_mod.Error || std.Thread.SpawnError)!*Service {
        const self = try shared.create(Service);
        errdefer shared.destroy(self);
        self.* = .{ .config = config };
        errdefer self.stop();
        if (config.mode == .sync or config.standalone) self.local = try Engine.create(shared, config.engine);
        if (config.mode != .background) return self;
        const count = @max(config.workers, 1);
        const workers = try shared.alloc(Worker, count);
        self.workers = workers[0..0];
        errdefer if (self.workers.len == 0) shared.free(workers);
        for (workers, 0..) |*worker, index| {
            worker.* = .{ .service = self, .engine = try Engine.create(shared, config.engine) };
            self.workers = workers[0 .. index + 1];
            worker.thread = try std.Thread.spawn(.{ .stack_size = worker_stack }, run, .{worker});
        }
        return self;
    }

    pub fn destroy(self: *Service) void {
        self.stop();
        shared.destroy(self);
    }

    fn stop(self: *Service) void {
        _ = std.c.pthread_mutex_lock(&self.lock);
        self.stopping = true;
        _ = std.c.pthread_cond_broadcast(&self.wake);
        _ = std.c.pthread_mutex_unlock(&self.lock);
        for (self.workers) |*worker| {
            if (worker.thread) |thread| thread.join();
        }
        for (self.jobs.items) |job| shared.free(job.code);
        self.jobs.deinit(shared);
        for (self.done.items) |item| {
            if (item.handle) |handle| self.release(handle);
        }
        self.done.deinit(shared);
        for (self.workers) |*worker| worker.engine.destroy();
        if (self.workers.len != 0) shared.free(self.workers.ptr[0..self.workers.len]);
        self.workers = &.{};
        if (self.local) |local| local.destroy();
        self.local = null;
    }

    fn run(worker: *Worker) void {
        const self = worker.service;
        while (true) {
            _ = std.c.pthread_mutex_lock(&self.lock);
            while (self.jobs.items.len == 0 and !self.stopping) {
                _ = std.c.pthread_cond_wait(&self.wake, &self.lock);
            }
            if (self.stopping) {
                _ = std.c.pthread_mutex_unlock(&self.lock);
                return;
            }
            const job = self.jobs.orderedRemove(0);
            _ = std.c.pthread_mutex_unlock(&self.lock);

            const code = worker.engine.compile(job.code, job.options) catch |err| failed: {
                log.warn("background Tier 3 compilation failed: {s}", .{@errorName(err)});
                break :failed null;
            };
            shared.free(job.code);
            const handle: ?Handle = if (code) |compiled| .{ .code = compiled, .engine = worker.engine } else null;
            self.post(.{ .key = job.key, .handle = handle });
        }
    }

    fn post(self: *Service, item: Done) void {
        _ = std.c.pthread_mutex_lock(&self.lock);
        defer _ = std.c.pthread_mutex_unlock(&self.lock);
        self.finished += 1;
        self.done.append(shared, item) catch {
            // Without memory for the result the code is dropped; the entry
            // stays on Tier 2.
            if (item.handle) |handle| self.release(handle);
            _ = std.c.pthread_cond_broadcast(&self.posted);
            return;
        };
        _ = self.ready.fetchAdd(1, .release);
        _ = std.c.pthread_cond_broadcast(&self.posted);
    }

    /// Queues `code` for a worker. Returns false when the queue is full.
    pub fn submit(self: *Service, key: Key, code: []const u8, options: options_mod.Options) error{OutOfMemory}!bool {
        const copy = try shared.dupe(u8, code);
        errdefer shared.free(copy);
        _ = std.c.pthread_mutex_lock(&self.lock);
        defer _ = std.c.pthread_mutex_unlock(&self.lock);
        if (self.jobs.items.len >= self.config.queue_capacity) {
            shared.free(copy);
            return false;
        }
        try self.jobs.append(shared, .{ .key = key, .options = options, .code = copy });
        self.submitted += 1;
        _ = std.c.pthread_cond_signal(&self.wake);
        return true;
    }

    /// The next finished background compilation, if any.
    pub fn take(self: *Service) ?Done {
        if (self.ready.load(.acquire) == 0) return null;
        _ = std.c.pthread_mutex_lock(&self.lock);
        defer _ = std.c.pthread_mutex_unlock(&self.lock);
        const item = self.done.pop() orelse return null;
        _ = self.ready.fetchSub(1, .release);
        return item;
    }

    /// Blocks until every submitted job has been posted to `done`.
    pub fn waitIdle(self: *Service) void {
        _ = std.c.pthread_mutex_lock(&self.lock);
        defer _ = std.c.pthread_mutex_unlock(&self.lock);
        while (self.submitted != self.finished) _ = std.c.pthread_cond_wait(&self.posted, &self.lock);
    }

    /// Compiles on the calling thread. Null means the code is ineligible.
    pub fn compileNow(self: *Service, code: []const u8, options: options_mod.Options) engine_mod.Error!?Handle {
        const local = self.local orelse return error.LlvmSetup;
        const compiled = (try local.compile(code, options)) orelse return null;
        return .{ .code = compiled, .engine = local };
    }

    /// Frees `handle`'s code: at once for the caller's own engine, at the
    /// worker's next compilation or shutdown otherwise.
    pub fn release(self: *Service, handle: Handle) void {
        handle.engine.release(handle.code) catch {
            log.warn("out of memory queueing Tier 3 code for release; it stays mapped", .{});
            return;
        };
        if (handle.engine == self.local) handle.engine.drain();
    }

    /// Sums the compile statistics of every engine. Racy while workers run;
    /// exact after `waitIdle`.
    pub fn stats(self: *const Service) engine_mod.Stats {
        var total: engine_mod.Stats = .{};
        if (self.local) |local| add(&total, local.stats);
        for (self.workers) |worker| add(&total, worker.engine.stats);
        return total;
    }

    fn add(total: *engine_mod.Stats, part: engine_mod.Stats) void {
        inline for (@typeInfo(engine_mod.Stats).@"struct".field_names) |name| {
            @field(total, name) += @field(part, name);
        }
    }
};
