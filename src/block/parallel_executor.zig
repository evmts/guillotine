//! Execution and validation tasks may finish out of order. A validated row joins
//! the final prefix once its validation began after every lower publication.
const std = @import("std");
const primitives = @import("voltaire");
const Database = @import("../storage/database.zig").Database;
const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
const MVMemory = @import("mv_memory.zig").MVMemory;
const Address = primitives.Address.Address;
const Authorization = primitives.Authorization.Authorization;
const Eips = @import("../eips_and_hardforks/eips.zig").Eips;
const AuthorizationProcessorFor = @import("../eips_and_hardforks/authorization_processor.zig").AuthorizationProcessorFor;
const call = @import("../frame/call_result.zig");
const Atomic = std.atomic.Value;

pub const ParallelExecutor = struct {
    pub const Receipt = struct {
        success: bool,
        gas_used: u64,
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
    pub const Stats = struct { executions: u64 = 0, reexecutions: u64 = 0 };

    /// `allocator` must support concurrent allocations. Each worker gets its own
    /// stable adapter address. The context may retain VM pools between blocks.
    /// On success, ownership of final receipt logs transfers to the caller.
    /// On error, the caller's output slots retain their original contents.
    pub fn run(
        allocator: std.mem.Allocator,
        io: std.Io,
        threads: usize,
        base: *Database,
        coinbase: [20]u8,
        results: []Receipt,
        ctx: anytype,
    ) !Stats {
        if (threads == 0) return error.InvalidThreadCount;
        if (results.len == 0) return .{};
        const count = std.math.cast(u32, results.len) orelse return error.TooManyTransactions;
        var memory = MVMemory.init(allocator);
        defer memory.deinit();
        const rows = try allocator.alloc(Row, count);
        defer allocator.free(rows);
        @memset(rows, .{});
        defer for (rows) |*row| {
            if (row.db) |*db| db.deinit();
            row.result.deinit(allocator);
        };
        var scheduler: Scheduler(@TypeOf(ctx)) = .{
            .allocator = allocator,
            .io = io,
            .base = base,
            .memory = &memory,
            .coinbase = coinbase,
            .rows = rows,
            .ctx = ctx,
        };
        try spawn(allocator, @min(threads, rows.len), &scheduler);
        if (scheduler.failure) |err| return err;
        // Database snapshots journal bytecode but leave the designator index
        // populated. Roll back newly indexed hashes if serial commit fails.
        var targets: std.ArrayList([32]u8) = .empty;
        defer targets.deinit(allocator);
        for (rows) |*row| {
            if (row.db) |*db| try db.collectNewTargets(allocator, base, &targets);
        }
        errdefer for (targets.items) |hash| {
            _ = base.delegation_targets.remove(hash);
        };
        const depth = base.snapshot_depth();
        _ = try base.create_snapshot();
        errdefer base.revert_to_depth(depth);
        for (rows) |*row| {
            const db = if (row.db) |*db| db else return error.MissingExecution;
            try db.commit(base);
        }
        const last = &rows[rows.len - 1];
        if (last.db) |*db| try db.commitTransient(base) else return error.MissingExecution;
        base.commit_to_depth(depth);
        for (rows, results) |*row, *result| {
            result.* = row.result;
            row.result.logs = &.{};
        }
        return scheduler.stats;
    }

    /// Apply the matching output of recover() against the current transaction view.
    /// A recovered authority is warm even when its nonce or code makes its tuple ineligible.
    pub fn applyAuthorizations(vm: anytype, db: anytype, eips: Eips, chain: u64, tuples: []const Authorization, authorities: []const ?Address) !u64 {
        if (tuples.len != authorities.len) return error.InvalidRecoveryCount;
        var gas: i64 = std.math.maxInt(i64);
        var processor = AuthorizationProcessorFor(@TypeOf(db.*)){
            .db = db,
            .chain_id = chain,
            .gas_remaining = &gas,
            .eips = eips,
        };
        const depth = db.snapshot_depth();
        _ = try db.create_snapshot();
        errdefer db.revert_to_depth(depth);
        var refund: u64 = 0;
        for (tuples, authorities) |tuple, recovered| {
            const authority = recovered orelse continue;
            try vm.access_list.pre_warm_addresses(&.{authority});
            const existed = (try db.get_account(authority.bytes)) != null;
            processor.processAuthorization(tuple, authority) catch |err| switch (err) {
                error.NotEOA, error.NonceMismatch, error.NonceOverflow => continue,
                else => return err,
            };
            if (existed) refund += @intCast(eips.eip_7702_per_empty_account_cost() - eips.eip_7702_per_auth_base_cost());
        }
        db.commit_to_depth(depth);
        return refund;
    }

    /// Precheck every tuple and recover the signer once, independently of state.
    pub fn recover(
        allocator: std.mem.Allocator,
        threads: usize,
        chain_id: u64,
        tuples: []const Authorization,
        authorities: []?Address,
    ) !void {
        if (threads == 0) return error.InvalidThreadCount;
        if (tuples.len != authorities.len) return error.InvalidResultLength;
        if (tuples.len == 0) return;
        var recovery: Recovery = .{ .chain_id = chain_id, .tuples = tuples, .authorities = authorities };
        try spawn(allocator, @min(threads, tuples.len), &recovery);
        if (recovery.oom.load(.acquire)) return error.OutOfMemory;
    }
};

fn spawn(allocator: std.mem.Allocator, count: usize, job: anytype) !void {
    const threads = try allocator.alloc(std.Thread, count);
    defer allocator.free(threads);
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, @TypeOf(job.*).entry, .{ job, index });
        started += 1;
    }
}

