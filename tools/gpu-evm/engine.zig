//! The GPU engine: batches of transactions run on the GPU against a state in shared memory, and the
//! result equals running them one by one (DESIGN.md).
//!
//!     var engine: Engine = try .init(allocator, .{ .accounts = n, .slots = m, .max_txs = k, .data_bytes = d });
//!     try engine.load(accounts);
//!     const outcome = try engine.execute(try engine.encode(txs), block);
//!     const receipts = try engine.receipts(arena, outcome);
//!
//! `submit` and `finish` are the two halves of `execute`. While the device runs one batch the host can
//! encode and submit the next one. An engine belongs to one thread at a time.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const device = @import("device.zig");
const state = @import("state.zig");
const batch = @import("batch.zig");
const schedule = @import("schedule.zig");
pub const kernels = @import("engine_kernels.zig");
pub const lanes = @import("engine_lanes.zig");
pub const regroup = @import("engine_regroup.zig");
pub const launching = @import("engine_launch.zig");
pub const undo = @import("engine_undo.zig");
pub const flights = @import("engine_flight.zig");
pub const rounds = @import("engine_rounds.zig");
pub const jit_tier = @import("engine_jit.zig");
const results = @import("engine_receipts.zig");

const Flight = flights.Flight;
const now = schedule.threads.now;

pub const Tier = enum { interpreter, compiled };

pub const Options = struct {
    fork: types.Fork = .osaka,
    /// Table sizes to start with. The tables grow when a batch needs more.
    accounts: u32,
    slots: u32,
    /// Largest batch.
    max_txs: u32,
    /// Calldata bytes of a batch, without padding. More are possible at the price of a new buffer.
    data_bytes: u32,
    /// Initial contract tier. Eager compilation still permits interpreter fallback.
    tier: Tier = .interpreter,
    /// Set false with .interpreter to disable promotion for differential testing.
    promote_hot_contracts: bool = true,
    /// Hash seed of the state tables.
    seed: u32 = 0,
    /// Host threads for encoding, grouping and decoding. 0: one per core, at most 8.
    threads: u32 = 0,
    classes: [lanes.count]lanes.Class = lanes.default,
    /// Time the execution kernels separately (`Stats.exec_ns`). Costs a little time itself.
    profile: bool = false,
    /// Wait in Metal immediately instead of polling for up to 2 ms.
    /// Saves calling-thread CPU time, but wake latency can dominate small batches.
    blocking_wait: bool = false,
    /// Settle epoch before the first batch.
    epoch: u32 = 0,
    /// Kernels as a compiled Metal library.
    metallib: []const u8 = @embedFile("metallib"),
};

pub const Stats = flights.Stats;

/// A single-use handle to transactions resident in one live engine.
pub const Batch = struct { owner: *const Core, flight: u32, number: u64, count: u32 };

pub const Outcome = union(enum) {
    committed: Stats,
    /// The first transaction that the engine cannot run. The state is unchanged.
    refused: rounds.Refusal,
};

/// Results as the kernels wrote them. Valid until the engine reuses the batch's buffers.
pub const View = results.Source;

/// Room for a batch in GPU-visible memory, see `Engine.map`.
pub const Mapped = struct { arrays: batch.Arrays, flight: u32 };

/// Batches between `encode` and the end of `receipts`.
const max_flights = 4;

// A continuously replenished queue need not become idle. Bound its deferred fee debt before
// chaining more GPU work. Each of the at most four outstanding flights adds less than 2^179 wei
// (2^19 transactions, u32 gas, u128 tip), so owed remains below 2^193 while they drain.
const fee_debt_limit: u256 = 1 << 192;

comptime {
    if (max_flights > 4 or schedule.max_txs / 2 > 1 << 19) @compileError("Recheck deferred fee bounds");
}

