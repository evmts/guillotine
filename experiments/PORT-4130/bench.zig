//! Time per price on identical inputs. Usage: bench <guillotine checkout>
//!   vendored  today's `nitro_brotli.compressedSize`, with libc malloc
//!   tuned     the same C kernel called directly on memory that is allocated once
//!   oracle    `Oracle.size`, workspace reused
//!   frozen    `Frozen.size`, prefix frozen at the first byte that varies
const std = @import("std");
const vendored = @import("vendored");
const poster = @import("poster");
const corpus = @import("corpus.zig");

extern fn BrotliCompressFragmentTwoPass(*anyopaque, [*]const u8, usize, c_int, [*]u32, [*]u8, [*]c_int, usize, *usize, [*]u8) void;

const Tuned = struct {
    arena: [8192]u64 = undefined,
    commands: [poster.max_input]u32 = undefined,
    literals: [poster.max_input]u8 = undefined,
    table: [1 << 17]c_int = undefined,
    storage: [2 * poster.max_input + 503]u8 = undefined,

    fn size(self: *Tuned, s: []const u8) usize {
        var slots: usize = 256;
        while (slots < s.len) slots *= 2;
        @memset(self.table[0..slots], 0);
        self.storage[0] = 0x0b;
        var bits: usize = 4;
        BrotliCompressFragmentTwoPass(&self.arena, s.ptr, s.len, 1, &self.commands, &self.literals, &self.table, slots, &bits, &self.storage);
        return bits >> 3;
    }
};

const Engine = enum { vendored, tuned, oracle, frozen };
const rounds = 21;
const width = 64;

fn median(values: *[rounds]f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[rounds / 2];
}

const Shape = struct { name: []const u8, template: []u8, split: usize, tail: usize };

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.MissingCheckout;
    const root = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    var prng = std.Random.DefaultPrng.init(4130);
    const r = prng.random();

    const token = try corpus.robinhood(arena, root, init.io);
    const router = try corpus.router(arena, root, init.io);
    const wide = try arena.alloc(u8, 8192);
    corpus.abi(r, wide);
    const huge = try arena.alloc(u8, 90_000);
    corpus.abi(r, huge);
    const noise = try arena.alloc(u8, 8192);
    r.bytes(noise);
    const zeros = try arena.alloc(u8, 8192);
    @memset(zeros, 0);
    const sig = 67;
    const shapes = [_]Shape{
        .{ .name = "token call, signature varies", .template = token, .split = token.len - sig, .tail = sig },
        .{ .name = "router call, signature varies", .template = router, .split = router.len - sig, .tail = sig },
        .{ .name = "8 kB ABI, signature varies", .template = wide, .split = wide.len - sig, .tail = sig },
        .{ .name = "90 kB ABI, signature varies", .template = huge, .split = huge.len - sig, .tail = sig },
        .{ .name = "8 kB noise, signature varies", .template = noise, .split = noise.len - sig, .tail = sig },
        .{ .name = "8 kB zeros, signature varies", .template = zeros, .split = zeros.len - sig, .tail = sig },
        // Adverse for freezing: the varying word sits right at the front.
        .{ .name = "8 kB ABI, first word varies", .template = wide, .split = 8, .tail = 32 },
        .{ .name = "token call, first bytes vary", .template = token, .split = 8, .tail = 4 },
    };

    var out_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buffer);
    const out = &stdout.interface;
    try out.print("ns per price, median of {d} rounds (min-max); {d} variants per round\n", .{ rounds, width });
    try out.writeAll("| input | bytes | vendored | tuned C | oracle | frozen | freeze once |\n|---|---:|---:|---:|---:|---:|---:|\n");

    const tuned = try arena.create(Tuned);
    var oracle = try poster.Oracle.init(gpa, poster.max_input);
    defer oracle.deinit();
    var holder = try poster.Oracle.init(gpa, poster.max_input);
    defer holder.deinit();
    for (shapes) |shape| {
        var inputs: [width][]u8 = undefined;
        for (&inputs) |*s| {
            s.* = try arena.dupe(u8, shape.template);
            r.bytes(s.*[shape.split..][0..shape.tail]);
        }
        const repeat = @max(1, 400_000 / (shape.template.len * width));
        var times: [4][rounds]f64 = undefined;
        var setup: [rounds]f64 = undefined;
        for (0..rounds) |round| {
            var sums: [4]usize = @splat(0);
            var frozen: poster.Frozen = undefined;
            const before = now(init.io);
            for (0..repeat) |_| frozen = try holder.freeze(shape.template, shape.split);
            setup[round] = elapsed(before, now(init.io)) / @as(f64, @floatFromInt(repeat));
            for (0..4) |k| {
                const e: Engine = @fromBackingInt(@intCast((k + round) % 4));
                const start = now(init.io);
                for (0..repeat) |_| for (inputs) |s| {
                    sums[@backingInt(e)] += switch (e) {
                        .vendored => try vendored.compressedSize(gpa, s, 1),
                        .tuned => tuned.size(s),
                        .oracle => try oracle.size(s),
                        .frozen => try frozen.size(s),
                    };
                };
                times[@backingInt(e)][round] = elapsed(start, now(init.io)) / @as(f64, @floatFromInt(repeat * width));
            }
            for (sums) |sum| if (sum != sums[0]) return error.SizesDiffer;
        }
        try out.print("| {s} | {d} |", .{ shape.name, shape.template.len });
        for (&times) |*t| {
            const m = median(t);
            try out.print(" {d:.0} ({d:.0}-{d:.0}) |", .{ m, t[0], t[rounds - 1] });
        }
        try out.print(" {d:.0} |\n", .{median(&setup)});
        try out.flush();
    }
}

fn now(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn elapsed(from: i96, to: i96) f64 {
    return @floatFromInt(to - from);
}
