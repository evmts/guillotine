//! Differential fuzzer: generated batches run on the GPU engine and on the sequential CPU reference,
//! receipts and the whole state are compared, and a failing case is reduced and printed as test data.
const std = @import("std");
const gpu = @import("gpu");
const cli = @import("cli.zig");

const Allocator = std.mem.Allocator;
const types = gpu.types;
const fuzz = gpu.fuzz;
const subject = fuzz.subject;

const usage =
    \\guillotine-gpu-fuzz [options]
    \\  --help           show this help and exit
    \\  --seed N         first seed (default 1). A seed and the options below always give the same case
    \\  --count N        positive number of cases (default 1000)
    \\  --seconds N      stop after N seconds
    \\  --fork NAME      cancun, prague or osaka (default: taken from the seed)
    \\  --profile NAME   mixed, conflict, program, transfer or create (default: taken from the seed)
    \\  --engine NAME    interpreter, compiled or reference (the CPU judge itself, default interpreter)
    \\  --limits NAME    normal, or tight for very small lanes (default normal)
    \\  --threads N      threads, each with its own engine (default 1)
    \\  --failures N     stop after N failures, at least 1 (default 1)
    \\  --tries N        questions that the shrinker may ask, 0 prints the case as it is (default 3000)
    \\  --show           print the case of --seed and do not run it
    \\
;

const Options = struct {
    seed: u64 = 1,
    count: u64 = 1000,
    seconds: u64 = 0,
    fork: ?types.Fork = null,
    profile: ?fuzz.batch.Profile = null,
    engine: subject.Name = .interpreter,
    limits: subject.Limits = .normal,
    threads: u32 = 1,
    failures: u64 = 1,
    tries: u32 = 3000,
    show: bool = false,
};

/// Null when the arguments are wrong.
fn parse(args: []const [:0]const u8) ?Options {
    var out: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--show")) {
            out.show = true;
            continue;
        }
        i += 1;
        if (i == args.len or !std.mem.startsWith(u8, args[i - 1], "--")) return null;
        if (!(option(&out, args[i - 1][2..], args[i]) catch false)) return null;
    }
    if (out.threads == 0 or out.count == 0 or out.failures == 0) return null;
    if (out.seconds > std.math.maxInt(u64) / std.time.ms_per_s) return null;
    return out;
}

/// Sets the field with this name. False when there is none.
fn option(out: *Options, name: []const u8, text: []const u8) !bool {
    inline for (comptime std.meta.fieldNames(Options)) |field| {
        if (std.mem.eql(u8, field, name)) {
            const Field = @FieldType(Options, field);
            const Value = switch (@typeInfo(Field)) {
                .optional => |o| o.child,
                else => Field,
            };
            @field(out, field) = switch (@typeInfo(Value)) {
                .int => try std.fmt.parseInt(Value, text, 0),
                .@"enum" => std.meta.stringToEnum(Value, text) orelse return false,
                else => return false,
            };
            return true;
        }
    }
    return false;
}

const Run = struct {
    io: std.Io,
    gpa: Allocator,
    options: Options,
    started: i64,
    next: std.atomic.Value(u64) = .init(0),
    failures: std.atomic.Value(u64) = .init(0),
    lock: std.Io.Mutex = .init,
    /// One engine starts at a time: the first one of a fork compiles the kernels, the others find them
    /// in the cache of the system.
    starting: std.Io.Mutex = .init,

    fn elapsed(self: *Run) u64 {
        return @intCast(@max(std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.started, 1));
    }

    fn say(self: *Run, text: []const u8) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        try std.Io.File.stdout().writeStreamingAll(self.io, text);
    }

    /// The next seed, or null at the end of the run.
    fn take(self: *Run) ?u64 {
        const o = &self.options;
        if (self.failures.load(.monotonic) >= o.failures) return null;
        if (o.seconds > 0 and self.elapsed() >= o.seconds * std.time.ms_per_s) return null;
        const n = self.next.fetchAdd(1, .monotonic);
        return if (n < o.count) o.seed +% n else null;
    }

    fn forkOf(self: *const Run, seed: u64) types.Fork {
        const forks = [_]types.Fork{ .osaka, .prague, .osaka, .cancun };
        return self.options.fork orelse forks[seed % forks.len];
    }
};

/// How a case fails. A reduced case must fail in the same way.
const Fault = union(enum) {
    check: fuzz.check.Failure,
    /// The engine returned an error.
    failure: anyerror,
    /// The reference stopped with an error of this name.
    reference: []const u8,

    fn like(self: Fault, other: Fault) bool {
        return switch (self) {
            .failure => |err| other == .failure and other.failure == err,
            .reference => |name| other == .reference and std.mem.eql(u8, other.reference, name),
            .check => |a| other == .check and a.kind == other.check.kind and field(a) == field(other.check),
        };
    }

    fn field(failure: fuzz.check.Failure) ?gpu.diff.Field {
        return if (failure.report.first()) |difference| difference.field else null;
    }
};

