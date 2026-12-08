//! JIT compile-side benchmark: emitted size, compile time, peak temporary
//! allocation and cache lookup cost. It runs on any host because it stops at
//! machine code (`jit.assemble`) and never executes it.
//!
//! `zig build bench-jit -Doptimize=ReleaseFast`

const std = @import("std");
const jit = @import("jit");

/// What `report` measures. A second implementation with the same
/// declarations can be compared in the same process.
pub const Current = struct {
    pub const label = "jit-a64";
    pub const instr_size = @sizeOf(jit.analysis.Instr);
    pub const Cache = jit.jit_cache.AssemblyCache;

    /// Compiles and discards. Returns null for ineligible code.
    pub fn emit(allocator: std.mem.Allocator, code: []const u8) !?Emitted {
        var assembly = (try jit.assemble(allocator, code, .{})) orelse return null;
        defer assembly.deinit(allocator);
        return .{ .native = assembly.native_len, .table = assembly.tableLen() };
    }

    pub fn cacheInit(allocator: std.mem.Allocator, capacity: usize, hot_threshold: u32) !Cache {
        return Cache.init(allocator, .{ .capacity = capacity, .hot_threshold = hot_threshold });
    }

    pub fn cacheHit(cache: *Cache, hash: *const [32]u8, code: []const u8) !bool {
        return (try cache.lookup(hash, code)) != null;
    }
};

pub const X86_64 = struct {
    pub const label = "jit-x64";
    pub const instr_size = @sizeOf(jit.analysis.Instr);

    pub fn emit(allocator: std.mem.Allocator, code: []const u8) !?Emitted {
        var assembly = (try jit.assembleX86_64(allocator, code, .{})) orelse return null;
        defer assembly.deinit(allocator);
        return .{ .native = assembly.native_len, .table = assembly.tableLen() };
    }
};

pub const Emitted = struct { native: usize, table: usize };

/// Tracks live and peak bytes of everything allocated through it.
pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    calls: usize = 0,

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        self.live = self.live - old_len + new_len;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const result = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.calls += 1;
        self.grow(0, len);
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.grow(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const result = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.grow(memory.len, new_len);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ra);
        self.live -= memory.len;
    }
};

pub const Shape = enum { straight, static_jump, dynamic_jump };

/// A program of about `size` bytes (at most `size`) made of equal units.
/// Every unit computes `PUSH1 a PUSH1 b ADD POP`; the shapes differ in how a
/// unit reaches the next one: by falling through, by `PUSH2 next JUMP`, or by
/// `PUSH2 next MSIZE ADD JUMP` (a jump the compiler cannot resolve: the programs
/// use no memory, so MSIZE adds 0 at run time, but only at run time).
pub fn buildProgram(allocator: std.mem.Allocator, shape: Shape, size: usize) ![]u8 {
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(allocator);
    const unit: usize = switch (shape) {
        .straight => 6,
        .static_jump => 11,
        .dynamic_jump => 13,
    };
    while (code.items.len + unit + 1 <= size) {
        const start = code.items.len;
        if (shape != .straight) try code.append(allocator, 0x5B);
        try code.appendSlice(allocator, &.{ 0x60, @truncate(start), 0x60, 0x02, 0x01, 0x50 });
        if (shape == .straight) continue;
        const next: u16 = @intCast(start + unit);
        try code.appendSlice(allocator, &.{ 0x61, @intCast(next >> 8), @truncate(next) });
        if (shape == .dynamic_jump) try code.appendSlice(allocator, &.{ 0x59, 0x01 });
        try code.append(allocator, 0x56);
    }
    // The last unit jumps here.
    try code.append(allocator, if (shape == .straight) 0x00 else 0x5B);
    return code.toOwnedSlice(allocator);
}

fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake);
}

fn since(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(@max(0, start.durationTo(now(io)).nanoseconds));
}

pub const CompileRow = struct {
    native: usize,
    table: usize,
    peak: usize,
    allocations: usize,
    median_ns: u64,
    min_ns: u64,
};

pub fn measureCompile(comptime Impl: type, io: std.Io, child: std.mem.Allocator, code: []const u8) !CompileRow {
    var counting = CountingAllocator{ .child = child };
    const emitted = (try Impl.emit(counting.allocator(), code)) orelse return error.Ineligible;
    if (counting.live != 0) return error.Leak;

    var samples: [41]u64 = undefined;
    const repeats: usize = @max(1, 20_000 / code.len);
    for (&samples) |*sample| {
        const start = now(io);
        for (0..repeats) |_| {
            const res = try Impl.emit(child, code);
            std.mem.doNotOptimizeAway(res);
        }
        sample.* = since(io, start) / repeats;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return .{
        .native = emitted.native,
        .table = emitted.table,
        .peak = counting.peak,
        .allocations = counting.calls,
        .median_ns = samples[samples.len / 2],
        .min_ns = samples[0],
    };
}

pub const CacheRow = struct { hit_ns: u64, miss_ns: u64 };

fn keyOf(index: u64) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(std.mem.asBytes(&index), &hash, .{});
    return hash;
}

