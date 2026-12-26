//! Generates a workload once and runs it on several engines. Every engine starts from the same
//! state and runs the same batches; its receipts and its final state must equal those of the
//! one-thread CPU reference, which in turn must match the model of the generator.
const std = @import("std");
const gpu = @import("gpu");
const bench_engine = @import("bench_engine.zig");
const Lock = @import("bench_lock.zig").Lock;
const workloads = gpu.workloads;
const types = gpu.types;
const Kind = bench_engine.Kind;
const Lap = bench_engine.Lap;

/// Receipts of measured batches stay in memory until the last batch ran, up to this many bytes.
/// Above it they are checked between the batches, and `Result.gaps` is set.
const keep_limit: usize = 6 << 30;

pub const Case = struct {
    workload: *const workloads.Workload,
    options: workloads.Options,
    fork: types.Fork,
    warmup: u32,
    threads: u32,
    tuning: bench_engine.Tuning = .{},
    /// Directory of the lock files, see bench_lock.zig.
    lock: ?[]const u8 = null,
};

pub const Result = struct {
    kind: Kind,
    threads: u32,
    /// Batches in progress at the same time.
    depth: u32 = 1,
    /// Measured batches, without the warm-up.
    laps: []Lap,
    /// The CPU checked receipts between the batches, so the GPU was idle in between.
    gaps: bool = false,
};

/// All measured transactions with the same label.
pub const Part = struct { count: u64 = 0, gas: u64 = 0 };

/// What the measured transactions cost, from the receipts of the reference.
pub const Profile = struct {
    parts: std.array_hash_map.String(Part) = .empty,
    count: u64 = 0,
    gas: u64 = 0,
    /// Transactions that use at most 21,000, 50,000 and 200,000 gas.
    transfers: u64 = 0,
    small: u64 = 0,
    medium: u64 = 0,

    fn add(self: *Profile, a: std.mem.Allocator, labels: []const []const u8, receipts: []const types.Receipt) !void {
        for (labels, receipts) |label, receipt| {
            const part = try self.parts.getOrPutValue(a, label, .{});
            part.value_ptr.count += 1;
            part.value_ptr.gas += receipt.gas_used;
            self.gas += receipt.gas_used;
            self.transfers += @intFromBool(receipt.gas_used <= 21_000);
            self.small += @intFromBool(receipt.gas_used <= 50_000);
            self.medium += @intFromBool(receipt.gas_used <= 200_000);
        }
        self.count += labels.len;
    }

    /// Share of all measured transactions, 0 to 100.
    pub fn percent(self: *const Profile, count: u64) f64 {
        return 100 * @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(@max(self.count, 1)));
    }

    pub fn gasPerTx(self: *const Profile) u64 {
        return self.gas / @max(self.count, 1);
    }
};

/// Everything that is generated or computed once per case.
pub const Plan = struct {
    case: Case,
    arena: *std.heap.ArenaAllocator,
    generator: workloads.Generator,
    before: []types.Account,
    batches: []workloads.Batch,
    setup: bench_engine.Setup,
    /// One digest per receipt, from the reference.
    digests: [][]u64,
    after: []types.Account = &.{},
    receipt_bytes: usize = 0,
    /// Serial CPU time, measured while the reference ran.
    serial: []Lap,
    profile: Profile = .{},
    /// Dependencies in the first measured batch under both rules.
    exact: workloads.shape.Shape = .{},
    commuting: workloads.shape.Shape = .{},

    pub fn init(gpa: std.mem.Allocator, case: Case) !Plan {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var generator: workloads.Generator = try .init(gpa, case.workload, case.options);
        errdefer generator.deinit();
        const before = try generator.accounts(a);
        const batches = try a.alloc(workloads.Batch, case.options.batches);
        var data: usize = 0;
        for (batches, 0..) |*batch, i| {
            generator.tracing = i == case.warmup;
            batch.* = try generator.next(a);
            var bytes: usize = 256;
            for (batch.txs.items) |tx| bytes += std.mem.alignForward(usize, tx.data.len + 40, 4);
            data = @max(data, bytes);
        }
        return .{
            .case = case,
            .arena = arena,
            .before = before,
            .batches = batches,
            .setup = try sizes(case, &generator, data),
            .digests = try a.alloc([]u64, batches.len),
            .serial = try a.alloc(Lap, batches.len),
            .generator = generator,
        };
    }

    pub fn deinit(self: *Plan) void {
        const gpa = self.arena.child_allocator;
        self.generator.deinit();
        self.arena.deinit();
        gpa.destroy(self.arena);
        self.* = undefined;
    }
};

