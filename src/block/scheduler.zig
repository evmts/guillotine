//! Lock-free Block-STM scheduler after Gelashvili et al. 2022 (algorithms 4, 5).
//! An atomic cursor hands out executions in index order. A bit set holds the
//! rows awaiting validation: a publication queues itself and every higher row
//! that read one of its keys, found through the reader index of `MVMemory`.
//! The block is done when the cursor passed the end, no row awaits validation
//! and no task is in flight: every transaction was then validated after every
//! lower publication that could change what it read.
const std = @import("std");
const invariant = @import("../internal/invariant.zig");
const Database = @import("../storage/database.zig").Database;
const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
const MVMemory = @import("mv_memory.zig").MVMemory;
const call = @import("../frame/call_result.zig");
const Atomic = std.atomic.Value;

pub const Receipt = struct {
    success: bool = false,
    gas_used: u64 = 0,
    logs: []const call.Log = &.{},

    /// Copy logs before resetting a worker VM. Use the executor allocator.
    pub fn withLogs(allocator: std.mem.Allocator, success: bool, gas_used: u64, logs: []const call.Log) !Receipt {
        return .{ .success = success, .gas_used = gas_used, .logs = try call.cloneLogs(allocator, logs) };
    }

    pub fn deinit(self: *Receipt, allocator: std.mem.Allocator) void {
        call.freeLogs(allocator, self.logs);
        self.logs = &.{};
    }
};

pub const Stats = struct {
    executions: u64 = 0,
    reexecutions: u64 = 0,
    validations: u64 = 0,
    /// Wall time of speculative execution and validation on the workers.
    speculate_ns: u64 = 0,
    /// Wall time of the serial installation into the base database.
    install_ns: u64 = 0,
    /// Worker CPU time by activity, summed over every worker.
    work: Work = .{},
};

/// Where the workers of one block spent their time, in nanoseconds.
pub const Work = struct {
    /// Incarnations that ran to the end and were published.
    execute_ns: u64 = 0,
    /// Incarnations stopped early by an estimate, an alarm or a dependency.
    aborted_ns: u64 = 0,
    publish_ns: u64 = 0,
    validate_ns: u64 = 0,
    /// Polling for a task and parked in the kernel.
    idle_ns: u64 = 0,
    /// From the dispatch of the block to the first poll of each worker.
    wake_ns: u64 = 0,
    /// From the completion of the block to the return of the dispatcher.
    join_ns: u64 = 0,
    aborted: u64 = 0,
    parks: u64 = 0,

    pub fn add(self: *Work, other: Work) void {
        self.execute_ns += other.execute_ns;
        self.aborted_ns += other.aborted_ns;
        self.publish_ns += other.publish_ns;
        self.validate_ns += other.validate_ns;
        self.idle_ns += other.idle_ns;
        self.wake_ns += other.wake_ns;
        self.join_ns += other.join_ns;
        self.aborted += other.aborted;
        self.parks += other.parks;
    }
};

