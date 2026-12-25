//! One interface over the GPU engine and the CPU executors of `gpu.ref`.
const std = @import("std");
const gpu = @import("gpu");
const types = gpu.types;
const threadTime = @import("bench_host.zig").threadTime;
const Batch = gpu.workloads.Batch;

pub const Kind = enum {
    gpu,
    @"gpu-jit",
    serial,
    @"serial-jit",
    parallel,
    @"parallel-jit",
    shards,
    @"shards-jit",

    pub fn metal(self: Kind) bool {
        return self == .gpu or self == .@"gpu-jit";
    }

    pub fn reference(self: Kind) ?gpu.ref.Kind {
        return switch (self) {
            .gpu, .@"gpu-jit" => null,
            .serial => .serial,
            .@"serial-jit" => .serial_jit,
            .parallel => .parallel,
            .@"parallel-jit" => .parallel_jit,
            .shards => .shards,
            .@"shards-jit" => .shards_jit,
        };
    }

    /// What runs, in one line.
    pub fn describe(self: Kind) []const u8 {
        if (self.reference()) |kind| return gpu.ref.describe(kind);
        return if (self == .gpu) "Metal, interpreter kernel" else "Metal, compiled contracts, interpreter for the rest";
    }
};

/// Settings of the GPU engine that a measurement can change.
pub const Tuning = struct {
    /// Host threads for encoding, grouping and decoding; 0 leaves it to the engine.
    host_threads: u32 = 0,
    /// Lanes of the smallest lane class; 0 leaves it to the engine.
    lanes: u32 = 0,
    /// Time the execution kernels apart from the settle kernels.
    split: bool = false,
};

/// Sizes that an engine has to know before it starts.
pub const Setup = struct {
    fork: types.Fork,
    /// Largest batch.
    txs: u32,
    /// Largest calldata arena, padding included.
    data_bytes: u32,
    /// Accounts and slots that exist after the last batch.
    accounts: u32,
    slots: u32,
    threads: u32,
    seed: u32,
    tuning: Tuning,
};

/// Cost of one batch.
pub const Lap = struct {
    /// Wall time from transactions in the caller's memory to decoded receipts and committed state. With
    /// several batches in progress: the time since the result of the batch before.
    total_ns: u64 = 0,
    /// CPU engines: validation, execution and settlement without converting transactions and receipts
    /// between the types of this tool and those of Guillotine. The GPU engine has no such discount.
    pure_ns: u64 = 0,
    /// One-thread CPU engines: processor time of the whole call, conversions included.
    cpu_ns: u64 = 0,
    encode_ns: u64 = 0,
    execute_ns: u64 = 0,
    decode_ns: u64 = 0,
    /// Command buffers on the GPU timeline, and the part of the execution kernels when it was measured.
    device_ns: u64 = 0,
    kernel_ns: u64 = 0,
    /// Host time inside `execute`: grouping, waiting for the device, work after the last wait.
    group_ns: u64 = 0,
    wait_ns: u64 = 0,
    settle_ns: u64 = 0,
    gas: u64 = 0,
    /// Opcodes that the GPU executed for the final receipts.
    steps: u64 = 0,
    rounds: u64 = 0,
    groups: u64 = 0,
    conflicts: u64 = 0,
    /// Groups that ran again with more room, and command buffers.
    retries: u64 = 0,
    launches: u64 = 0,
    interpreted: u64 = 0,
    compiled: u64 = 0,
    bytes_in: u64 = 0,
    bytes_out: u64 = 0,

    /// The time that rates are computed from: everything on the GPU side, the discounted time on
    /// the CPU side, so that glue code never makes the CPU look slow.
    pub fn charged(self: Lap) u64 {
        if (self.pure_ns == 0) return self.total_ns;
        return if (self.cpu_ns != 0) @min(self.pure_ns, self.cpu_ns) else self.pure_ns;
    }
};

pub const Run = struct { receipts: []types.Receipt, lap: Lap };

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

/// A CPU executor. `single`: the calling thread does all the work.
const Reference = struct { reference: gpu.ref.Reference, single: bool };