const Core = struct {
    allocator: std.mem.Allocator,
    options: Options,
    dev: device.Device,
    library: device.Library,
    pool: schedule.threads.Pool,
    world: state.State,
    scheduler: schedule.Scheduler,
    launcher: launching.Launcher,
    compiler: jit_tier.Manager,
    rounds: rounds.Rounds,
    flights: [max_flights]?*Flight = @splat(null),
    /// Submitted batches, oldest first.
    queue: std.ArrayList(*Flight) = .empty,
    /// Batches encoded so far.
    number: u64 = 0,
    /// Fees of committed batches that the coinbase account gets as soon as the device is idle.
    owed: u256 = 0,
    owed_to: types.Address = @splat(0),
    /// An error left the state in doubt. `load` starts over.
    failed: bool = false,

    fn create(allocator: std.mem.Allocator, options: Options) !*Core {
        if (options.max_txs == 0 or options.max_txs > schedule.max_txs / 2) return error.BadBatchSize;
        const core = try allocator.create(Core);
        errdefer allocator.destroy(core);
        core.* = .{
            .allocator = allocator,
            .options = options,
            .dev = undefined,
            .library = undefined,
            .pool = undefined,
            .world = undefined,
            .scheduler = undefined,
            .launcher = undefined,
            .compiler = undefined,
            .rounds = undefined,
        };
        core.dev = try .initWithWait(allocator, options.blocking_wait);
        errdefer core.dev.deinit();
        core.library = try core.dev.library(options.metallib);
        errdefer core.library.deinit();
        const cores: u32 = @intCast(std.Thread.getCpuCount() catch 1);
        core.pool = try .init(allocator, if (options.threads != 0) options.threads else @min(cores, 8));
        errdefer core.pool.deinit();
        core.world = try .init(allocator, core.dev, .{
            .accounts = options.accounts,
            .slots = options.slots,
            .seed = options.seed,
        });
        errdefer core.world.deinit();
        core.scheduler = try .init(allocator, &core.pool, .{ .max_txs = options.max_txs });
        errdefer core.scheduler.deinit();
        core.launcher = try .init(core.dev, core.library, .{
            .fork = options.fork,
            .classes = options.classes,
            .profile = options.profile,
            .epoch = options.epoch,
        });
        errdefer core.launcher.deinit();
        core.compiler = .init(
            allocator,
            core.dev,
            options.fork,
            if (options.tier == .compiled) .compiled else .interpreter,
        );
        errdefer core.compiler.deinit();
        try core.queue.ensureTotalCapacity(allocator, max_flights);
        core.rounds = .init(allocator, &core.world, &core.scheduler, &core.launcher);
        core.rounds.units = &core.compiler.compiler;
        return core;
    }

    fn destroy(core: *Core) void {
        core.settleAll() catch {
            core.failed = true;
        };
        core.rounds.deinit();
        core.queue.deinit(core.allocator);
        for (&core.flights) |*slot| if (slot.*) |flight| {
            flight.deinit();
            core.allocator.destroy(flight);
        };
        core.launcher.deinit();
        core.compiler.deinit();
        core.scheduler.deinit();
        core.world.deinit();
        core.pool.deinit();
        core.library.deinit();
        core.dev.deinit();
        core.allocator.destroy(core);
    }

    /// Buffers for another batch: unused ones, else those of the oldest finished batch, else new ones.
    fn vacant(core: *Core) !*Flight {
        var best: ?*Flight = null;
        for (core.flights) |slot| {
            const flight = slot orelse continue;
            if (flight.phase != .free and flight.phase != .finished) continue;
            if (best == null or flight.number < best.?.number) best = flight;
        }
        if (best) |flight| return flight;
        for (&core.flights, 0..) |*slot, i| {
            if (slot.* != null) continue;
            const flight = try core.allocator.create(Flight);
            errdefer core.allocator.destroy(flight);
            flight.* = try .init(core.dev, .{
                .max_txs = core.options.max_txs,
                .data_bytes = core.options.data_bytes,
            });
            flight.stats.flight = @intCast(i);
            slot.* = flight;
            return flight;
        }
        return error.TooManyBatches;
    }

    /// The buffers hold a new batch now.
    fn seal(core: *Core, flight: *Flight, input: batch.Encoded) Batch {
        core.number += 1;
        flight.phase = .encoded;
        flight.number = core.number;
        flight.input = input;
        flight.reject = input.reject;
        const id = flight.stats.flight;
        flight.stats = .{ .flight = id, .serial_number = core.number };
        flight.stats.bytes_in = @as(u64, input.count) * @sizeOf(abi.Tx) + input.data + input.aux * 4;
        return .{ .owner = core, .flight = id, .number = core.number, .count = input.count };
    }

    fn find(core: *const Core, id: u32, number: u64) !*Flight {
        if (id >= max_flights) return error.StaleBatch;
        const flight = core.flights[id] orelse return error.StaleBatch;
        return if (flight.number == number) flight else error.StaleBatch;
    }

    fn enter(core: *Core, flight: *Flight, block: types.Block, quote: anytype) !void {
        flight.started = now();
        flight.coinbase = block.coinbase;
        flight.params = flights.blockParams(block, core.options.fork, flight.input.count);
        flight.setHashes(block);
        flight.log_at = 0;
        flight.out_at = 0;
        flight.due = 0;
        // The kernels reject a gas limit above 2^32 - 1 on their own, unless the block allows it.
        const capped = core.options.fork == .osaka or block.gas_limit < std.math.maxInt(u32);
        if (flight.input.wide_gas) |tx| if (!capped and (flight.reject == null or tx < flight.reject.?.tx)) {
            flight.reject = .{ .tx = tx, .reason = .gas_limit };
        };
        flight.phase = .queued;
        core.queue.appendAssumeCapacity(flight);
        if (idle(flight)) return;
        // Compile or upgrade contracts only when the device is idle so CodeRec.jit is never mutated in flight.
        if (core.queue.items.len == 1 and (core.options.tier == .compiled or core.options.promote_hot_contracts)) {
            try core.compiler.prepare(
                &core.world,
                &core.scheduler.known,
                flight.txs.slice(abi.Tx)[0..flight.input.count],
                flight.data.ptr[0..flight.data.len],
                flight.input.all_plain_xfer,
                flight.input.uniform_min4,
            );
        }
        try core.rounds.prepare(flight, .{ .range = .{ .first = 0, .count = flight.input.count } });
        try core.pump(quote);
    }

    /// The batch needs no device.
    fn idle(flight: *const Flight) bool {
        return flight.input.count == 0 or flight.reject != null;
    }

    /// Launches the queued batches that wait. A batch runs behind another one when that one is still in
    /// its first command buffer and pays the same coinbase account.
    fn pump(core: *Core, quote: anytype) !void {
        var before: ?*Flight = null;
        for (core.queue.items) |flight| {
            if (idle(flight)) continue;
            if (flight.commands == null) {
                if (before) |other| {
                    // Drain already-launched work before extending a very long fee chain.
                    // The queued handle stays valid. The next idle launch pays the debt.
                    if (core.owed >= fee_debt_limit) return;
                    const same = std.mem.eql(u8, &other.coinbase, &flight.coinbase);
                    if (!same or other.stats.launches != 1 or core.launcher.wraps()) return;
                } else try core.pay();
                try core.rounds.launchQuote(flight, before, quote);
            }
            before = flight;
        }
    }

    /// Credits the fees that are due. The device must be idle.
    fn pay(core: *Core) !void {
        const amount = core.owed;
        core.owed = 0;
        try core.world.credit(.from(core.owed_to), amount);
    }

    fn wait(flight: *Flight) !void {
        var commands = flight.commands orelse return;
        flight.commands = null;
        const begin = now();
        if (commands.exec) |*exec| {
            const timing = exec.wait() catch |err| {
                _ = commands.main.wait() catch return err;
                return err;
            };
            flight.stats.gpu_ns += timing.gpu_ns;
            flight.stats.exec_ns += timing.gpu_ns;
        }
        const timing = try commands.main.wait();
        flight.stats.gpu_ns += timing.gpu_ns;
        flight.stats.wait_ns += now() - begin;
    }

    /// Runs the oldest batch to its end.
    fn complete(core: *Core, flight: *Flight) !Outcome {
        if (flight.reject) |reject| {
            const status: types.Status = .unsupported_tx;
            return .{ .refused = .{ .tx = reject.tx, .status = status, .detail = @backingInt(reject.reason) } };
        }
        if (flight.input.count == 0) return .{ .committed = flight.stats };
        core.rounds.adopt();
        while (true) {
            if (flight.commands == null) {
                try core.pay();
                try core.rounds.launch(flight, null);
            }
            try wait(flight);
            const begin = now();
            // The batches behind this one did nothing, because this one is not committed.
            if (flight.count().committed == 0) {
                for (core.queue.items[1..]) |other| try wait(other);
            }
            if (flight.ctl().broken != 0) continue;
            switch (try core.rounds.step(flight)) {
                .again => {},
                .done => return core.report(flight, begin),
                .refused => |refusal| return .{ .refused = refusal },
            }
        }
    }

    fn report(core: *Core, flight: *Flight, begin: u64) !Outcome {
        const n = flight.count();
        const stats = &flight.stats;
        // Batches in progress have the same coinbase, see `pump`.
        core.owed += flight.due;
        core.owed_to = flight.coinbase;
        flight.due = 0;
        const running = for (core.queue.items[1..]) |other| {
            if (other.commands != null) break true;
        } else false;
        if (!running) try core.pay();
        std.debug.assert(stats.compiled + stats.interpreted == flight.input.count);
        stats.bytes_out += @as(u64, flight.input.count) * @sizeOf(abi.Receipt) + (@as(u64, n.log) + n.out) * 4;
        stats.settle_ns += now() - begin;
        stats.wall_ns = now() - flight.started;
        return .{ .committed = stats.* };
    }

    /// Waits for everything that is queued on the device.
    fn settleAll(core: *Core) !void {
        var failure: ?anyerror = null;
        for (core.queue.items) |flight| wait(flight) catch |err| {
            failure = err;
        };
        if (failure) |err| return err;
    }

    /// Gives up all submitted batches after an error.
    fn abandon(core: *Core) void {
        core.failed = true;
        core.settleAll() catch {
            core.failed = true;
        };
        core.rounds.restore();
        core.rounds.release();
        for (core.queue.items) |flight| flight.phase = .free;
        core.queue.clearRetainingCapacity();
    }
};

