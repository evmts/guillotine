//! Optional synthetic quote reducer. Owns only a pipeline, an address table and compact summaries.
//! Receipts and quote bytes stay in the engine's existing buffers. No receipt allocations or copies.
const std = @import("std");
const abi = @import("abi.zig");
const device = @import("device.zig");
const engine = @import("engine.zig");

pub const width: u32 = 256;
pub const limit: u32 = 65536;
const source = @embedFile("shaders/abi.h") ++ "\n" ++ @embedFile("shaders/mev_reduce.metal");

pub const Settings = struct { count: u32, sizes: u32, step: u256, price: u256 };
pub const Winner = struct { index: usize, net: u256, output: u256, gas_cost: u256 };
pub const Ranking = struct { profitable: usize = 0, best: ?Winner = null };
pub const Result = struct { ranking: Ranking, device_ns: u64, groups: u32, fused: bool = false };

/// Internal reduction input. Nonzero counters enable the pre-receipt commit gate; extents are caps.
/// Raw construction is only for directed tests with real allocations on the reducer's device.
pub const Source = struct {
    receipts: u64,
    out: u64,
    count: u32,
    out_words: u32,
    log_words: u32,
    counters: u64 = 0,
};

pub const Part = extern struct {
    net: abi.U256,
    output: abi.U256,
    gas: abi.U256,
    index: u32,
    count: u32,
    errors: u32,
    reserved: u32,
};
const Table = extern struct { receipts: u64, out: u64, parts: u64, counters: u64 };
const Params = extern struct {
    count: u32,
    sizes: u32,
    out_words: u32,
    log_words: u32,
    step: abi.U256,
    price: abi.U256,
};
comptime {
    if (@sizeOf(Part) != 112 or @sizeOf(Params) != 80 or @sizeOf(Table) != 32)
        @compileError("quote reduction ABI changed");
}

pub const Reducer = struct {
    dev: device.Device,
    pipeline: device.Pipeline,
    table: device.Buffer,
    parts: device.Buffer,
    capacity: u32,
    generation: u64 = 0,

    /// Setup is outside search timing. The borrowed device must outlive this object.
    /// Only UnsupportedReduction permits CPU fallback; compiler and device faults propagate.
    pub fn init(dev: device.Device, capacity: u32) !Reducer {
        if (capacity == 0 or capacity > limit) return error.BadReductionSize;
        var handle = dev;
        var library = try handle.compile(source);
        defer library.deinit();
        var pipeline = try handle.pipeline(library, "quote_reduce", &.{});
        errdefer pipeline.deinit();
        if (pipeline.simd_width == 0 or width % pipeline.simd_width != 0 or pipeline.max_threads < width)
            return error.UnsupportedReduction;
        pipeline.group = width;
        var table = try handle.buffer(@sizeOf(Table));
        errdefer table.deinit();
        var parts = try handle.buffer(@as(usize, (capacity + width - 1) / width) * @sizeOf(Part));
        errdefer parts.deinit();
        return .{ .dev = dev, .pipeline = pipeline, .table = table, .parts = parts, .capacity = capacity };
    }

    pub fn deinit(self: *Reducer) void {
        self.parts.deinit();
        self.table.deinit();
        self.pipeline.deinit();
        self.* = undefined;
    }

    /// Synchronous: borrowed buffers stay live until wait returns, including on GPU failure.
    /// Raw views used by directed tests must belong to this device and describe real buffer extents.
    pub fn run(self: *Reducer, source_view: Source, settings: Settings) !Result {
        try self.validate(settings, source_view.count);
        if (source_view.receipts == 0 or source_view.out == 0 or source_view.receipts % 4 != 0 or
            source_view.out % 4 != 0 or source_view.counters % 4 != 0) return error.InvalidQuote;
        var commands = try self.dev.beginUnretained();
        self.append(&commands, source_view, settings);
        commands.commit();
        const timing = try commands.wait();
        const groups = (settings.count + width - 1) / width;
        const ranking = try fold(self.parts.slice(Part)[0..groups], settings);
        return .{ .ranking = ranking, .device_ns = timing.gpu_ns, .groups = groups };
    }

    pub fn validate(self: *const Reducer, settings: Settings, count: u32) !void {
        if (settings.count == 0 or settings.count > self.capacity or settings.count != count or
            settings.sizes == 0 or settings.sizes > 512) return error.BadReductionSize;
        if (self.generation == std.math.maxInt(u64)) return error.ReductionExhausted;
    }

    /// No fallible work after encoding starts. Caller validates first and waits before any reuse.
    fn append(self: *Reducer, commands: *device.Commands, source_view: Source, settings: Settings) void {
        self.generation += 1;
        const groups = (settings.count + width - 1) / width;
        self.table.slice(Table)[0] = .{
            .receipts = source_view.receipts,
            .out = source_view.out,
            .parts = self.parts.address,
            .counters = source_view.counters,
        };
        const params: Params = .{
            .count = settings.count,
            .sizes = settings.sizes,
            .out_words = source_view.out_words,
            .log_words = source_view.log_words,
            .step = .from(settings.step),
            .price = .from(settings.price),
        };
        commands.dispatch(self.pipeline, self.table, std.mem.asBytes(&params), groups * width);
    }

    pub fn runCommitted(self: *Reducer, evm: *const engine.Engine, outcome: engine.Outcome, settings: Settings) !Result {
        if (self.dev.state != evm.core.dev.state) return error.WrongReductionDevice;
        return self.run(try view(evm, outcome), settings);
    }
};