/// A cache holding `entries` compiled programs: the cost of a lookup that
/// hits one of them, and of a lookup of a new key that must evict one. Keys
/// are derived before the clock starts.
pub fn measureCache(comptime Impl: type, io: std.Io, allocator: std.mem.Allocator, entries: usize) !CacheRow {
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const lookups = 200_000;
    const misses = 20_000;
    const keys = try allocator.alloc([32]u8, entries + misses);
    defer allocator.free(keys);
    for (keys, 0..) |*hash, index| hash.* = keyOf(index);
    const order = try allocator.alloc(u32, lookups);
    defer allocator.free(order);
    var prng = std.Random.DefaultPrng.init(42);
    for (order) |*index| index.* = prng.random().uintLessThan(u32, @intCast(entries));

    var cache = try Impl.cacheInit(allocator, entries, 1);
    defer cache.deinit();
    for (keys[0..entries]) |*hash| {
        if (!try Impl.cacheHit(&cache, hash, &code)) return error.NotCompiled;
    }
    var hits: usize = 0;
    var start = now(io);
    for (order) |index| hits += @intFromBool(try Impl.cacheHit(&cache, &keys[index], &code));
    const hit_total = since(io, start);
    if (hits != lookups) return error.CacheMiss;

    // New keys with a threshold never reached: find, evict, insert.
    var cold = try Impl.cacheInit(allocator, entries, std.math.maxInt(u32));
    defer cold.deinit();
    for (keys[0..entries]) |*hash| _ = try Impl.cacheHit(&cold, hash, &code);
    start = now(io);
    for (keys[entries..]) |*hash| hits += @intFromBool(try Impl.cacheHit(&cold, hash, &code));
    const miss_total = since(io, start);
    if (hits != lookups) return error.UnexpectedProgram;
    return .{ .hit_ns = hit_total / lookups, .miss_ns = miss_total / misses };
}

pub const sizes = [_]usize{ 32, 1024, 24576 };
pub const cache_sizes = [_]usize{ 16, 64, 1024, 4096 };

pub fn report(comptime Impl: type, io: std.Io, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
    try writer.print("[{s}] @sizeOf(Instr) = {d}\n", .{ Impl.label, Impl.instr_size });
    try writer.print(
        "[{s}] {s:<13} {s:>6} {s:>8} {s:>7} {s:>9} {s:>6} {s:>10} {s:>10}\n",
        .{ Impl.label, "shape", "code", "native", "table", "peak tmp", "allocs", "median ns", "min ns" },
    );
    for (std.enums.values(Shape)) |shape| {
        for (sizes) |size| {
            const code = try buildProgram(allocator, shape, size);
            defer allocator.free(code);
            const row = try measureCompile(Impl, io, allocator, code);
            try writer.print(
                "[{s}] {s:<13} {d:>6} {d:>8} {d:>7} {d:>9} {d:>6} {d:>10} {d:>10}\n",
                .{ Impl.label, @tagName(shape), code.len, row.native, row.table, row.peak, row.allocations, row.median_ns, row.min_ns },
            );
        }
    }
    for (cache_sizes) |entries| {
        const row = try measureCache(Impl, io, allocator, entries);
        try writer.print(
            "[{s}] cache entries={d:<5} hit {d:>6} ns/lookup   miss+evict {d:>7} ns/lookup\n",
            .{ Impl.label, entries, row.hit_ns, row.miss_ns },
        );
    }
    try writer.flush();
}

/// The options `evm_bridge.zig` compiles with, minus inline storage: stateful
/// Osaka code with no instruction budget and inline RETURN.
fn contractOptions() jit.Options {
    var options = jit.Options.forFork(.osaka);
    options.stateful = true;
    options.instruction_budget = false;
    options.inline_return = true;
    return options;
}

