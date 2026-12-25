//! Runs the official Ethereum state tests (scripts/fetch-eest-fixtures.sh) on the GPU engine. Every
//! variant is a batch of one transaction with its own pre-state and block.
const std = @import("std");
const gpu = @import("gpu");
const cli = @import("cli.zig");

const Allocator = std.mem.Allocator;
const types = gpu.types;
const eest = gpu.fuzz.eest;
const subject = gpu.fuzz.subject;

const usage =
    \\guillotine-gpu-eest [options]
    \\  --help           show this help and exit
    \\  --fixtures DIR   state_tests directory (default .cache/eest-fixtures/current/fixtures/state_tests)
    \\  --fork NAME      cancun, prague or osaka (default all)
    \\  --filter TEXT    only tests whose name contains TEXT
    \\  --engine NAME    interpreter, compiled or reference (the CPU judge itself, default interpreter)
    \\  --threads N      threads, each with its own engines (default 4)
    \\  --part I/N       only every Nth file, starting with file I
    \\  --failures N     print at most N failures (default 20)
    \\  --refused        print the name of every refused case
    \\  --explain        run failed cases on the CPU reference too and compare the receipts
    \\
;

const Options = struct {
    fixtures: []const u8 = ".cache/eest-fixtures/current/fixtures/state_tests",
    fork: ?types.Fork = null,
    filter: []const u8 = "",
    engine: subject.Name = .interpreter,
    threads: u32 = 4,
    part: usize = 0,
    parts: usize = 1,
    failures: u64 = 20,
    refused: bool = false,
    explain: bool = false,
};

/// Null when the arguments are wrong.
fn parse(args: []const [:0]const u8) ?Options {
    var out: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const name = args[i];
        if (std.mem.eql(u8, name, "--refused")) {
            out.refused = true;
            continue;
        }
        if (std.mem.eql(u8, name, "--explain")) {
            out.explain = true;
            continue;
        }
        i += 1;
        if (i == args.len) return null;
        option(&out, name, args[i]) catch return null;
    }
    return if (out.threads == 0 or out.parts == 0 or out.part >= out.parts) null else out;
}

fn option(out: *Options, name: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, name, "--fixtures")) {
        out.fixtures = value;
    } else if (std.mem.eql(u8, name, "--fork")) {
        out.fork = std.meta.stringToEnum(types.Fork, value) orelse return error.BadValue;
    } else if (std.mem.eql(u8, name, "--filter")) {
        out.filter = value;
    } else if (std.mem.eql(u8, name, "--engine")) {
        out.engine = std.meta.stringToEnum(subject.Name, value) orelse return error.BadValue;
    } else if (std.mem.eql(u8, name, "--threads")) {
        out.threads = try std.fmt.parseInt(u32, value, 10);
    } else if (std.mem.eql(u8, name, "--failures")) {
        out.failures = try std.fmt.parseInt(u64, value, 10);
    } else if (std.mem.eql(u8, name, "--part")) {
        const slash = std.mem.indexOfScalar(u8, value, '/') orelse return error.BadValue;
        out.part = try std.fmt.parseInt(usize, value[0..slash], 10);
        out.parts = try std.fmt.parseInt(usize, value[slash + 1 ..], 10);
    } else return error.BadName;
}

const File = struct {
    path: []const u8,
    size: u64,

    fn larger(_: void, a: File, b: File) bool {
        return if (a.size != b.size) a.size > b.size else std.mem.lessThan(u8, a.path, b.path);
    }
};

/// Results for one fork.
const Summary = struct {
    cases: u64 = 0,
    /// By class of the status.
    passed: [std.enums.values(types.Class).len]u64 = @splat(0),
    /// By status << 32 | detail.
    refused: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty,
    outside: [std.enums.values(eest.case.Outside).len]u64 = @splat(0),
    failed: u64 = 0,

    fn add(self: *Summary, gpa: Allocator, other: *const Summary) !void {
        self.cases += other.cases;
        self.failed += other.failed;
        for (&self.passed, other.passed) |*sum, n| sum.* += n;
        for (&self.outside, other.outside) |*sum, n| sum.* += n;
        for (other.refused.keys(), other.refused.values()) |key, n| {
            const entry = try self.refused.getOrPutValue(gpa, key, 0);
            entry.value_ptr.* += n;
        }
    }

    fn print(self: *Summary, w: *std.Io.Writer, name: []const u8) !void {
        var passed: u64 = 0;
        for (self.passed) |n| passed += n;
        var refused: u64 = 0;
        for (self.refused.values()) |n| refused += n;
        try w.print("{s}: {d} cases, {d} passed (", .{ name, self.cases, passed });
        for (std.enums.values(types.Class)[0..4], self.passed[0..4], 0..) |class, n, i| {
            try w.print("{s}{t} {d}", .{ if (i == 0) "" else ", ", class, n });
        }
        try w.print("), {d} failed, {d} refused", .{ self.failed, refused });
        for (std.enums.values(eest.case.Outside), self.outside) |why, n| {
            if (n > 0) try w.print(", {d} outside the engine: {t}", .{ n, why });
        }
        try w.writeAll("\n");
        for (self.refused.keys(), self.refused.values()) |key, n| {
            try w.print("  refused {d}: ", .{n});
            try gpu.diff.writeStatus(w, @fromBackingInt(@as(u32, @intCast(key >> 32))));
            try w.print(" detail 0x{x}\n", .{key & 0xffff_ffff});
        }
    }
};