const Recovery = struct {
    chain_id: u64,
    tuples: []const Authorization,
    authorities: []?Address,
    cursor: Atomic(usize) = .init(0),
    oom: Atomic(bool) = .init(false),

    fn signer(chain_id: u64, auth: Authorization) error{OutOfMemory}!?Address {
        const order: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        if (auth.chain_id != 0 and auth.chain_id != chain_id) return null;
        if (auth.nonce == std.math.maxInt(u64) or auth.v > 1) return null;
        const r = std.mem.readInt(u256, &auth.r, .big);
        const s = std.mem.readInt(u256, &auth.s, .big);
        if (r == 0 or r >= order or s == 0 or s > order / 2) return null;
        return auth.authority() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null, // Unrecoverable signatures are skipped by EIP-7702.
        };
    }

    fn entry(self: *Recovery, _: usize) void {
        while (true) {
            const index = self.cursor.fetchAdd(1, .monotonic);
            if (index >= self.tuples.len) return;
            self.authorities[index] = signer(self.chain_id, self.tuples[index]) catch {
                self.oom.store(true, .release);
                return;
            };
        }
    }
};

const Row = struct {
    status: enum { pending, executing, executed, validating, validated, waiting, final } = .pending,
    incarnation: u32 = 0,
    dependents: ?u32 = null,
    next_waiter: ?u32 = null,
    published: u64 = 0,
    checked: u64 = 0,
    result: ParallelExecutor.Receipt = .{ .success = false, .gas_used = 0 },
    db: ?SpeculativeDb = null,
};

const Task = struct { index: u32, validate: bool = false, canonical: bool = false, clock: u64 = 0 };