/// One synchronous benchmark invocation, never stored in Engine/Flight/Launcher. `take` consumes
/// completion once. A generation binds summaries to this dispatch even if other batches stay live.
pub const Request = struct {
    reducer: *Reducer,
    settings: Settings,
    io: std.Io,
    thread_time: ?*const fn () u64 = null,
    appended: bool = false,
    fused: bool = false,
    generation: u64 = 0,
    accepted: ?engine.Batch = null,
    accepted_settings: Settings = undefined,
    accepted_reducer: *Reducer = undefined,
    submitted_ns: u64 = 0,
    submitted_cpu: u64 = 0,

    pub fn reset(self: *Request) void {
        self.appended = false;
        self.fused = false;
        self.accepted = null;
        self.submitted_ns = 0;
        self.submitted_cpu = 0;
    }

    pub fn submitted(self: *Request) void {
        self.submitted_cpu = if (self.thread_time) |read| read() else 0;
        self.submitted_ns = @intCast(std.Io.Timestamp.now(self.io, .awake).toNanoseconds());
    }

    pub fn append(
        self: *Request,
        commands: *device.Commands,
        flight: *const engine.flights.Flight,
        order: engine.launching.Order,
        profile: bool,
    ) void {
        if (!eligible(flight.input.count, self.settings.count, flight.stats, flight.progress, order, profile)) return;
        self.reducer.append(commands, .{
            .receipts = flight.receipts.address,
            .out = flight.out.address,
            .count = flight.input.count,
            .out_words = flight.caps.out,
            .log_words = flight.caps.logs,
            .counters = flight.counters.address,
        }, self.settings);
        self.generation = self.reducer.generation;
        self.appended = true;
    }

    pub fn accept(self: *Request, encoded: engine.Batch, stats: engine.Stats) void {
        self.accepted = encoded;
        self.accepted_reducer = self.reducer;
        self.accepted_settings = self.settings;
        self.fused = self.appended and single(stats);
    }

    pub fn take(self: *Request, evm: *const engine.Engine, outcome: engine.Outcome) !Result {
        const encoded = self.accepted orelse return error.StaleReduction;
        defer self.accepted = null;
        if (self.reducer != self.accepted_reducer or !std.meta.eql(self.settings, self.accepted_settings))
            return error.StaleReduction;
        if (encoded.owner != evm.core or outcome != .committed or
            encoded.flight != outcome.committed.flight or encoded.number != outcome.committed.serial_number)
            return error.StaleReduction;
        const source_view = try view(evm, outcome);
        if (!self.fused) return self.reducer.run(source_view, self.settings);
        if (self.generation != self.reducer.generation) return error.StaleReduction;
        const groups = (self.settings.count + width - 1) / width;
        return .{
            .ranking = try fold(self.reducer.parts.slice(Part)[0..groups], self.settings),
            // The enclosing EVM command timer includes reduction; no separate timestamp exists.
            .device_ns = 0,
            .groups = groups,
            .fused = true,
        };
    }
};

pub fn single(stats: engine.Stats) bool {
    return stats.launches == 1 and stats.parts == 1 and stats.rounds == 1 and !stats.serial;
}

pub fn eligible(
    count: u32,
    wanted: u32,
    stats: engine.Stats,
    progress: engine.flights.Progress,
    order: engine.launching.Order,
    profile: bool,
) bool {
    return count != 0 and count == wanted and stats.launches == 0 and stats.parts == 1 and stats.rounds == 1 and
        !profile and !stats.serial and !order.xfer and order.after == null and order.flags == 0 and
        !order.resumed and order.range.first == 0 and order.range.count == count and order.runs.len != 0 and
        progress.part.mode == .parallel and progress.round == 1 and !progress.resumed and
        !progress.settle_only and progress.at == 0 and progress.repairs == 0;
}