fn acquire(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

const Status = enum(u8) { ready, executing, executed, aborting };

pub const Row = struct {
    /// Guards `status`, `incarnation` and the list of rows waiting on this one.
    lock: std.atomic.Mutex = .unlocked,
    status: Atomic(Status) = .init(.ready),
    incarnation: u32 = 0,
    dependents: ?u32 = null,
    /// Link in the list of the row this one waits on, under that row's lock.
    next_waiter: ?u32 = null,
    /// Guards `db`, `result` and `failure` between publication and validation.
    guard: std.atomic.Mutex = .unlocked,
    published: bool = false,
    /// Host error of the last incarnation. It is the block's error when the
    /// incarnation validates, because serial execution then fails the same way.
    failure: ?anyerror = null,
    result: Receipt = .{},
    db: SpeculativeDb,
};

/// Tables that keep their capacity from one block to the next.
pub const Retained = struct {
    allocator: std.mem.Allocator,
    memory: MVMemory,
    rows: std.ArrayList(Row) = .empty,
    scratch: std.ArrayList(SpeculativeDb) = .empty,
    /// Bit sets of rows awaiting validation and of alarmed rows, then one row
    /// mask per worker.
    bits: std.ArrayList(u64) = .empty,

    pub fn init(allocator: std.mem.Allocator) Retained {
        return .{ .allocator = allocator, .memory = .init(allocator) };
    }

    pub fn deinit(self: *Retained) void {
        for (self.rows.items) |*row| {
            row.result.deinit(self.allocator);
            row.db.deinit();
        }
        self.rows.deinit(self.allocator);
        for (self.scratch.items) |*db| db.deinit();
        self.scratch.deinit(self.allocator);
        self.bits.deinit(self.allocator);
        self.memory.deinit();
    }

    /// Prepare `count` rows and one scratch database per worker for a new block.
    pub fn begin(self: *Retained, base: *const Database, coinbase: [20]u8, count: usize, workers: usize) !void {
        try self.memory.reset(count);
        try self.bits.resize(self.allocator, self.memory.stride * (workers + 2));
        @memset(self.bits.items, 0);
        try self.rows.ensureTotalCapacity(self.allocator, count);
        while (self.rows.items.len < count) {
            const db = SpeculativeDb.start(self.allocator, &self.memory, base, 0, coinbase);
            self.rows.appendAssumeCapacity(.{ .db = db });
        }
        try self.scratch.ensureTotalCapacity(self.allocator, workers);
        while (self.scratch.items.len < workers) {
            self.scratch.appendAssumeCapacity(SpeculativeDb.start(self.allocator, &self.memory, base, 0, coinbase));
        }
        for (self.rows.items[0..count]) |*row| {
            row.result.deinit(self.allocator);
            const db = row.db;
            row.* = .{ .db = db };
        }
        invariant.assert(self.rows.items.len >= count and self.scratch.items.len >= workers, "Retained.begin: short");
    }
};

pub fn Scheduler(comptime Context: type) type {
    return struct {
        const Self = @This();
        const Task = struct { index: u32, incarnation: u32, kind: enum { execute, validate } };
        /// Fruitless polls between two clock readings of an idle worker.
        const polls_per_clock = 16;

        allocator: std.mem.Allocator,
        io: std.Io,
        base: *Database,
        memory: *MVMemory,
        coinbase: [20]u8,
        rows: []Row,
        scratch: []SpeculativeDb,
        ctx: Context,
        bal: ?[]const @import("bal_schedule.zig").Transaction = null,
        /// Rows awaiting validation. A set bit is a pending validation task.
        dirty: []Atomic(u64),
        /// Rows whose read set a lower publication may have replaced. An
        /// executing row polls its bit and stops early.
        alarms: []Atomic(u64),
        /// One row mask per worker for the readers a publication affects.
        masks: []u64,
        execution_idx: Atomic(u32) align(std.atomic.cache_line) = .init(0),
        decreases: Atomic(u32) align(std.atomic.cache_line) = .init(0),
        active: Atomic(u32) align(std.atomic.cache_line) = .init(0),
        done: Atomic(bool) align(std.atomic.cache_line) = .init(false),
        epoch: Atomic(u32) align(std.atomic.cache_line) = .init(0),
        sleepers: Atomic(u32) align(std.atomic.cache_line) = .init(0),
        executions: Atomic(u64) align(std.atomic.cache_line) = .init(0),
        validations: Atomic(u64) align(std.atomic.cache_line) = .init(0),
        failure_lock: std.atomic.Mutex = .unlocked,
        failure: ?anyerror = null,
        failure_tx: ?u32 = null,
        /// Guarded by `failure_lock`. Each worker adds its own totals once.
        work_total: Work = .{},
        /// Clock reading just before the workers were dispatched.
        dispatched: u64 = 0,
        /// Clock reading when the block was found complete.
        finished: Atomic(u64) = .init(0),
        /// How long a worker without a task polls before it parks in the kernel.
        spin_ns: u64 = 0,

        fn recordFailure(self: *Self, err: anyerror, tx_idx: ?u32) void {
            acquire(&self.failure_lock);
            if (self.failure == null) {
                self.failure = err;
                self.failure_tx = tx_idx;
            }
            self.failure_lock.unlock();
        }

        pub fn entry(context: *anyopaque, worker_index: usize) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.work(worker_index) catch |err| {
                self.recordFailure(err, null);
                self.finish();
            };
        }

        fn total(self: *const Self) u32 {
            return @intCast(self.rows.len);
        }

        fn finish(self: *Self) void {
            self.finished.store(self.clock(), .monotonic);
            self.done.store(true, .seq_cst);
            _ = self.epoch.fetchAdd(1, .seq_cst);
            self.io.futexWake(u32, &self.epoch.raw, std.math.maxInt(u32));
        }

        /// Park every row whose context names a lower row it expects to read
        /// from, for example the previous transaction of the same sender. The
        /// row first executes once that row has published. A wrong hint costs
        /// time, never correctness. Call before the workers start.
        pub fn seed(self: *Self) void {
            if (self.bal != null) return;
            const Hinted = if (@typeInfo(Context) == .pointer) std.meta.Child(Context) else Context;
            if (comptime !@hasDecl(Hinted, "hint")) return;
            for (self.rows, 0..) |*row, index| {
                const blocking = self.ctx.hint(@intCast(index)) orelse continue;
                if (blocking >= index) continue;
                const writer = &self.rows[blocking];
                row.status.store(.aborting, .seq_cst);
                row.next_waiter = writer.dependents;
                writer.dependents = @intCast(index);
            }
        }

        fn work(self: *Self, worker_index: usize) !void {
            const db = &self.scratch[worker_index];
            const stride = self.dirty.len;
            const mask = self.masks[worker_index * stride ..][0..stride];
            db.reset(self.memory, self.base, 0, self.coinbase);
            var worker = try self.ctx.initWorker(self.allocator, db, worker_index);
            defer worker.deinit();
            var executions: u64 = 0;
            defer _ = self.executions.fetchAdd(executions, .monotonic);
            var validations: u64 = 0;
            defer _ = self.validations.fetchAdd(validations, .monotonic);
            var spent: Work = .{};
            defer {
                acquire(&self.failure_lock);
                self.work_total.add(spent);
                self.failure_lock.unlock();
            }
            var mark = self.clock();
            spent.wake_ns = mark -| self.dispatched;
            var task: ?Task = null;
            var idle: u32 = 0;
            var since: u64 = 0;
            while (!self.done.load(.seq_cst)) {
                const current = task orelse self.nextTask() orelse {
                    self.rest(&idle, &since, &spent);
                    continue;
                };
                idle = 0;
                since = 0;
                self.lap(&mark, &spent.idle_ns);
                task = switch (current.kind) {
                    .execute => try self.execute(db, mask, &worker, current, &executions, &mark, &spent),
                    .validate => validated: {
                        validations += 1;
                        const next = try self.validate(current);
                        self.lap(&mark, &spent.validate_ns);
                        break :validated next;
                    },
                };
            }
            self.lap(&mark, &spent.idle_ns);
        }

        fn clock(self: *const Self) u64 {
            return @intCast(@max(std.Io.Timestamp.now(self.io, .awake).nanoseconds, 0));
        }

        /// Charge the time since `mark` to `bucket` and restart the interval.
        fn lap(self: *const Self, mark: *u64, bucket: *u64) void {
            const now = self.clock();
            bucket.* += now -| mark.*;
            mark.* = now;
        }

        /// Poll while tasks may still appear, then park until a cursor moves back.
        /// `since` is the clock reading of the first fruitless poll, zero when unset.
        fn rest(self: *Self, idle: *u32, since: *u64, spent: *Work) void {
            idle.* +%= 1;
            if (idle.* % polls_per_clock != 0) return std.atomic.spinLoopHint();
            const now = self.clock();
            if (since.* == 0) since.* = now;
            if (now -| since.* < self.spin_ns) return;
            since.* = 0;
            spent.parks += 1;
            const epoch = self.epoch.load(.seq_cst);
            _ = self.sleepers.fetchAdd(1, .seq_cst);
            defer _ = self.sleepers.fetchSub(1, .seq_cst);
            // The last poll may have skipped the completion check, or lost it to
            // a claim another worker had in flight. That worker may park next,
            // so the last worker to park must be the one that ends the block.
            self.checkDone();
            if (self.done.load(.seq_cst)) return;
            if (self.execution_idx.load(.seq_cst) < self.total() or self.lowestDirty() != null) return;
            self.io.futexWaitUncancelable(u32, &self.epoch.raw, epoch);
        }

        fn notify(self: *Self) void {
            if (self.sleepers.load(.seq_cst) == 0) return;
            _ = self.epoch.fetchAdd(1, .seq_cst);
            self.io.futexWake(u32, &self.epoch.raw, std.math.maxInt(u32));
        }

        fn lowerExecution(self: *Self, index: u32) void {
            _ = self.execution_idx.fetchMin(index, .seq_cst);
            _ = self.decreases.fetchAdd(1, .seq_cst);
            self.notify();
        }

        fn lowestDirty(self: *const Self) ?u32 {
            for (self.dirty, 0..) |*word, index| {
                const bits = word.load(.seq_cst);
                if (bits != 0) return @intCast(index * 64 + @ctz(bits));
            }
            return null;
        }

        /// Queue the validation of `index` and of every row above it in `mask`.
        fn markDirty(self: *Self, index: u32, mask: []const u64) void {
            const first = index / 64;
            const own = @as(u64, 1) << @intCast(index % 64);
            for (self.dirty[first..], self.alarms[first..], mask[first..], first..) |*word, *alarm, readers, at| {
                // Rows below `index` never read what it publishes.
                const above = if (at == first) readers & ~(own | (own - 1)) else readers;
                if (above != 0) _ = alarm.fetchOr(above, .seq_cst);
                const bits = if (at == first) above | own else above;
                if (bits != 0) _ = word.fetchOr(bits, .seq_cst);
            }
            _ = self.decreases.fetchAdd(1, .seq_cst);
            self.notify();
        }

        fn checkDone(self: *Self) void {
            const observed = self.decreases.load(.seq_cst);
            if (self.execution_idx.load(.seq_cst) < self.total() or self.lowestDirty() != null) return;
            if (self.active.load(.seq_cst) != 0) return;
            if (observed == self.decreases.load(.seq_cst)) self.finish();
        }

        /// Validation of the lowest dirty row comes before any execution above it.
        fn nextTask(self: *Self) ?Task {
            const count = self.total();
            const next = self.execution_idx.load(.seq_cst);
            if (self.lowestDirty()) |index| {
                if (index < next or next >= count) return self.claim(index);
            }
            if (next >= count) return self.drained();
            _ = self.active.fetchAdd(1, .seq_cst);
            return self.incarnate(self.execution_idx.fetchAdd(1, .seq_cst));
        }

        /// Take the validation task of a dirty row. A row that is not executed
        /// drops the task: it queues a new one when it publishes.
        fn claim(self: *Self, index: u32) ?Task {
            invariant.assert(index < self.total(), "Scheduler.claim: tx index out of range");
            _ = self.active.fetchAdd(1, .seq_cst);
            const bit = @as(u64, 1) << @intCast(index % 64);
            if (self.dirty[index / 64].fetchAnd(~bit, .seq_cst) & bit != 0) {
                const row = &self.rows[index];
                acquire(&row.lock);
                defer row.lock.unlock();
                if (row.status.load(.seq_cst) == .executed) {
                    return .{ .index = index, .incarnation = row.incarnation, .kind = .validate };
                }
            }
            _ = self.active.fetchSub(1, .seq_cst);
            return null;
        }

        fn drained(self: *Self) ?Task {
            self.checkDone();
            return null;
        }

        /// Claim a ready row. The caller already counts as an active task.
        fn incarnate(self: *Self, index: u32) ?Task {
            if (index < self.total()) {
                const row = &self.rows[index];
                acquire(&row.lock);
                defer row.lock.unlock();
                if (row.status.load(.seq_cst) == .ready) {
                    row.status.store(.executing, .seq_cst);
                    return .{ .index = index, .incarnation = row.incarnation, .kind = .execute };
                }
            }
            _ = self.active.fetchSub(1, .seq_cst);
            return null;
        }

        fn ready(row: *Row) void {
            acquire(&row.lock);
            defer row.lock.unlock();
            row.status.store(.ready, .seq_cst);
            row.incarnation +|= 1;
        }

        /// Park `index` until `blocking` publishes. False when it already did.
        fn wait(self: *Self, index: u32, blocking: u32) !bool {
            if (blocking >= index) return error.InvalidDependency;
            invariant.assert(index < self.total(), "Scheduler.wait: tx index out of range");
            const writer = &self.rows[blocking];
            acquire(&writer.lock);
            defer writer.lock.unlock();
            if (writer.status.load(.seq_cst) == .executed) return false;
            const row = &self.rows[index];
            acquire(&row.lock);
            row.status.store(.aborting, .seq_cst);
            row.lock.unlock();
            row.next_waiter = writer.dependents;
            writer.dependents = index;
            _ = self.active.fetchSub(1, .seq_cst);
            return true;
        }

        fn execute(
            self: *Self,
            db: *SpeculativeDb,
            mask: []u64,
            worker: anytype,
            task: Task,
            executions: *u64,
            mark: *u64,
            spent: *Work,
        ) !?Task {
            if (self.bal) |declared| {
                for (declared[0..task.index], 0..) |previous, index| {
                    if (!@import("bal_schedule.zig").conflict(previous, declared[task.index])) continue;
                    if (try self.wait(task.index, @intCast(index))) return null;
                }
            }
            while (true) {
                executions.* += 1;
                // Publications from here on raise the alarm; earlier ones are visible.
                const alarm = &self.alarms[task.index / 64];
                _ = alarm.fetchAnd(~(@as(u64, 1) << @intCast(task.index % 64)), .seq_cst);
                db.reset(self.memory, self.base, task.index, self.coinbase);
                db.alarm = alarm;
                if (self.bal) |declared| db.bal = declared[task.index];
                var failure: ?anyerror = null;
                var result: Receipt = .{};
                if (self.ctx.execute(worker, db, task.index)) |receipt| {
                    result = receipt;
                    failure = db.failure;
                } else |err| failure = db.failure orelse err;
                if (failure) |err| {
                    result.deinit(self.allocator);
                    switch (err) {
                        error.BalViolation, error.OutOfMemory, error.AllocationError => {
                            self.recordFailure(err, task.index);
                            return err;
                        },
                        error.Dependency => {
                            const blocking = db.dependency orelse return error.InvalidDependency;
                            spent.aborted += 1;
                            self.lap(mark, &spent.aborted_ns);
                            if (try self.wait(task.index, blocking)) return null;
                            continue;
                        },
                        error.Stale => {
                            spent.aborted += 1;
                            self.lap(mark, &spent.aborted_ns);
                            continue;
                        },
                        // An inconsistent speculative view can take a path serial
                        // execution never visits. Validation decides which it was.
                        else => db.abandon(),
                    }
                }
                db.alarm = null;
                self.lap(mark, &spent.execute_ns);
                const next = try self.publish(db, mask, task, result, failure);
                self.lap(mark, &spent.publish_ns);
                return next;
            }
        }

        fn publish(
            self: *Self,
            db: *SpeculativeDb,
            mask: []u64,
            task: Task,
            result: Receipt,
            failure: ?anyerror,
        ) !?Task {
            invariant.assert(task.index < self.total(), "Scheduler.publish: tx index out of range");
            const row = &self.rows[task.index];
            @memset(mask, 0);
            {
                var receipt = result;
                errdefer receipt.deinit(self.allocator);
                acquire(&row.guard);
                defer row.guard.unlock();
                try db.publish(task.index, task.incarnation, if (row.published) &row.db else null, mask);
                std.mem.swap(SpeculativeDb, db, &row.db);
                row.result.deinit(self.allocator);
                row.result = receipt;
                row.failure = failure;
                row.published = true;
            }
            acquire(&row.lock);
            row.status.store(.executed, .seq_cst);
            var link = row.dependents;
            row.dependents = null;
            row.lock.unlock();
            var lowest: ?u32 = null;
            while (link) |index| {
                invariant.assert(index > task.index and index < self.total(), "Scheduler.publish: bad waiter index");
                const reader = &self.rows[index];
                link = reader.next_waiter;
                reader.next_waiter = null;
                ready(reader);
                lowest = @min(lowest orelse index, index);
            }
            if (lowest) |index| self.lowerExecution(index);
            // Validate this incarnation, and again every higher row that read an
            // estimate or a value this incarnation replaced.
            self.markDirty(task.index, mask);
            _ = self.active.fetchSub(1, .seq_cst);
            return null;
        }

        fn validate(self: *Self, task: Task) !?Task {
            invariant.assert(task.index < self.total(), "Scheduler.validate: tx index out of range");
            const row = &self.rows[task.index];
            if (!try invalidated(row, task)) {
                _ = self.active.fetchSub(1, .seq_cst);
                return null;
            }
            // Higher rows meet the estimates of this row and wait for it.
            ready(row);
            if (self.execution_idx.load(.seq_cst) > task.index) return self.incarnate(task.index);
            _ = self.active.fetchSub(1, .seq_cst);
            return null;
        }

        /// True when this task aborted the incarnation it was asked to validate.
        fn invalidated(row: *Row, task: Task) !bool {
            acquire(&row.guard);
            defer row.guard.unlock();
            if (try row.db.validate() != .invalid) return false;
            {
                acquire(&row.lock);
                defer row.lock.unlock();
                if (row.status.load(.seq_cst) != .executed or row.incarnation != task.incarnation) return false;
                row.status.store(.aborting, .seq_cst);
            }
            row.db.markEstimate();
            return true;
        }
    };
}