const Worker = struct {
    run: *Run,
    engines: [3]?subject.Owned = @splat(null),
    judges: [3]?gpu.ref.Reference = @splat(null),
    stats: fuzz.check.Stats = .{},
    totals: subject.Totals = .{},
    cases: u64 = 0,
    failure: ?anyerror = null,
    /// The fault that the shrinker keeps, and the fork it runs on.
    wanted: ?Fault = null,

    pub fn start(self: *Worker) !std.Thread {
        return std.Thread.spawn(.{}, Worker.main, .{self});
    }

    fn main(self: *Worker) void {
        self.loop() catch |err| {
            self.failure = err;
        };
    }

    /// Destroys the engines and keeps their totals.
    pub fn close(self: *Worker) void {
        for (&self.engines, &self.judges) |*engine, *judge| {
            if (engine.*) |*owned| {
                self.totals.add(owned.totals());
                owned.deinit();
                engine.* = null;
            }
            if (judge.*) |*reference| reference.deinit();
            judge.* = null;
        }
    }

    fn loop(self: *Worker) !void {
        var arena: std.heap.ArenaAllocator = .init(self.run.gpa);
        defer arena.deinit();
        while (self.run.take()) |seed| {
            try self.one(arena.allocator(), seed);
            self.cases += 1;
            _ = arena.reset(.{ .retain_with_limit = 64 << 20 });
        }
    }

    fn one(self: *Worker, arena: Allocator, seed: u64) !void {
        const options: fuzz.batch.Options = .{ .fork = self.run.forkOf(seed), .profile = self.run.options.profile };
        const item = try fuzz.batch.generate(arena, seed, options);
        const fault = try self.attempt(arena, item, &self.stats) orelse return;
        _ = self.run.failures.fetchAdd(1, .monotonic);
        try self.report(arena, item, fault, "found");
        if (self.run.options.tries == 0) return self.show(arena, item, seed);
        self.wanted = fault;
        const question: fuzz.shrink.Question = .{ .context = self, .fails = &fails };
        const small = try fuzz.shrink.shrink(arena, item, question, self.run.options.tries);
        var ignored: fuzz.check.Stats = .{};
        if (try self.attempt(arena, small, &ignored)) |same| try self.report(arena, small, same, "reduced");
        try self.show(arena, small, seed);
    }

    fn fails(context: *anyopaque, item: fuzz.case.Case) anyerror!bool {
        const self: *Worker = @ptrCast(@alignCast(context));
        var scratch: std.heap.ArenaAllocator = .init(self.run.gpa);
        defer scratch.deinit();
        var ignored: fuzz.check.Stats = .{};
        const fault = try self.attempt(scratch.allocator(), item, &ignored) orelse return false;
        return self.wanted.?.like(fault);
    }

    /// Runs one case. An error of the engine is a fault of the case. The engine starts again after it.
    fn attempt(self: *Worker, arena: Allocator, item: fuzz.case.Case, stats: *fuzz.check.Stats) !?Fault {
        const at = @backingInt(item.fork);
        const judge = &self.judges[at];
        if (judge.* == null) judge.* = try .init(self.run.gpa, item.fork);
        const place = &self.engines[at];
        if (place.* == null) {
            self.run.starting.lockUncancelable(self.run.io);
            defer self.run.starting.unlock(self.run.io);
            place.* = try .open(self.run.gpa, .{
                .engine = self.run.options.engine,
                .fork = item.fork,
                .limits = self.run.options.limits,
                .seed = @truncate(self.run.options.seed),
            });
        }
        const plan = try item.plan(arena);
        const found = fuzz.check.check(arena, plan, place.*.?.subject(), &judge.*.?, stats) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.totals.add(place.*.?.totals());
            place.*.?.deinit();
            place.* = null;
            if (err != error.ReferenceFailed) return .{ .failure = err };
            const name = judge.*.?.failure;
            judge.*.?.deinit();
            judge.* = null;
            return .{ .reference = name };
        };
        return if (found) |failure| .{ .check = failure } else null;
    }

    fn report(self: *Worker, arena: Allocator, item: fuzz.case.Case, fault: Fault, title: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.print("\n// {s}: --seed {d} --count 1 --fork {t}", .{ title, item.seed, item.fork });
        if (self.run.options.profile) |profile| try w.print(" --profile {t}", .{profile});
        const o = &self.run.options;
        try w.print(" --engine {t} --limits {t}, size {d}\n", .{ o.engine, o.limits, fuzz.shrink.sizeOf(item) });
        switch (fault) {
            .failure => |err| try w.print("the engine returned error.{t}\n", .{err}),
            .reference => |name| try w.print("the reference stopped with error.{s}\n", .{name}),
            .check => |failure| try failure.format(w),
        }
        try self.run.say(out.written());
    }

    fn show(self: *Worker, arena: Allocator, item: fuzz.case.Case, seed: u64) !void {
        var out: std.Io.Writer.Allocating = .init(arena);
        const name = try std.fmt.allocPrint(arena, "seed_{d}", .{seed});
        try fuzz.print.print(&out.writer, arena, name, try item.plan(arena));
        try self.run.say(out.written());
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (cli.help(argv)) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    const options = parse(argv) orelse {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    };
    const started = std.Io.Timestamp.now(init.io, .awake).toMilliseconds();
    var run: Run = .{ .io = init.io, .gpa = init.gpa, .options = options, .started = started };
    if (options.show) {
        var worker: Worker = .{ .run = &run };
        const fork = run.forkOf(options.seed);
        const item = try fuzz.batch.generate(arena, options.seed, .{ .fork = fork, .profile = options.profile });
        try worker.show(arena, item, options.seed);
        return 0;
    }
    const workers = try arena.alloc(Worker, options.threads);
    for (workers) |*worker| worker.* = .{ .run = &run };
    const threads = try arena.alloc(std.Thread, options.threads);
    try cli.runWorkers(threads, workers);
    return summary(arena, &run, workers);
}