pub const Engine = union(enum) {
    cpu: Reference,
    metal: gpu.engine.Engine,

    pub fn init(gpa: std.mem.Allocator, kind: Kind, setup: Setup) !Engine {
        if (kind.reference()) |reference| {
            const single = reference == .serial or reference == .serial_jit;
            const options: gpu.ref.Options = .{ .kind = reference, .threads = setup.threads };
            return .{ .cpu = .{ .reference = try .open(gpa, setup.fork, options), .single = single } };
        }
        var options: gpu.engine.Options = .{
            .fork = setup.fork,
            .accounts = setup.accounts,
            .slots = setup.slots,
            .max_txs = setup.txs,
            .data_bytes = setup.data_bytes,
            .tier = if (kind == .gpu) .interpreter else .compiled,
            .seed = setup.seed,
            .threads = setup.tuning.host_threads,
            .profile = setup.tuning.split,
        };
        if (setup.tuning.lanes != 0) options.classes[0].lanes = setup.tuning.lanes;
        return .{ .metal = try .init(gpa, options) };
    }

    pub fn deinit(self: *Engine) void {
        switch (self.*) {
            .cpu => |*engine| engine.reference.deinit(),
            .metal => |*engine| engine.deinit(),
        }
    }

    pub fn load(self: *Engine, accounts: []const types.Account) !void {
        switch (self.*) {
            .cpu => |*engine| try engine.reference.load(accounts),
            .metal => |*engine| try engine.load(accounts),
        }
    }

    pub fn dump(self: *Engine, arena: std.mem.Allocator) ![]types.Account {
        return switch (self.*) {
            .cpu => |*engine| try engine.reference.dump(arena),
            .metal => |*engine| try engine.dump(arena),
        };
    }

    /// Runs a batch and times it. The receipts live in `arena`.
    pub fn run(self: *Engine, arena: std.mem.Allocator, io: std.Io, batch: *const Batch) !Run {
        return switch (self.*) {
            .cpu => |*engine| runCpu(&engine.reference, engine.single, arena, io, batch),
            .metal => |*engine| runMetal(engine, arena, io, batch),
        };
    }

    /// Why the last call failed, as far as the engine tells.
    pub fn failure(self: *Engine) []const u8 {
        return switch (self.*) {
            .cpu => |*engine| engine.reference.failure,
            .metal => |*engine| engine.diagnostics(),
        };
    }
};

fn runCpu(
    engine: *gpu.ref.Reference,
    single: bool,
    arena: std.mem.Allocator,
    io: std.Io,
    batch: *const Batch,
) !Run {
    const work = threadTime();
    const start = now(io);
    const receipts = try engine.execute(arena, batch.txs.items, batch.block);
    const end = now(io);
    return .{ .receipts = receipts, .lap = .{
        .total_ns = end - start,
        .pure_ns = engine.last_ns,
        .cpu_ns = if (single) threadTime() - work else 0,
        .execute_ns = engine.last_ns,
        .gas = engine.stats.gas,
        .rounds = 1,
        .conflicts = engine.stats.reexecutions,
    } };
}

fn runMetal(engine: *gpu.engine.Engine, arena: std.mem.Allocator, io: std.Io, batch: *const Batch) !Run {
    const start = now(io);
    const input = try engine.encode(batch.txs.items);
    const encoded = now(io);
    const outcome = try engine.execute(input, batch.block);
    const executed = now(io);
    const receipts = try engine.receipts(arena, outcome);
    const end = now(io);
    var lap = try measured(outcome);
    lap.total_ns = end - start;
    lap.encode_ns = encoded - start;
    lap.execute_ns = executed - encoded;
    lap.decode_ns = end - executed;
    return .{ .receipts = receipts, .lap = lap };
}

fn measured(outcome: gpu.engine.Outcome) !Lap {
    const stats = switch (outcome) {
        .committed => |stats| stats,
        .refused => |refusal| {
            std.log.err("the engine refused transaction {d}: {t}, detail {d}", .{
                refusal.tx, refusal.status, refusal.detail,
            });
            return error.BatchRefused;
        },
    };
    return .{
        .device_ns = stats.gpu_ns,
        .kernel_ns = stats.exec_ns,
        .group_ns = stats.group_ns,
        .wait_ns = stats.wait_ns,
        .settle_ns = stats.settle_ns,
        .gas = stats.gas,
        .steps = stats.steps,
        .rounds = stats.rounds,
        .groups = stats.groups,
        .conflicts = stats.conflicts,
        .retries = stats.retries,
        .launches = stats.launches,
        .interpreted = stats.interpreted,
        .compiled = stats.compiled,
        .bytes_in = stats.bytes_in,
        .bytes_out = stats.bytes_out,
    };
}

/// Runs all batches with up to `depth` of them in progress: while the device executes one batch, the host
/// decodes the receipts of the one before and encodes the next. The batches still take effect in order.
pub fn stream(
    engine: *gpu.engine.Engine,
    arena: std.mem.Allocator,
    io: std.Io,
    batches: []const Batch,
    depth: u32,
    laps: []Lap,
    receipts: [][]types.Receipt,
) !void {
    const encode_ns = try arena.alloc(u64, batches.len);
    var sent: usize = 0;
    var last = now(io);
    for (laps, receipts, 0..) |*lap, *out, done| {
        while (sent < @min(batches.len, done + depth)) : (sent += 1) {
            const start = now(io);
            const input = try engine.encode(batches[sent].txs.items);
            encode_ns[sent] = now(io) - start;
            try engine.submit(input, batches[sent].block);
        }
        const waiting = now(io);
        const outcome = try engine.finish();
        const finished = now(io);
        out.* = try engine.receipts(arena, outcome);
        const end = now(io);
        lap.* = try measured(outcome);
        lap.total_ns = end - last;
        lap.encode_ns = encode_ns[done];
        lap.execute_ns = finished - waiting;
        lap.decode_ns = end - finished;
        last = end;
    }
}