test "Work.add sums every activity bucket and counter" {
    var total: Work = .{ .execute_ns = 1, .aborted_ns = 2, .publish_ns = 3, .validate_ns = 4 };
    total.add(.{
        .execute_ns = 10,
        .aborted_ns = 20,
        .publish_ns = 30,
        .validate_ns = 40,
        .idle_ns = 50,
        .wake_ns = 60,
        .join_ns = 70,
        .aborted = 8,
        .parks = 9,
    });
    try std.testing.expectEqual(Work{
        .execute_ns = 11,
        .aborted_ns = 22,
        .publish_ns = 33,
        .validate_ns = 44,
        .idle_ns = 50,
        .wake_ns = 60,
        .join_ns = 70,
        .aborted = 8,
        .parks = 9,
    }, total);
}

test "Receipt.withLogs deep copies topics and data without aliasing" {
    const allocator = std.testing.allocator;
    var topics = [_]u256{ 0x11, 0x22 };
    var data = [_]u8{ 0xaa, 0xbb, 0xcc };
    const src_logs = [_]call.Log{.{
        .address = .{ .bytes = @splat(0x55) },
        .topics = &topics,
        .data = &data,
    }};
    var receipt = try Receipt.withLogs(allocator, true, 21_500, &src_logs);
    defer receipt.deinit(allocator);

    topics[0] = 0xff;
    data[0] = 0x00;
    try std.testing.expect(receipt.success);
    try std.testing.expectEqual(@as(u64, 21_500), receipt.gas_used);
    try std.testing.expectEqual(@as(usize, 1), receipt.logs.len);
    try std.testing.expectEqual(@as(u256, 0x11), receipt.logs[0].topics[0]);
    try std.testing.expectEqual(@as(u8, 0xaa), receipt.logs[0].data[0]);
}

