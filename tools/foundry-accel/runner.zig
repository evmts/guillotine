//! Multi-threaded driver. Every worker thread owns one EVM per test contract,
//! deploys the contract, runs `setUp`, and executes its share of each test's
//! runs. Verdicts are merged in worker order, so a run with the same seed and
//! thread count reports the same result.
const std = @import("std");
const evm = @import("evm");
const artifacts = @import("artifacts.zig");
const campaign = @import("campaign.zig");
const engine_mod = @import("engine.zig");
const fuzz = @import("fuzz.zig");
const invariant = @import("invariant.zig");

const SlabPool = evm.slab_pool.SlabPool;

/// One test of the plan: a function of a test contract.
pub const Entry = struct {
    contract: *const artifacts.Contract,
    function: *const artifacts.Function,
};

pub const Summary = struct {
    gpa: std.mem.Allocator,
    plan: []const Entry,
    /// One merged tally per plan entry.
    results: []campaign.Tally,
    /// Top-level EVM executions across all workers.
    execs: u64,
    elapsed_ns: u64,
    /// Frames that ran as Tier 2 native code.
    native_frames: u64,
    workers: []Worker,

    pub fn deinit(self: *Summary) void {
        for (self.workers) |*worker| worker.slab.deinit();
        self.gpa.free(self.workers);
        self.gpa.free(self.results);
        self.gpa.free(self.plan);
    }

    pub fn count(self: *const Summary, status: campaign.Status) usize {
        var n: usize = 0;
        for (self.results) |result| n += @intFromBool(result.status == status);
        return n;
    }

    pub fn find(self: *const Summary, contract: []const u8, function: []const u8) ?*const campaign.Tally {
        for (self.plan, self.results) |entry, *result| {
            if (std.mem.eql(u8, entry.contract.name, contract) and std.mem.eql(u8, entry.function.name, function)) {
                return result;
            }
        }
        return null;
    }
};

pub const Worker = struct {
    index: u32,
    gpa: std.mem.Allocator,
    project: *const artifacts.Project,
    options: *const campaign.Options,
    plan: []const Entry,
    /// Backs the tallies, reasons and counterexamples this worker reports.
    slab: SlabPool,
    tallies: []campaign.Tally = &.{},
    native_frames: u64 = 0,
    setup_execs: u64 = 0,
    failure: ?anyerror = null,
};

/// Every test of every suite that passes the `match_*` filters, in label order.
pub fn buildPlan(gpa: std.mem.Allocator, project: *const artifacts.Project, options: *const campaign.Options) ![]Entry {
    var plan: std.ArrayList(Entry) = .empty;
    errdefer plan.deinit(gpa);
    for (project.contracts) |*contract| {
        if (!contract.isSuite()) continue;
        if (options.match_contract) |needle| {
            if (std.mem.indexOf(u8, contract.name, needle) == null) continue;
        }
        for (contract.functions) |*function| {
            switch (function.kind) {
                .unit, .fuzz, .invariant => {},
                .setup, .other => continue,
            }
            if (options.match_test) |needle| {
                if (std.mem.indexOf(u8, function.name, needle) == null) continue;
            }
            try plan.append(gpa, .{ .contract = contract, .function = function });
        }
    }
    return plan.toOwnedSlice(gpa);
}

/// Run the plan on `options.threads` threads and merge the results.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    project: *const artifacts.Project,
    options: *const campaign.Options,
) !Summary {
    if (options.threads == 0 or options.senders == 0 or options.senders > engine_mod.max_senders) {
        return error.InvalidOptions;
    }
    const plan = try buildPlan(gpa, project, options);
    errdefer gpa.free(plan);
    const workers = try gpa.alloc(Worker, options.threads);
    errdefer gpa.free(workers);
    for (workers, 0..) |*worker, index| worker.* = .{
        .index = @intCast(index),
        .gpa = gpa,
        .project = project,
        .options = options,
        .plan = plan,
        .slab = SlabPool.init(gpa),
    };
    errdefer for (workers) |*worker| worker.slab.deinit();

    const start = std.Io.Timestamp.now(io, .awake);
    const threads = try gpa.alloc(std.Thread, options.threads);
    defer gpa.free(threads);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    for (workers) |*worker| {
        threads[spawned] = if (options.jit)
            try std.Thread.spawn(.{}, workerMain, .{ true, worker })
        else
            try std.Thread.spawn(.{}, workerMain, .{ false, worker });
        spawned += 1;
    }
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;

    const results = try gpa.alloc(campaign.Tally, plan.len);
    errdefer gpa.free(results);
    @memset(results, .{});
    var summary = Summary{
        .gpa = gpa,
        .plan = plan,
        .results = results,
        .execs = 0,
        .elapsed_ns = @intCast(@max(1, elapsed)),
        .native_frames = 0,
        .workers = workers,
    };
    for (workers) |*worker| {
        if (worker.failure) |err| return err;
        summary.native_frames += worker.native_frames;
        summary.execs += worker.setup_execs;
        for (results, worker.tallies) |*merged, tally| merged.merge(tally);
    }
    for (results) |result| summary.execs += result.execs;
    return summary;
}