fn Scheduler(comptime Context: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        io: std.Io,
        base: *Database,
        memory: *MVMemory,
        coinbase: [20]u8,
        rows: []Row,
        ctx: Context,
        mutex: std.Io.Mutex = .init,
        change: std.Io.Condition = .init,
        execution_idx: Atomic(u32) = .init(0),
        validation_idx: Atomic(u32) = .init(0),
        prefix: u32 = 0,
        prefix_stamp: u64 = 0,
        clock: u64 = 0,
        stats: ParallelExecutor.Stats = .{},
        failure: ?anyerror = null,

        fn entry(self: *Self, worker_index: usize) void {
            self.work(worker_index) catch |err| {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.failure == null) self.failure = err;
                self.change.broadcast(self.io);
            };
        }

        fn work(self: *Self, worker_index: usize) !void {
            var db = SpeculativeDb.start(self.allocator, self.memory, self.base, 0, self.coinbase);
            defer db.deinit();
            var worker = try self.ctx.initWorker(self.allocator, &db, worker_index);
            defer worker.deinit();
            while (self.next()) |task| {
                if (task.validate) {
                    try self.validate(task);
                    continue;
                }
                db.deinit();
                db = SpeculativeDb.start(self.allocator, self.memory, self.base, task.index, self.coinbase);
                try self.execute(&db, &worker, task);
            }
        }

        fn claim(self: *Self, idx: u32, canonical: bool) Task {
            const row = &self.rows[idx];
            if (row.incarnation > 0) self.stats.reexecutions += 1;
            self.stats.executions += 1;
            row.status = .executing;
            return .{ .index = idx, .canonical = canonical, .clock = self.clock };
        }

        /// All stamp comparisons and status transitions are under the task lock.
        /// A lower publisher still in flight has to finish before it can enter
        /// the prefix, at which point its stamp invalidates any premature check.
        fn retire(self: *Self) void {
            while (self.prefix < self.rows.len) {
                const row = &self.rows[self.prefix];
                if (row.status != .validated) return;
                if (row.checked < self.prefix_stamp) {
                    row.status = .executed;
                    _ = self.validation_idx.fetchMin(self.prefix, .monotonic);
                    return;
                }
                row.status = .final;
                self.prefix_stamp = @max(self.prefix_stamp, row.published);
                self.prefix += 1;
            }
        }

        fn candidate(self: *Self, cursor: *Atomic(u32), status: @FieldType(Row, "status")) u32 {
            var index = @max(self.prefix, cursor.load(.monotonic));
            while (index < self.rows.len and self.rows[index].status != status) index += 1;
            cursor.store(index, .monotonic);
            return index;
        }

        fn next(self: *Self) ?Task {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.failure == null) {
                self.retire();
                if (self.prefix == self.rows.len) {
                    self.change.broadcast(self.io);
                    return null;
                }
                if (self.rows[self.prefix].status == .waiting) return self.claim(self.prefix, true);
                const validate_idx = self.candidate(&self.validation_idx, .executed);
                const exec_idx = self.candidate(&self.execution_idx, .pending);
                if (validate_idx < self.rows.len and validate_idx < exec_idx) {
                    self.rows[validate_idx].status = .validating;
                    self.validation_idx.store(validate_idx + 1, .monotonic);
                    return .{ .index = validate_idx, .validate = true, .clock = self.clock };
                }
                if (exec_idx < self.rows.len) {
                    self.execution_idx.store(exec_idx + 1, .monotonic);
                    return self.claim(exec_idx, self.prefix == exec_idx);
                }
                self.change.waitUncancelable(self.io, &self.mutex);
            }
            return null;
        }

        fn finish(self: *Self, index: u32, status: @FieldType(Row, "status"), checked: u64) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const row = &self.rows[index];
            row.status = status;
            switch (status) {
                .executed => {
                    // One publication per execution; at most 2^32 incarnations
                    // per row and fewer than 2^32+1 rows.
                    self.clock += 1;
                    row.published = self.clock;
                    self.wakeDependents(row);
                    _ = self.validation_idx.fetchMin(index, .monotonic);
                },
                .pending => {
                    _ = self.execution_idx.fetchMin(index, .monotonic);
                    _ = self.validation_idx.fetchMin(index + 1, .monotonic);
                },
                .validated => row.checked = checked,
                else => {},
            }
            self.change.broadcast(self.io);
        }

        fn wakeDependents(self: *Self, writer: *Row) void {
            var link = writer.dependents;
            writer.dependents = null;
            while (link) |index| {
                const reader = &self.rows[index];
                link = reader.next_waiter;
                reader.next_waiter = null;
                reader.status = .pending;
                _ = self.execution_idx.fetchMin(index, .monotonic);
            }
        }

        fn park(self: *Self, task: Task, dependency: ?u32) !void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const row = &self.rows[task.index];
            row.status = .waiting;
            if (dependency) |index| {
                if (index >= task.index) return error.InvalidDependency;
                const writer = &self.rows[index];
                if (writer.published > task.clock or writer.status == .final) {
                    // The writer already republished between our read and registration.
                    row.status = .pending;
                    _ = self.execution_idx.fetchMin(task.index, .monotonic);
                } else {
                    row.next_waiter = writer.dependents;
                    writer.dependents = task.index;
                }
            }
            self.change.broadcast(self.io);
        }

        fn validate(self: *Self, task: Task) !void {
            const row = &self.rows[task.index];
            const db = if (row.db) |*db| db else return error.MissingExecution;
            if (try db.validate()) {
                self.finish(task.index, .validated, task.clock);
                return;
            }
            db.markEstimate();
            row.incarnation = try std.math.add(u32, row.incarnation, 1);
            self.finish(task.index, .pending, 0);
        }

        fn receipt(self: *Self, db: *SpeculativeDb, worker: anytype, index: u32) !ParallelExecutor.Receipt {
            var result = self.ctx.execute(worker, db, index) catch |err| return db.failure orelse err;
            errdefer result.deinit(self.allocator);
            if (db.failure) |err| return err;
            return result;
        }

        fn execute(self: *Self, db: *SpeculativeDb, worker: anytype, task: Task) !void {
            const row = &self.rows[task.index];
            var result = self.receipt(db, worker, task.index) catch |err| {
                // Recheck host errors at a stable prefix: an inconsistent speculative
                // state can take a call path canonical execution never visits.
                if (task.canonical or err == error.OutOfMemory or err == error.AllocationError) return err;
                row.incarnation = try std.math.add(u32, row.incarnation, 1);
                try self.park(task, db.dependency);
                return;
            };
            errdefer result.deinit(self.allocator);
            try db.publish(task.index, row.incarnation, if (row.db) |*previous| previous else null);
            if (row.db) |*previous| previous.deinit();
            row.result.deinit(self.allocator);
            row.result = result;
            row.db = db.*;
            db.* = SpeculativeDb.start(self.allocator, self.memory, self.base, task.index, self.coinbase);
            self.finish(task.index, .executed, 0);
        }
    };
}