test "Retained.begin reuses row and scratch capacity across growing and shrinking blocks" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var retained = Retained.init(allocator);
    defer retained.deinit();

    const cb: [20]u8 = @splat(0xc0);
    try retained.begin(&base, cb, 6, 3);
    try std.testing.expect(retained.rows.items.len >= 6);
    try std.testing.expect(retained.scratch.items.len >= 3);

    retained.rows.items[0].published = true;
    try retained.begin(&base, cb, 2, 2);
    try std.testing.expect(!retained.rows.items[0].published);
    try std.testing.expect(retained.rows.items.len >= 6);

    try retained.begin(&base, cb, 10, 4);
    try std.testing.expect(retained.rows.items.len >= 10);
    try std.testing.expect(retained.scratch.items.len >= 4);
}

test "Scheduler.rest ends a finished block instead of parking on it" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var retained = Retained.init(allocator);
    defer retained.deinit();
    try retained.begin(&base, @splat(0), 2, 1);

    const Ctx = struct {};
    const Plan = Scheduler(Ctx);
    var sched: Plan = .{
        .allocator = allocator,
        .io = std.testing.io,
        .base = &base,
        .memory = &retained.memory,
        .coinbase = @splat(0),
        .rows = retained.rows.items[0..2],
        .scratch = retained.scratch.items[0..1],
        .dirty = @ptrCast(retained.bits.items[0..retained.memory.stride]),
        .alarms = @ptrCast(retained.bits.items[retained.memory.stride..][0..retained.memory.stride]),
        .masks = retained.bits.items[2 * retained.memory.stride ..],
        .ctx = .{},
    };
    // Every row ran and validated, and no task is in flight, but the worker
    // that held the last task went to park without a completion check.
    sched.execution_idx.store(2, .seq_cst);

    // A second thread ends the block if the worker under test parks on it.
    const Rescue = struct {
        rescued: Atomic(bool) = .init(false),

        fn run(self: *@This(), plan: *Plan) void {
            for (0..200) |_| {
                if (plan.done.load(.seq_cst)) return;
                std.testing.io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
            self.rescued.store(true, .seq_cst);
            plan.finish();
        }
    };
    var rescue: Rescue = .{};
    const thread = try std.Thread.spawn(.{}, Rescue.run, .{ &rescue, &sched });

    // The next poll is the one that reads the clock, and the window is zero.
    var idle: u32 = Plan.polls_per_clock - 1;
    var since: u64 = 0;
    var spent: Work = .{};
    sched.rest(&idle, &since, &spent);
    thread.join();

    try std.testing.expect(sched.done.load(.seq_cst));
    try std.testing.expect(!rescue.rescued.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, 1), spent.parks);
}