/// Table sizes for the state after the last batch.
fn sizes(case: Case, generator: *const workloads.Generator, data: usize) !bench_engine.Setup {
    const w = generator.world;
    var slots: usize = 0;
    for (w.contracts.values()) |contract| slots += contract.storage.count();
    return .{
        .fork = case.fork,
        .txs = case.options.txs,
        .data_bytes = std.math.cast(u32, data) orelse return error.TooMuchCalldata,
        .accounts = @intCast(w.users.len + w.contracts.count() + w.fresh_count + 1),
        .slots = @intCast(slots + 1),
        .threads = case.threads,
        .seed = @truncate(case.options.seed),
        .tuning = case.tuning,
    };
}

/// Runs the reference and checks it against the generator. Writes what is wrong to `out`.
pub fn judge(gpa: std.mem.Allocator, io: std.Io, plan: *Plan, out: *std.Io.Writer) !void {
    const name = plan.case.workload.name;
    const a = plan.arena.allocator();
    var engine: bench_engine.Engine = try .init(gpa, .serial, plan.setup);
    defer engine.deinit();
    try engine.load(plan.before);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var ether = workloads.post.etherTotal(plan.before);
    for (plan.batches, plan.digests, plan.serial, 0..) |*batch, *digests, *lap, index| {
        _ = scratch.reset(.retain_capacity);
        const run = try engine.run(scratch.allocator(), io, batch);
        plan.receipt_bytes = @max(plan.receipt_bytes, scratch.queryCapacity());
        if (workloads.post.classes(batch.expect.items, run.receipts)) |found| {
            const label = batch.labels.items[@intCast(found.key)];
            try out.print("{s}: batch {d}, {s}: {f}\n", .{ name, index, label, found });
            return error.WorkloadFailed;
        }
        ether -= workloads.post.burned(batch.block, run.receipts);
        digests.* = try a.alloc(u64, run.receipts.len);
        for (digests.*, run.receipts) |*digest, *receipt| digest.* = fingerprint(receipt);
        lap.* = run.lap;
        if (index >= plan.case.warmup) try plan.profile.add(a, batch.labels.items, run.receipts);
        if (index == plan.case.warmup) try shapes(gpa, plan, batch, run.receipts);
    }
    plan.after = try engine.dump(a);
    if (workloads.post.etherTotal(plan.after) != ether) {
        try out.print("{s}: ether is not conserved\n", .{name});
        return error.WorkloadFailed;
    }
    if (try plan.generator.check(plan.after)) |found| {
        try out.print("{s}: post-state: {f}\n", .{ name, found });
        return error.WorkloadFailed;
    }
}

fn shapes(gpa: std.mem.Allocator, plan: *Plan, batch: *const workloads.Batch, receipts: []const types.Receipt) !void {
    const gas = try plan.arena.allocator().alloc(u64, receipts.len);
    for (gas, receipts) |*cost, receipt| cost.* = receipt.gas_used;
    plan.exact = try workloads.shape.analyze(gpa, batch.txs.items, &batch.trace, gas, .exact);
    plan.commuting = try workloads.shape.analyze(gpa, batch.txs.items, &batch.trace, gas, .commuting);
}

/// An engine and how many batches it has in progress at the same time.
pub const Method = struct { kind: Kind, depth: u32 = 1 };