fn workerMain(comptime jit: bool, worker: *Worker) void {
    defer evm.deinitThreadStackCache();
    runWorker(jit, worker) catch |err| {
        worker.failure = err;
    };
}

fn runWorker(comptime jit: bool, worker: *Worker) !void {
    const keep = worker.slab.allocator();
    worker.tallies = try keep.alloc(campaign.Tally, worker.plan.len);
    @memset(worker.tallies, .{});
    var scratch = std.heap.ArenaAllocator.init(worker.gpa);
    defer scratch.deinit();
    var first: usize = 0;
    while (first < worker.plan.len) {
        var end = first + 1;
        while (end < worker.plan.len and worker.plan[end].contract == worker.plan[first].contract) end += 1;
        try runContract(jit, worker, &scratch, first, end);
        first = end;
    }
}

/// Deploy one test contract, run `setUp`, and execute plan entries `first..end`.
fn runContract(comptime jit: bool, worker: *Worker, scratch: *std.heap.ArenaAllocator, first: usize, end: usize) !void {
    const keep = worker.slab.allocator();
    const contract = worker.plan[first].contract;
    const tallies = worker.tallies[first..end];
    if (contract.unlinked) return settleAll(keep, tallies, .unsupported, "bytecode needs library linking");

    var engine = try engine_mod.Engine(jit).init(worker.gpa);
    defer engine.deinit();
    defer worker.native_frames += engine.nativeFrames();
    const target = engine.deploy(contract.creation) catch |err| switch (err) {
        error.DeploymentFailed => return settleAll(keep, tallies, .fail, "test contract deployment failed"),
    };
    worker.setup_execs += 1;
    if (contract.find("setUp")) |setup| {
        const exec = engine.transact(engine_mod.default_sender, target, &setup.selector);
        worker.setup_execs += 1;
        if (exec.outcome != .pass) {
            const reason = try std.fmt.allocPrint(keep, "setUp failed: {s}", .{exec.reason});
            defer keep.free(reason);
            const status: campaign.Status = if (exec.outcome == .unsupported) .unsupported else .fail;
            return settleAll(keep, tallies, status, reason);
        }
    }

    var hints: [engine_mod.max_senders + 2]u256 = undefined;
    hints[0] = target.toU256();
    hints[1] = engine_mod.default_sender.toU256();
    for (hints[2..], 0..) |*hint, index| hint.* = engine_mod.senderAddress(index).toU256();
    var actions: ?[]const invariant.Action = null;
    defer if (actions) |list| keep.free(list);
    for (worker.plan[first..end], tallies, first..) |entry, *tally, slot| {
        if (entry.function.unsupported_type) |type_name| {
            const reason = try std.fmt.allocPrint(keep, "unsupported parameter type {s}", .{type_name});
            defer keep.free(reason);
            try tally.settle(keep, .unsupported, reason, "");
            continue;
        }
        var prng = std.Random.DefaultPrng.init(campaign.streamSeed(worker.options.seed, worker.index, slot));
        const job = fuzz.Job{
            .target = target,
            .function = entry.function,
            .share = 0,
            .rng = prng.random(),
            .scratch = scratch,
            .keep = keep,
            .options = worker.options,
            .hints = &hints,
        };
        try runEntry(&engine, worker, job, &actions, tally);
    }
}

fn runEntry(
    engine: anytype,
    worker: *Worker,
    base: fuzz.Job,
    actions: *?[]const invariant.Action,
    tally: *campaign.Tally,
) !void {
    var job = base;
    const options = worker.options;
    switch (job.function.kind) {
        // A test without inputs is deterministic: one worker runs it once.
        .unit => if (worker.index == 0) try fuzz.runUnit(engine, job, tally),
        .fuzz => {
            job.share = campaign.share(options.fuzz_runs, options.threads, worker.index);
            try fuzz.run(engine, job, tally);
        },
        .invariant => {
            job.share = campaign.share(options.invariant_runs, options.threads, worker.index);
            if (actions.* == null) {
                actions.* = try invariant.discover(engine, job.keep, worker.project.contracts, job.target);
            }
            try invariant.run(engine, .{ .base = job, .actions = actions.*.? }, tally);
        },
        .setup, .other => return error.NotATest,
    }
}

fn settleAll(keep: std.mem.Allocator, tallies: []campaign.Tally, status: campaign.Status, reason: []const u8) !void {
    for (tallies) |*tally| try tally.settle(keep, status, reason, "");
}