test "Scheduler.seed parks hinted dependents and ignores out-of-range hints" {
    const allocator = std.testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    var retained = Retained.init(allocator);
    defer retained.deinit();
    try retained.begin(&base, @splat(0), 4, 1);

    const HintCtx = struct {
        pub fn hint(_: @This(), index: u32) ?u32 {
            return switch (index) {
                0 => 0,
                1 => 2,
                2 => 0,
                3 => 0,
                else => null,
            };
        }
    };
    var sched: Scheduler(HintCtx) = .{
        .allocator = allocator,
        .io = std.testing.io,
        .base = &base,
        .memory = &retained.memory,
        .coinbase = @splat(0),
        .rows = retained.rows.items[0..4],
        .scratch = retained.scratch.items[0..1],
        .dirty = @ptrCast(retained.bits.items[0..retained.memory.stride]),
        .alarms = @ptrCast(retained.bits.items[retained.memory.stride..][0..retained.memory.stride]),
        .masks = retained.bits.items[2 * retained.memory.stride ..],
        .ctx = .{},
    };
    sched.seed();

    try std.testing.expectEqual(Status.ready, sched.rows[0].status.load(.seq_cst));
    try std.testing.expectEqual(Status.ready, sched.rows[1].status.load(.seq_cst));
    try std.testing.expectEqual(Status.aborting, sched.rows[2].status.load(.seq_cst));
    try std.testing.expectEqual(Status.aborting, sched.rows[3].status.load(.seq_cst));
    try std.testing.expectEqual(@as(?u32, 3), sched.rows[0].dependents);
    try std.testing.expectEqual(@as(?u32, 2), sched.rows[3].next_waiter);
    try std.testing.expectEqual(@as(?u32, null), sched.rows[2].next_waiter);
}