test "Block-STM transfers, contended writes and inner revert match serial state at every worker count" {
    const Context = struct {
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };
        fail: ?u32 = null,

        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }

        pub fn execute(self: *@This(), _: *Worker, db: anytype, idx: u32) !ParallelExecutor.Receipt {
            if (self.fail == idx) return error.SyntheticHostFailure;
            // Interleave A->B->C chains with disjoint transfers.
            const source: u8 = if (idx % 3 == 2) @intCast(5 + idx) else @intCast(idx % 3);
            const from: [20]u8 = @splat(source);
            const to: [20]u8 = @splat(source + 1);
            const contract: [20]u8 = @splat(4);
            const amount = (try db.get_balance(from)) / 3;
            try db.set_balance(from, try db.get_balance(from) - amount);
            try db.set_balance(to, try db.get_balance(to) + amount);
            const old = try db.get_storage(contract, 0);
            try db.set_storage(contract, 0, old + 2);
            const depth = db.snapshot_depth();
            _ = try db.create_snapshot();
            try db.set_storage(contract, 0, old + 1);
            if (idx % 2 == 0) db.revert_to_depth(depth) else db.commit_to_depth(depth);
            if (self.fail != null) return ParallelExecutor.Receipt.withLogs(std.testing.allocator, true, 0, &.{.{
                .address = Address.ZERO,
                .topics = &.{old},
                .data = "discarded",
            }});
            return .{ .success = true, .gas_used = @intCast(amount + old) };
        }
    };

    const allocator = std.testing.allocator;
    var ctx: Context = .{};
    var worker: Context.Worker = .{};
    var serial = Database.init(allocator);
    defer serial.deinit();
    for (0..30) |n| try serial.set_balance(@splat(@intCast(n)), 900 + n);
    var expected: [24]ParallelExecutor.Receipt = undefined;
    for (&expected, 0..) |*receipt, idx| receipt.* = try ctx.execute(&worker, &serial, @intCast(idx));

    for ([_]usize{ 1, 2, 4, 8 }) |threads| {
        var db = Database.init(allocator);
        defer db.deinit();
        for (0..30) |n| try db.set_balance(@splat(@intCast(n)), 900 + n);
        var receipts: [expected.len]ParallelExecutor.Receipt = undefined;
        const stats = try ParallelExecutor.run(allocator, std.testing.io, threads, &db, @splat(40), &receipts, &ctx);
        try std.testing.expectEqual(expected.len + stats.reexecutions, stats.executions);
        try std.testing.expectEqualDeep(expected, receipts);
        for (0..30) |n| {
            const addr: [20]u8 = @splat(@intCast(n));
            try std.testing.expectEqualDeep(try serial.get_account(addr), try db.get_account(addr));
        }
        try std.testing.expectEqual(try serial.get_storage(@splat(4), 0), try db.get_storage(@splat(4), 0));
    }

    var aborted = Database.init(allocator);
    defer aborted.deinit();
    try aborted.set_balance(@splat(0), 900);
    ctx.fail = 2;
    var receipts: [5]ParallelExecutor.Receipt = @splat(.{ .success = false, .gas_used = 999 });
    try std.testing.expectError(error.SyntheticHostFailure, ParallelExecutor.run(
        allocator,
        std.testing.io,
        4,
        &aborted,
        @splat(40),
        &receipts,
        &ctx,
    ));
    try std.testing.expectEqual(@as(u256, 900), try aborted.get_balance(@splat(0)));
    try std.testing.expectEqual(@as(u256, 0), try aborted.get_storage(@splat(4), 0));
    for (receipts) |receipt| try std.testing.expectEqual(@as(u64, 999), receipt.gas_used);
}

test "Block-STM parallel authorization recovery applies the EIP-7702 scalar, nonce and chain checks" {
    const allocator = std.testing.allocator;
    const crypto = @import("crypto").Crypto;
    const key: crypto.PrivateKey = @splat(0x42);
    const signer = (try crypto.unaudited_getPublicKey(key)).toAddress();
    var valid = try primitives.Authorization.createAuthorization(allocator, 0, Address.ZERO, 1, key);
    valid.v -= 27;
    var tuples: [6]Authorization = @splat(valid);
    tuples[1].chain_id = 2;
    tuples[2].nonce = std.math.maxInt(u64);
    tuples[3].v = 2;
    tuples[4].r = @splat(0);
    tuples[5].s = @splat(255);
    var results: [6]?Address = undefined;
    try ParallelExecutor.recover(allocator, 4, 1, &tuples, &results);
    try std.testing.expectEqual(signer, results[0]);
    for (results[1..]) |result| try std.testing.expectEqual(null, result);
}