/// `--code-hex <file> [--seconds N] [--arena]`: compiles the contract in
/// `file` (hex, optional `0x`) with the AArch64 backend for about `N` seconds
/// and prints the median compile time. The loop is long enough to attach a
/// sampling profiler or to read retired instructions from `/usr/bin/time -l`,
/// which is how compile time is attributed to passes on a loaded machine.
/// `--arena` gives each compile the scratch arena `JitCache` gives it: reset
/// after every compile with up to 2 MiB kept.
fn reportContract(io: std.Io, child: std.mem.Allocator, writer: *std.Io.Writer, path: []const u8, seconds: u64, arena_mode: bool) !void {
    var arena = std.heap.ArenaAllocator.init(child);
    defer arena.deinit();
    const allocator = if (arena_mode) arena.allocator() else child;
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, child, .limited(1 << 20));
    defer child.free(text);
    var hex = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, hex, "0x")) hex = hex[2..];
    const code = try child.alloc(u8, hex.len / 2);
    defer child.free(code);
    _ = try std.fmt.hexToBytes(code, hex);
    const options = contractOptions();

    var first = (try jit.assemble(allocator, code, options)) orelse return error.Ineligible;
    const native_len = first.native_len;
    first.deinit(allocator);
    if (arena_mode) _ = arena.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });

    var samples: std.ArrayList(u64) = .empty;
    defer samples.deinit(child);
    const begin = now(io);
    while (since(io, begin) < seconds * std.time.ns_per_s) {
        const start = now(io);
        var assembly = (try jit.assemble(allocator, code, options)) orelse return error.Ineligible;
        const elapsed = since(io, start);
        assembly.deinit(allocator);
        if (arena_mode) _ = arena.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        try samples.append(child, elapsed);
    }
    std.mem.sort(u64, samples.items, {}, std.sort.asc(u64));
    const median = samples.items[samples.items.len / 2];
    try writer.print(
        "[jit-a64] {s}{s}: code {d} B, native {d} B, compiles {d}, median {d} ns, min {d} ns, {d} ns/KiB\n",
        .{ path, if (arena_mode) " (arena)" else "", code.len, native_len, samples.items.len, median, samples.items[0], median * 1024 / code.len },
    );
    try writer.flush();
}

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var index: usize = 1;
    var code_hex: ?[]const u8 = null;
    var seconds: u64 = 2;
    var arena_mode = false;
    while (index < args.len) : (index += 1) {
        const has_value = index + 1 < args.len;
        if (std.mem.eql(u8, args[index], "--code-hex") and has_value) {
            index += 1;
            code_hex = args[index];
        } else if (std.mem.eql(u8, args[index], "--seconds") and has_value) {
            index += 1;
            seconds = try std.fmt.parseInt(u64, args[index], 10);
        } else if (std.mem.eql(u8, args[index], "--arena")) {
            arena_mode = true;
        } else {
            return error.UnknownArgument;
        }
    }
    if (code_hex) |path| return reportContract(init.io, std.heap.smp_allocator, &stdout.interface, path, seconds, arena_mode);
    try report(Current, init.io, std.heap.smp_allocator, &stdout.interface);
    try reportCompileOnly(X86_64, init.io, std.heap.smp_allocator, &stdout.interface);
}

pub fn reportCompileOnly(comptime Impl: type, io: std.Io, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
    try writer.print(
        "[{s}] {s:<13} {s:>6} {s:>8} {s:>7} {s:>9} {s:>6} {s:>10} {s:>10}\n",
        .{ Impl.label, "shape", "code", "native", "table", "peak tmp", "allocs", "median ns", "min ns" },
    );
    for (std.enums.values(Shape)) |shape| {
        for (sizes) |size| {
            const code = try buildProgram(allocator, shape, size);
            defer allocator.free(code);
            const row = try measureCompile(Impl, io, allocator, code);
            try writer.print(
                "[{s}] {s:<13} {d:>6} {d:>8} {d:>7} {d:>9} {d:>6} {d:>10} {d:>10}\n",
                .{ Impl.label, @tagName(shape), code.len, row.native, row.table, row.peak, row.allocations, row.median_ns, row.min_ns },
            );
        }
    }
    try writer.flush();
}

test "benchmark programs have the requested shape and size" {
    const allocator = std.testing.allocator;
    for (std.enums.values(Shape)) |shape| {
        for (sizes) |size| {
            const code = try buildProgram(allocator, shape, size);
            defer allocator.free(code);
            try std.testing.expect(code.len <= size and code.len + 14 > size);
            var counting = CountingAllocator{ .child = allocator };
            const emitted = (try Current.emit(counting.allocator(), code)).?;
            try std.testing.expectEqual(@as(usize, 0), counting.live);
            try std.testing.expect(counting.peak >= emitted.native + emitted.table);
            // Only the dynamic shape pays for a runtime jump table (sparse hash or dense <= 4 * code.len).
            if (shape == .dynamic_jump) {
                try std.testing.expect(emitted.table > 0 and emitted.table <= 4 * code.len);
            } else {
                try std.testing.expectEqual(@as(usize, 0), emitted.table);
            }
        }
    }
}

test "benchmark cache measurement runs" {
    const io = std.testing.io;
    const row = try measureCache(Current, io, std.testing.allocator, 16);
    try std.testing.expect(row.hit_ns < 1_000_000_000 and row.miss_ns < 1_000_000_000);
}

test "measureCompile enforces zero leaks and bounded alloc/code-size budgets on AArch64 and x86_64" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    inline for (.{ Current, X86_64 }) |Impl| {
        for (std.enums.values(Shape)) |shape| {
            const code = try buildProgram(allocator, shape, 1024);
            defer allocator.free(code);
            const row = try measureCompile(Impl, io, allocator, code);
            try std.testing.expect(row.native > 0);
            try std.testing.expect(row.allocations > 0 and row.allocations <= 64);
            // Native code bloat must stay bounded (< 40 bytes native per EVM bytecode byte).
            try std.testing.expect(row.native <= code.len * 40);
            // Temporary peak allocation stays bounded (< 512 bytes per EVM bytecode byte + 64 KiB fixed slack).
            try std.testing.expect(row.peak <= code.len * 512 + 65_536);
            try std.testing.expect(row.min_ns <= row.median_ns);
        }
    }
}