const Run = struct {
    io: std.Io,
    gpa: Allocator,
    options: Options,
    dir: std.Io.Dir,
    files: []const File,
    next: std.atomic.Value(usize) = .init(0),
    lock: std.Io.Mutex = .init,
    /// One engine starts at a time: the first one of a fork compiles the kernels, the others find them
    /// in the cache of the system.
    starting: std.Io.Mutex = .init,
    printed: std.atomic.Value(u64) = .init(0),

    fn say(self: *Run, comptime format: []const u8, args: anytype) !void {
        var text: std.Io.Writer.Allocating = .init(self.gpa);
        defer text.deinit();
        try text.writer.print(format, args);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        try std.Io.File.stdout().writeStreamingAll(self.io, text.written());
    }
};

const Worker = struct {
    run: *Run,
    engines: [3]?subject.Owned = @splat(null),
    judges: [3]?subject.Owned = @splat(null),
    summaries: [3]Summary = @splat(.{}),
    totals: subject.Totals = .{},
    broken: u64 = 0,
    failure: ?anyerror = null,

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
        for (&self.engines) |*one| {
            if (one.*) |*owned| {
                self.totals.add(owned.totals());
                owned.deinit();
                one.* = null;
            }
        }
        for (&self.judges) |*judge| {
            if (judge.*) |*owned| owned.deinit();
            judge.* = null;
        }
    }

    fn loop(self: *Worker) !void {
        const run = self.run;
        var arena: std.heap.ArenaAllocator = .init(run.gpa);
        defer arena.deinit();
        var scratch: std.heap.ArenaAllocator = .init(run.gpa);
        defer scratch.deinit();
        while (true) {
            const index = run.next.fetchAdd(1, .monotonic);
            if (index >= run.files.len) return;
            if (index % run.options.parts != run.options.part) continue;
            const path = run.files[index].path;
            self.file(arena.allocator(), &scratch, path) catch |err| switch (err) {
                error.BrokenFile => self.broken += 1,
                else => return err,
            };
            _ = arena.reset(.{ .retain_with_limit = 64 << 20 });
        }
    }

    fn file(self: *Worker, arena: Allocator, scratch: *std.heap.ArenaAllocator, path: []const u8) !void {
        const text = try self.run.dir.readFileAlloc(self.run.io, path, arena, .limited(256 << 20));
        const tests = eest.json.parse(arena, text) catch |err| {
            try self.run.say("BROKEN {s}: {t}\n", .{ path, err });
            return error.BrokenFile;
        };
        for (tests.map.keys(), tests.map.values()) |name, *source| {
            if (std.mem.indexOf(u8, name, self.run.options.filter) == null) continue;
            for (std.enums.values(types.Fork)) |fork| {
                if (self.run.options.fork) |only| if (only != fork) continue;
                for (source.post.of(fork)) |*post| {
                    try self.variant(scratch, path, name, source, fork, post);
                    _ = scratch.reset(.{ .retain_with_limit = 64 << 20 });
                }
            }
        }
    }

    fn variant(
        self: *Worker,
        scratch: *std.heap.ArenaAllocator,
        path: []const u8,
        name: []const u8,
        source: *const eest.json.Test,
        fork: types.Fork,
        post: *const eest.json.Post,
    ) !void {
        const arena = scratch.allocator();
        const summary = &self.summaries[@backingInt(fork)];
        summary.cases += 1;
        const item = eest.case.build(arena, source, fork, post) catch |err| {
            summary.failed += 1;
            return self.run.say("FAIL {s}\n  the case does not convert: {t}\n", .{ name, err });
        };
        const verdict = try eest.run.judge(arena, &item, try self.engine(fork));
        switch (verdict) {
            .passed => |status| summary.passed[@backingInt(status.class())] += 1,
            .outside => |why| summary.outside[@backingInt(why)] += 1,
            .refused => |refusal| {
                const key = @as(u64, @backingInt(refusal.status)) << 32 | refusal.detail;
                const entry = try summary.refused.getOrPutValue(self.run.gpa, key, 0);
                entry.value_ptr.* += 1;
                if (self.run.options.refused) try self.run.say("REFUSED {d}/0x{x} {t} {s}\n", .{
                    @backingInt(refusal.status), refusal.detail, fork, name,
                });
            },
            .failed => |text| {
                summary.failed += 1;
                if (self.run.printed.fetchAdd(1, .monotonic) >= self.run.options.failures) return;
                const at = post.indexes;
                const more = if (self.run.options.explain) try self.explain(arena, &item) else "";
                const line = "FAIL {s}\n  {s} data {d} gas {d} value {d}\n{s}{s}";
                try self.run.say(line, .{ name, path, at.data, at.gas, at.value, text, more });
            },
        }
    }

    fn engine(self: *Worker, fork: types.Fork) !gpu.fuzz.check.Subject {
        return open(self.run, &self.engines[@backingInt(fork)], self.run.options.engine, fork);
    }

    /// The difference between the engine and the CPU reference on this case.
    fn explain(self: *Worker, arena: Allocator, item: *const eest.case.Case) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        const judge = try open(self.run, &self.judges[@backingInt(item.fork)], .reference, item.fork);
        var runs: [2]gpu.diff.Execution = undefined;
        for ([_]gpu.fuzz.check.Subject{ judge, try self.engine(item.fork) }, &runs) |one, *result| {
            try one.load(one.context, item.accounts);
            result.receipts = switch (try one.execute(one.context, arena, (&item.tx)[0..1], item.block)) {
                .receipts => |receipts| receipts,
                .refused => |refusal| try arena.dupe(types.Receipt, &.{.{ .status = refusal.status }}),
            };
            result.state = try one.dump(one.context, arena);
        }
        try out.writer.writeAll("  against the CPU reference (expected):\n");
        const found = gpu.diff.compare(runs[0], runs[1]);
        if (found.equal()) try out.writer.writeAll("  equal\n") else try found.format(&out.writer);
        return out.written();
    }
};