/// Prints the totals. The exit code is 0 only when every case ran and none failed.
fn summary(arena: Allocator, run: *Run, workers: []const Worker) !u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var total: fuzz.check.Stats = .{};
    var engine: subject.Totals = .{};
    var cases: u64 = 0;
    var bad = run.failures.load(.monotonic) > 0;
    for (workers) |*worker| {
        cases += worker.cases;
        total.add(&worker.stats);
        engine.add(worker.totals);
        const err = worker.failure orelse continue;
        bad = true;
        try w.print("a worker stopped early: {t}\n", .{err});
    }
    const ms = run.elapsed();
    try w.print("{t}: seeds {d}..{d}, {d} cases, {d} failures in {d}.{d:0>3} s\n", .{
        run.options.engine,            run.options.seed, run.options.seed +% (cases -| 1), cases,
        run.failures.load(.monotonic), ms / 1000,        ms % 1000,
    });
    try w.print("{d} batches, {d} transactions, {d} gas, {d} logs\n", .{
        total.batches, total.txs, total.gas, total.logs,
    });
    engine.requireCoverage(run.options.engine) catch {
        try out.writer.writeAll("compiled tier requested but no transaction ran on it\n");
        bad = true;
    };
    if (engine.init_ns > 0) try engine.format(w);
    for ([_][]const u64{ &total.statuses, &total.refused }, [_][]const u8{ "receipts", "refused" }) |counts, title| {
        try w.print("{s}:", .{title});
        for (counts, 0..) |n, status| {
            if (n == 0) continue;
            try w.writeAll(" ");
            try gpu.diff.writeStatus(w, @fromBackingInt(@as(u32, @intCast(status))));
            try w.print(" {d}", .{n});
        }
        try w.writeAll("\n");
    }
    try run.say(out.written());
    return if (bad or cases == 0) 1 else 0;
}

test "fuzz rejects empty campaigns and invalid timeouts" {
    try std.testing.expect(parse(&.{ "fuzz", "--count", "0" }) == null);
    try std.testing.expect(parse(&.{ "fuzz", "--failures", "0" }) == null);
    try std.testing.expect(parse(&.{ "fuzz", "--threads", "0" }) == null);
    try std.testing.expect(parse(&.{ "fuzz", "--seconds", "18446744073709552" }) == null);
    try std.testing.expect(parse(&.{ "fuzz", "--seconds", "18446744073709551" }) != null);
    try std.testing.expect(parse(&.{ "fuzz", "--seconds", "0", "--tries", "0" }) != null);
}

test "fuzz timeout validation agrees with wider millisecond arithmetic" {
    var rng = std.Random.DefaultPrng.init(0x54a1_209c);
    const random = rng.random();
    var buf: [32]u8 = undefined;
    for (0..1024) |_| {
        const seconds = random.int(u64) >> random.uintLessThan(u6, 20);
        const value = try std.mem.printSentinel(&buf, "{d}", .{seconds}, 0);
        const valid = @as(u128, seconds) * 1000 <= std.math.maxInt(u64);
        try std.testing.expectEqual(valid, parse(&.{ "fuzz", "--seconds", value }) != null);
    }
}

test "interpreted transactions alone cannot verify the compiled tier" {
    var totals: subject.Totals = .{ .interpreted = 1516 };
    try totals.requireCoverage(.interpreter);
    try totals.requireCoverage(.reference);
    try std.testing.expectError(error.NoCompiledTransactions, totals.requireCoverage(.compiled));
    totals.add(.{ .compiled = 1 });
    try totals.requireCoverage(.compiled);
}