/// Runs all batches on one engine and compares it with the reference. Fails with `error.Mismatch`
/// after writing the first differences to `out`; no lap of such a run is reported.
pub fn measure(gpa: std.mem.Allocator, io: std.Io, plan: *Plan, method: Method, out: *std.Io.Writer) !Result {
    const kind = method.kind;
    const a = plan.arena.allocator();
    const threads = if (kind.metal() or kind == .serial or kind == .@"serial-jit") 1 else plan.case.threads;
    if (kind == .serial) return .{ .kind = kind, .threads = 1, .laps = plan.serial[plan.case.warmup..] };
    var engine: bench_engine.Engine = try .init(gpa, kind, plan.setup);
    defer engine.deinit();
    errdefer if (engine.failure().len > 0) out.print("{t}: {s}\n", .{ kind, engine.failure() }) catch |e| {
        std.log.err("cannot write the report: {t}", .{e});
    };
    try engine.load(plan.before);

    // Receipts go to memory that was touched before, so page faults are not part of a lap.
    const room = plan.receipt_bytes + plan.receipt_bytes / 4 + (1 << 20);
    const gaps = room * plan.batches.len > keep_limit;
    if (gaps and method.depth > 1) return error.ReceiptsDoNotFit;
    const slab = try gpa.alloc(u8, if (gaps) room else room * plan.batches.len);
    defer gpa.free(slab);
    @memset(slab, 0xaa);
    var memory: std.heap.FixedBufferAllocator = .init(slab);
    const laps = try a.alloc(Lap, plan.batches.len);
    const kept = try a.alloc([]types.Receipt, plan.batches.len);
    const path = if (kind.metal()) plan.case.lock else null;
    var lock: ?Lock = if (path) |dir| try .acquire(io, dir) else null;
    errdefer if (lock) |*held| held.release() catch |e| std.log.err("cannot release the GPU: {t}", .{e});
    if (method.depth > 1) {
        try bench_engine.stream(&engine.metal, memory.allocator(), io, plan.batches, method.depth, laps, kept);
    } else for (plan.batches, laps, kept, 0..) |*batch, *lap, *receipts, index| {
        if (gaps) memory.reset();
        const run = try engine.run(memory.allocator(), io, batch);
        lap.* = run.lap;
        receipts.* = run.receipts;
        if (gaps) try compare(plan, kind, index, run.receipts, out);
    }
    if (lock) |*held| {
        defer lock = null;
        try held.release();
    }
    if (!gaps) for (kept, 0..) |receipts, index| try compare(plan, kind, index, receipts, out);
    try compareState(gpa, plan, kind, &engine, out);
    return .{
        .kind = kind,
        .threads = threads,
        .depth = method.depth,
        .laps = laps[plan.case.warmup..],
        .gaps = gaps,
    };
}

fn compare(plan: *const Plan, kind: Kind, index: usize, receipts: []const types.Receipt, out: *std.Io.Writer) !void {
    const want = plan.digests[index];
    if (want.len != receipts.len) return error.Mismatch;
    for (want, receipts, 0..) |digest, *receipt, tx| {
        if (digest == fingerprint(receipt)) continue;
        const batch = plan.batches[index];
        try out.print("{s} on {t}: batch {d}, transaction {d} ({s}) differs from the reference:\n", .{
            plan.case.workload.name, kind, index, tx, batch.labels.items[tx],
        });
        try out.print("  got status {d}, gas {d}, refund {d}, {d} logs, {d} output bytes\n", .{
            @backingInt(receipt.status), receipt.gas_used, receipt.gas_refund, receipt.logs.len, receipt.output.len,
        });
        return error.Mismatch;
    }
}

fn compareState(
    gpa: std.mem.Allocator,
    plan: *const Plan,
    kind: Kind,
    engine: *bench_engine.Engine,
    out: *std.Io.Writer,
) !void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const state = try engine.dump(scratch.allocator());
    var report: gpu.diff.Report = .{};
    gpu.diff.compareStates(&report, plan.after, state);
    if (report.equal()) return;
    try out.print("{s} on {t}: the post-state differs from the reference\n{f}\n", .{
        plan.case.workload.name, kind, &report,
    });
    return error.Mismatch;
}

/// Digest of everything a receipt says except the exact reason of a halt or a rejection, which
/// Guillotine does not always expose.
fn fingerprint(receipt: *const types.Receipt) u64 {
    var h: std.hash.Wyhash = .init(0);
    const head = [_]u64{
        @backingInt(receipt.status.class()), receipt.gas_used,
        receipt.gas_refund,                  receipt.output.len,
        receipt.logs.len,                    @intFromBool(receipt.created != null),
    };
    h.update(std.mem.asBytes(&head));
    h.update(receipt.output);
    if (receipt.created) |address| h.update(&address);
    for (receipt.logs) |log| {
        const sizes_of_log = [_]u64{ log.topics.len, log.data.len };
        h.update(std.mem.asBytes(&sizes_of_log));
        h.update(&log.address);
        h.update(std.mem.sliceAsBytes(log.topics));
        h.update(log.data);
    }
    return h.final();
}