pub const Engine = struct {
    core: *Core,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Engine {
        return .{ .core = try Core.create(allocator, options) };
    }

    pub fn deinit(self: *Engine) void {
        self.core.destroy();
        self.* = undefined;
    }

    /// Replaces the state. No batch may be in progress.
    pub fn load(self: *Engine, accounts: []const types.Account) !void {
        const core = self.core;
        if (core.queue.items.len != 0) return error.BatchesInProgress;
        const recovering = core.failed;
        core.failed = true;
        core.owed = 0;
        if (recovering) try core.world.load(accounts) else try core.world.reload(accounts);
        core.scheduler.known.clear();
        core.compiler.reset();
        core.failed = false;
    }

    /// Writes transactions into GPU-visible memory.
    pub fn encode(self: *Engine, txs: []const types.Transaction) !Batch {
        const core = self.core;
        if (txs.len > core.options.max_txs) return error.BatchTooLarge;
        const flight = try core.vacant();
        flight.phase = .free;
        var input = batch.encodeWithProbe(&core.pool, txs, flight.arrays(), core.scheduler.senderProbe());
        if (!input.fits) {
            try flight.reserveInput(input.data, input.aux);
            input = batch.encodeWithProbe(&core.pool, txs, flight.arrays(), core.scheduler.senderProbe());
            if (!input.fits) return error.InputTooLarge;
        }
        return core.seal(flight, input);
    }

    /// Issue a fresh handle to the unchanged transaction inputs of a finished
    /// batch. Consumes the old handle and invalidates its receipt views. A load
    /// can replace all state between uses. Submission still prepares the JIT,
    /// schedules, executes and settles against the current world and block.
    pub fn reuse(self: *Engine, previous: Batch) !Batch {
        const core = self.core;
        if (core.failed) return error.EngineFailed;
        if (previous.owner != core) return error.StaleBatch;
        const flight = try core.find(previous.flight, previous.number);
        if (flight.phase != .finished or previous.count != flight.input.count) return error.StaleBatch;
        const next = core.seal(flight, flight.input);
        flight.stats.bytes_in = 0; // The transaction, calldata and access list buffers stay resident.
        return next;
    }

    /// Copies ready ABI arrays (shaders/abi.h). Offsets in `txs` count from the start of `data` and
    /// `aux`. The first 64 bytes of `data` are zero and empty calldata points there.
    pub fn encodeAbi(self: *Engine, txs: []const abi.Tx, data: []const u8, aux: []const u32) !Batch {
        const mapped = try self.map(txs.len, data.len, aux.len);
        const pool = &self.core.pool;
        batch.copy(pool, std.mem.sliceAsBytes(mapped.arrays.txs), std.mem.sliceAsBytes(txs));
        batch.copy(pool, mapped.arrays.data, data);
        batch.copy(pool, std.mem.sliceAsBytes(mapped.arrays.aux), std.mem.sliceAsBytes(aux));
        return self.seal(mapped);
    }

    /// Memory for a batch that the caller writes itself, without a copy. Finish it with `seal`.
    /// The caller must stop accessing the mapped slices at seal or reuse of the buffers.
    pub fn map(self: *Engine, txs: usize, data: usize, aux: usize) !Mapped {
        const core = self.core;
        if (txs > core.options.max_txs) return error.BatchTooLarge;
        const flight = try core.vacant();
        flight.phase = .free;
        try flight.reserveInput(data, aux);
        var arrays = flight.arrays();
        arrays.txs = arrays.txs[0..txs];
        arrays.data = arrays.data[0..data];
        arrays.aux = arrays.aux[0..aux];
        return .{ .arrays = arrays, .flight = flight.stats.flight };
    }

    /// Checks the offsets of a mapped batch and makes it ready to run.
    pub fn seal(self: *Engine, mapped: Mapped) !Batch {
        const core = self.core;
        const flight = core.flights[mapped.flight] orelse return error.StaleBatch;
        const arrays = mapped.arrays;
        const input: batch.Encoded = .{
            .count = @intCast(arrays.txs.len),
            .data = arrays.data.len,
            .aux = arrays.aux.len,
            .reject = batch.verify(&core.pool, arrays, arrays.data.len, arrays.aux.len),
            .all_plain_xfer = batch.isPlainXfer(arrays.txs),
        };
        return core.seal(flight, input);
    }

    /// Runs a batch: `submit` and `finish`.
    pub fn execute(self: *Engine, encoded: Batch, block: types.Block) !Outcome {
        if (self.core.queue.items.len != 0) return error.BatchesInProgress;
        try self.submit(encoded, block);
        return self.finish();
    }

    /// Synthetic benchmark only: depth one, synchronous, first launch only. The request is never
    /// retained. Retries use the ordinary launcher; the caller falls back after a committed outcome.
    pub fn executeQuote(
        self: *Engine,
        encoded: Batch,
        block: types.Block,
        quote: *@import("mev_reduce.zig").Request,
    ) !Outcome {
        quote.reset();
        if (self.core.queue.items.len != 0) return error.BatchesInProgress;
        if (quote.reducer.dev.state != self.core.dev.state) return error.WrongReductionDevice;
        try quote.reducer.validate(quote.settings, encoded.count);
        try self.submitQuote(encoded, block, quote);
        quote.submitted();
        const outcome = try self.finish();
        if (outcome == .committed) quote.accept(encoded, outcome.committed);
        return outcome;
    }

    /// Queues a batch behind those that were submitted before.
    pub fn submit(self: *Engine, encoded: Batch, block: types.Block) !void {
        return self.submitQuote(encoded, block, null);
    }

    fn submitQuote(self: *Engine, encoded: Batch, block: types.Block, quote: anytype) !void {
        const core = self.core;
        if (core.failed) return error.EngineFailed;
        if (encoded.owner != core) return error.StaleBatch;
        const flight = try core.find(encoded.flight, encoded.number);
        if (flight.phase != .encoded) return error.StaleBatch;
        core.enter(flight, block, quote) catch |err| {
            core.abandon();
            return err;
        };
    }

    /// Batches that were submitted and not finished.
    pub fn pending(self: *const Engine) usize {
        return self.core.queue.items.len;
    }

    /// Waits for the oldest submitted batch and returns its result. After an error the engine takes no
    /// more batches until `load`.
    pub fn finish(self: *Engine) !Outcome {
        const core = self.core;
        if (core.queue.items.len == 0) return error.NoBatch;
        const flight = core.queue.items[0];
        errdefer core.abandon();
        const outcome = try core.complete(flight);
        core.rounds.release();
        flight.phase = .finished;
        _ = core.queue.orderedRemove(0);
        try core.pump(null);
        return outcome;
    }

    /// Receipts of a committed batch, in the order of its transactions. `allocator` is best an arena:
    /// outputs and logs lie in shared blocks.
    pub fn receipts(self: *Engine, allocator: std.mem.Allocator, outcome: Outcome) ![]types.Receipt {
        const source = try self.view(outcome);
        const stats = outcome.committed;
        const flight = try self.core.find(stats.flight, stats.serial_number);
        if (flight.stats.parts == 1 and flight.input.count > 0) {
            const chunks = Flight.feeChunks(flight.input.count);
            return results.decodeKnown(&self.core.pool, allocator, source, flight.parts.slice(kernels.FeePart)[0..chunks]);
        }
        return results.decode(&self.core.pool, allocator, source);
    }

    /// Validates the same borrowed ABI slices as `view`, without allocation or payload copies.
    /// Valid until the engine reuses the batch's buffers, just like `view`.
    pub fn checkedView(self: *const Engine, outcome: Outcome) !View {
        const source = try self.view(outcome);
        const stats = outcome.committed;
        const flight = try self.core.find(stats.flight, stats.serial_number);
        const parts: ?[]const kernels.FeePart = if (flight.stats.parts == 1 and flight.input.count > 0)
            flight.parts.slice(kernels.FeePart)[0..Flight.feeChunks(flight.input.count)]
        else
            null;
        try results.validate(source, parts);
        return source;
    }

    /// The same results without a copy and without conversion.
    pub fn view(self: *const Engine, outcome: Outcome) !View {
        const stats = switch (outcome) {
            .committed => |stats| stats,
            .refused => return error.BatchRefused,
        };
        const flight = try self.core.find(stats.flight, stats.serial_number);
        if (flight.phase != .finished) return error.StaleBatch;
        const n = flight.count();
        return .{
            .receipts = flight.receipts.slice(abi.Receipt)[0..flight.input.count],
            .logs = flight.logs.slice(u32)[0..@min(n.log, flight.caps.logs)],
            .out = flight.out.slice(u32)[0..@min(n.out, flight.caps.out)],
        };
    }

    /// The state, sorted, without empty accounts. Everything is allocated in `allocator`, best an arena.
    pub fn dump(self: *Engine, allocator: std.mem.Allocator) ![]types.Account {
        if (self.core.queue.items.len != 0) return error.BatchesInProgress;
        // A device commit may precede a host error, for example when crediting fees.
        // Only a successful load makes the state authoritative again.
        if (self.core.failed) return error.EngineFailed;
        return self.core.world.dump(allocator);
    }

    /// Text of the last failure of the GPU or its compiler.
    pub fn diagnostics(self: *Engine) []const u8 {
        return self.core.dev.diagnostics();
    }

    /// GPU-visible memory in use.
    pub fn memory(self: *const Engine) u64 {
        return self.core.dev.allocated();
    }
};
