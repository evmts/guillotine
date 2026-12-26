//! Executors on all cores, built from the repository's Block-STM parts (src/block).
//!
//! `block_stm` runs every transaction speculatively, validates it and repeats it after a conflict. The result
//! is that of sequential execution for every batch.
//!
//! `shards` is for independent workloads: one Evm per thread runs whole groups of transactions one after the
//! other in one private overlay, without validation per transaction. The read set of every group is checked
//! before anything is installed. When a group saw a value of another group the run fails with NotIndependent
//! and the state does not change.

const std = @import("std");
const evm = @import("evm");
const api = @import("api.zig");
const config = @import("config.zig");
const convert = @import("convert.zig");
const envelope = @import("envelope.zig");
const plan = @import("plan.zig");
const state = @import("state.zig");

const Allocator = std.mem.Allocator;
const Executor = evm.block.ParallelExecutor;
const SpeculativeDb = evm.block.SpeculativeDb;

pub const Mode = enum { block_stm, shards };

/// Groups per thread, so that slow cores and expensive groups do not hold up the batch.
const shards_per_thread = 4;

pub fn Parallel(comptime fork: api.Fork, comptime jit: bool, comptime mode: Mode) type {
    return struct {
        const Self = @This();
        const Vm = evm.Evm(config.worker(fork, jit));
        // `smp_allocator` unmaps large blocks at once, and every unmap interrupts all threads.
        const gpa = std.heap.c_allocator;

        /// One Evm per thread, made on first use and kept, so its analyzed code stays warm.
        const Slot = struct {
            vm: ?*Vm = null,
            /// Output and logs of the transactions this thread ran.
            arena: std.heap.ArenaAllocator,
        };

        threaded: std.Io.Threaded,
        pool: *Executor.WorkerPool,
        slots: []Slot,
        db: *evm.Database,
        flags: u32,
        results: std.heap.ArenaAllocator,

        pub fn create(settings: *const api.Config) !*Self {
            const threads = settings.threads;
            if (threads == 0 or threads > 256) return error.InvalidThreadCount;
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.threaded = .init(gpa, .{});
            errdefer self.threaded.deinit();
            self.pool = try Executor.WorkerPool.init(gpa, self.threaded.io(), threads);
            errdefer self.pool.deinit();
            self.slots = try gpa.alloc(Slot, threads);
            errdefer gpa.free(self.slots);
            for (self.slots) |*slot| slot.* = .{ .arena = .init(gpa) };
            self.db = try state.create(gpa, &.{});
            self.flags = settings.flags;
            self.results = .init(gpa);
            return self;
        }

        pub fn destroy(self: *Self) void {
            for (self.slots) |*slot| {
                if (slot.vm) |vm| {
                    vm.deinit();
                    gpa.destroy(vm);
                }
                slot.arena.deinit();
            }
            gpa.free(self.slots);
            self.pool.deinit();
            self.threaded.deinit();
            state.destroy(gpa, self.db);
            self.results.deinit();
            gpa.destroy(self);
        }

        pub fn load(self: *Self, accounts: []const api.Account) !void {
            const db = try state.create(gpa, accounts);
            state.destroy(gpa, self.db);
            self.db = db;
        }

        pub fn dump(self: *Self) ![]const api.Account {
            _ = self.results.reset(.retain_capacity);
            return state.dump(self.results.allocator(), self.db);
        }

        pub fn execute(self: *Self, batch: *const api.Batch, out: *api.Outcome) !void {
            _ = self.results.reset(.retain_capacity);
            for (self.slots) |*slot| _ = slot.arena.reset(.retain_capacity);
            const arena = self.results.allocator();
            const items = try convert.items(arena, batch);
            const endings = try arena.alloc(convert.Ending, items.len);
            const info = try convert.blockInfo(arena, &batch.block);
            const started = config.now();
            var context = Context{
                .slots = self.slots,
                .info = info,
                .context = convert.blockContext(&info),
                .items = items,
                .endings = endings,
                .flags = self.flags,
            };
            const rows = switch (mode) {
                .block_stm => rows: {
                    context.hints = try plan.hints(arena, items);
                    break :rows items.len;
                },
                .shards => rows: {
                    const wanted = self.pool.size() * shards_per_thread;
                    context.shards = try plan.shards(arena, items, @intCast(@min(wanted, items.len)));
                    break :rows context.shards.count();
                },
            };
            const receipts = try arena.alloc(Executor.Receipt, rows);
            const planned = config.now();
            const stats = try Executor.runWithPool(self.pool, self.db, info.coinbase.bytes, receipts, &context);
            const ns = config.now() - started;
            out.* = .{
                .receipts = (try convert.receipts(arena, endings)).ptr,
                .stats = .{
                    .ns = ns,
                    .plan_ns = planned - started,
                    .install_ns = stats.install_ns,
                    .gas = convert.totalGas(endings),
                    .threads = self.pool.size(),
                    .executions = stats.executions,
                    .reexecutions = stats.reexecutions,
                    .native_frames = self.nativeFrames(),
                },
            };
        }

        fn nativeFrames(self: *const Self) u64 {
            var total: u64 = 0;
            for (self.slots) |slot| if (slot.vm) |vm| {
                total += config.nativeFrames(Vm, vm);
            };
            return total;
        }

        /// The batch as the workers see it. A row is a transaction or a shard.
        const Context = struct {
            slots: []Slot,
            info: evm.BlockInfo,
            context: evm.TransactionContext,
            items: []const convert.Item,
            endings: []convert.Ending,
            flags: u32,
            hints: []const ?u32 = &.{},
            shards: plan.Shards = .{ .members = &.{}, .starts = &.{} },

            const Worker = struct {
                vm: *Vm,
                arena: Allocator,

                pub fn deinit(_: *Worker) void {}
            };

            pub fn initWorker(self: *Context, _: Allocator, db: *SpeculativeDb, index: usize) !Worker {
                const slot = &self.slots[index];
                if (slot.vm == null) {
                    const vm = try gpa.create(Vm);
                    errdefer gpa.destroy(vm);
                    try vm.initInPlace(gpa, db, self.info, self.context, 0, convert.zero_address);
                    errdefer vm.deinit();
                    try config.configureNative(Vm, vm);
                    slot.vm = vm;
                }
                const vm = slot.vm.?;
                vm.database = db;
                vm.block_info = self.info;
                vm.context = self.context;
                return .{ .vm = vm, .arena = slot.arena.allocator() };
            }

            pub fn hint(self: *const Context, row: u32) ?u32 {
                return if (mode == .block_stm) self.hints[row] else null;
            }

            pub fn execute(self: *Context, worker: *Worker, db: *SpeculativeDb, row: u32) !Executor.Receipt {
                worker.vm.database = db;
                switch (mode) {
                    .block_stm => try self.one(worker, db, row),
                    .shards => for (self.shards.of(row)) |index| try self.one(worker, db, index),
                }
                return .{ .success = true };
            }

            fn one(self: *Context, worker: *Worker, db: *SpeculativeDb, index: u32) !void {
                const item = &self.items[index];
                self.endings[index] = try envelope.run(Vm, worker.vm, db, item, worker.arena, self.flags);
            }

            /// Refuses a sharded run in which a group read something that another group wrote. Every write is
            /// preceded by a read of the same location, so two groups that write one location are found too.
            /// The coinbase needs its own rule, because the tips are deferred and appear in no read set.
            pub fn beforeInstall(_: *Context, rows: anytype, _: Executor.Stats) !void {
                if (mode == .block_stm or rows.len < 2) return;
                var read = false;
                var paid = false;
                for (rows) |*row| {
                    var reads = row.db.reads.valueIterator();
                    while (reads.next()) |seen| if (seen.origin != null) return error.NotIndependent;
                    read = read or row.db.read_coinbase_balance;
                    paid = paid or row.db.coinbase_reward != 0;
                    for (row.db.overlay.writes.items) |write| switch (write.key) {
                        .account => |address| {
                            if (std.mem.eql(u8, &address, &row.db.coinbase)) paid = true;
                        },
                        else => {},
                    };
                }
                if (read and paid) return error.NotIndependent;
            }
        };
    };
}