/// At most 256 summaries. The CPU receipt ranking algorithm is intentionally unchanged.
fn fold(parts: []const Part, settings: Settings) !Ranking {
    var errors: u32 = 0;
    for (parts) |part| errors |= part.errors;
    if (errors & 1 != 0) return error.InvalidQuote;
    if (errors & 2 != 0) return error.QuoteOverflow;
    if (errors != 0) return error.InvalidReduction;
    var ranking: Ranking = .{};
    for (parts, 0..) |part, group| {
        const first = group * width;
        const count = @min(width, settings.count - first);
        if (part.reserved != 0 or part.count > count) return error.InvalidReduction;
        const net = part.net.int();
        if (part.count == 0) {
            if (part.index != abi.none or net != 0 or part.output.int() != 0 or part.gas.int() != 0)
                return error.InvalidReduction;
            continue;
        }
        if (part.index < first or part.index >= first + count or net == 0) return error.InvalidReduction;
        const input = @mulWithOverflow(settings.step, @as(u256, part.index % settings.sizes + 1));
        const cost = @addWithOverflow(input[0], part.gas.int());
        if (input[1] != 0 or cost[1] != 0) return error.QuoteOverflow;
        if (part.output.int() <= cost[0] or part.output.int() - cost[0] != net) return error.InvalidReduction;
        ranking.profitable += part.count;
        if (ranking.best == null or net > ranking.best.?.net or
            (net == ranking.best.?.net and part.index < ranking.best.?.index))
        {
            ranking.best = .{ .index = part.index, .net = net, .output = part.output.int(), .gas_cost = part.gas.int() };
        }
    }
    return ranking;
}

test "quote reduction compact summaries reject corrupt counts, sentinels and arithmetic" {
    const settings: Settings = .{ .count = 257, .sizes = 1, .step = 1, .price = 0 };
    const empty: Part = .{
        .net = .{},
        .output = .{},
        .gas = .{},
        .index = abi.none,
        .count = 0,
        .errors = 0,
        .reserved = 0,
    };
    const winner: Part = .{
        .net = .from(5),
        .output = .from(6),
        .gas = .{},
        .index = 0,
        .count = 1,
        .errors = 0,
        .reserved = 0,
    };
    var parts = [_]Part{ winner, winner };
    parts[1].index = 256;
    const rank = try fold(&parts, settings);
    try std.testing.expectEqual(@as(usize, 2), rank.profitable);
    try std.testing.expectEqual(@as(usize, 0), rank.best.?.index);
    parts[1].count = 2;
    try std.testing.expectError(error.InvalidReduction, fold(&parts, settings));
    parts[1] = empty;
    parts[1].index = 256;
    try std.testing.expectError(error.InvalidReduction, fold(&parts, settings));
    parts[1] = empty;
    parts[1].errors = 1;
    try std.testing.expectError(error.InvalidQuote, fold(&parts, settings));
    parts[1].errors = 2;
    try std.testing.expectError(error.QuoteOverflow, fold(&parts, settings));
    parts[1].errors = 4;
    try std.testing.expectError(error.InvalidReduction, fold(&parts, settings));
    parts[1] = empty;
    parts[0].output = .from(5);
    try std.testing.expectError(error.InvalidReduction, fold(&parts, settings));
    parts[0] = winner;
    parts[0].gas = .from(std.math.maxInt(u256));
    try std.testing.expectError(error.QuoteOverflow, fold(&parts, settings));
}

/// Internal checked view, only after synchronous completion on an idle engine.
pub fn view(self: *const engine.Engine, outcome: engine.Outcome) !Source {
    const core = self.core;
    if (core.failed) return error.EngineFailed;
    if (core.queue.items.len != 0) return error.BatchesInProgress;
    const stats = switch (outcome) {
        .committed => |stats| stats,
        .refused => return error.BatchRefused,
    };
    if (stats.flight >= core.flights.len) return error.StaleBatch;
    const flight = core.flights[stats.flight] orelse return error.StaleBatch;
    if (flight.number != stats.serial_number) return error.StaleBatch;
    if (flight.phase != .finished) return error.StaleBatch;
    const n = flight.count();
    if (flight.reject != null or n.committed != 1) return error.BatchRefused;
    if (n.out > flight.caps.out or n.log > flight.caps.logs or
        @as(u64, n.out) * 4 > flight.out.len or @as(u64, n.log) * 4 > flight.logs.len or
        @as(u64, flight.input.count) * @sizeOf(abi.Receipt) > flight.receipts.len)
        return error.CorruptReceipt;
    return .{
        .receipts = flight.receipts.address,
        .out = flight.out.address,
        .count = flight.input.count,
        .out_words = n.out,
        .log_words = n.log,
    };
}