fn open(run: *Run, place: *?subject.Owned, name: subject.Name, fork: types.Fork) !gpu.fuzz.check.Subject {
    if (place.* == null) {
        run.starting.lockUncancelable(run.io);
        defer run.starting.unlock(run.io);
        place.* = try .open(run.gpa, .{
            .engine = name,
            .fork = fork,
            .limits = .single,
            .accounts = 512,
            .slots = 1024,
            .max_txs = 1,
            .data_bytes = 64 << 10,
        });
    }
    return place.*.?.subject();
}

fn list(arena: Allocator, io: std.Io, dir: std.Io.Dir) ![]const File {
    var files: std.ArrayList(File) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".json")) continue;
        const stat = try dir.statFile(io, entry.path, .{});
        try files.append(arena, .{ .path = try arena.dupe(u8, entry.path), .size = stat.size });
    }
    std.mem.sort(File, files.items, {}, File.larger);
    return files.items;
}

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
    var dir = try std.Io.Dir.cwd().openDir(init.io, options.fixtures, .{ .iterate = true });
    defer dir.close(init.io);
    const files = try list(arena, init.io, dir);
    var run: Run = .{ .io = init.io, .gpa = init.gpa, .options = options, .dir = dir, .files = files };
    const started = std.Io.Timestamp.now(init.io, .awake).toMilliseconds();
    const workers = try arena.alloc(Worker, options.threads);
    for (workers) |*worker| worker.* = .{ .run = &run };
    defer for (workers) |*worker| for (&worker.summaries) |*one| one.refused.deinit(init.gpa);
    const threads = try arena.alloc(std.Thread, options.threads);
    try cli.runWorkers(threads, workers);
    const elapsed = std.Io.Timestamp.now(init.io, .awake).toMilliseconds() - started;
    return report(arena, &run, workers, @intCast(@max(elapsed, 1)));
}

/// Prints the totals. The exit code is 0 only when nothing failed.
fn report(arena: Allocator, run: *Run, workers: []const Worker, elapsed: u64) !u8 {
    var totals: [3]Summary = @splat(.{});
    var engine: subject.Totals = .{};
    var broken: u64 = 0;
    var bad = false;
    for (workers) |*worker| {
        broken += worker.broken;
        engine.add(worker.totals);
        for (&totals, &worker.summaries) |*total, *part| try total.add(arena, part);
        if (worker.failure) |err| {
            bad = true;
            try run.say("a worker stopped early: {t}\n", .{err});
        }
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var cases: u64 = 0;
    for (&totals, std.enums.values(types.Fork)) |*total, fork| {
        cases += total.cases;
        bad = bad or total.failed > 0;
        if (total.cases > 0) try total.print(&out.writer, @tagName(fork));
    }
    engine.requireCoverage(run.options.engine) catch {
        try out.writer.writeAll("compiled tier requested but no transaction ran on it\n");
        bad = true;
    };
    if (engine.init_ns > 0) try engine.format(&out.writer);
    try out.writer.print("{t}: {d} cases in {d}.{d:0>3} s, {d} broken files, {d} threads\n", .{
        run.options.engine, cases, elapsed / 1000, elapsed % 1000, broken, run.options.threads,
    });
    try run.say("{s}", .{out.written()});
    return if (bad or broken > 0 or cases == 0) 1 else 0;
}
