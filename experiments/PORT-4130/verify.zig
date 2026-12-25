//! Differential check of the oracle against the vendored encoder, with negative controls.
//! Usage: verify <guillotine checkout> [cases] [seed]
const std = @import("std");
const vendored = @import("vendored");
const poster = @import("poster");
const corpus = @import("corpus.zig");

extern const kBrotliLog2Table: [256]f64;

const Kind = enum { noise, zeros, abi, repeats, narrow, nearly, text, skewed };

/// Lengths cluster around table-size, header and code-bucket boundaries.
fn pickLength(r: std.Random, large: bool) usize {
    const edges = [_]usize{ 1, 4, 5, 15, 16, 17, 130, 256, 257, 512, 513, 2114, 2118, 6210, 8192, 16384, 22594, 32768, 32769, 65536, 65537, 131072 };
    const top: usize = if (large) poster.max_input else 4096;
    const n = switch (r.uintLessThan(u8, 4)) {
        0 => edges[r.uintLessThan(usize, edges.len)] +% r.uintLessThan(usize, 5) -% 2,
        1 => r.intRangeAtMost(usize, 1, 64),
        2 => r.intRangeAtMost(usize, 1, 2048),
        else => r.intRangeAtMost(usize, 1, top),
    };
    return std.math.clamp(if (n > poster.max_input + 8) 1 else n, 1, top);
}

fn fill(r: std.Random, kind: Kind, s: []u8) void {
    switch (kind) {
        .noise => r.bytes(s),
        .zeros => {
            @memset(s, 0);
            for (0..r.uintLessThan(usize, 4)) |_| s[r.uintLessThan(usize, s.len)] = r.int(u8);
        },
        .abi => corpus.abi(r, s),
        .repeats => {
            const period = r.intRangeAtMost(usize, 1, @min(s.len, 3000));
            r.bytes(s[0..period]);
            for (period..s.len) |i| s[i] = if (r.uintLessThan(u16, 200) == 0) r.int(u8) else s[i - period];
        },
        .narrow => {
            const width = r.intRangeAtMost(u8, 1, 20);
            for (s) |*b| b.* = r.uintLessThan(u8, width) *% 13;
        },
        // Noise with a few copies: sits on the "store it raw" decision.
        .nearly => {
            const width = r.intRangeAtMost(u16, 180, 256);
            for (s) |*b| b.* = @intCast(r.uintLessThan(u16, width));
            for (0..s.len / 600) |_| {
                const n = r.intRangeAtMost(usize, 4, 40);
                if (s.len < 3 * n) break;
                const to = r.intRangeAtMost(usize, n, s.len - n);
                const from = r.uintAtMost(usize, to - n);
                @memcpy(s[to..][0..n], s[from..][0..n]);
            }
        },
        .text => for (s) |*b| {
            b.* = "etaoin shrdlu,.ETAOIN0123"[@min(24, r.uintLessThan(usize, 25) * r.uintLessThan(usize, 25) / 20)];
        },
        // Geometric symbol frequencies drive Huffman depths into the length limits.
        .skewed => for (s) |*b| {
            b.* = @min(40, @clz(r.int(u64) | 1)) *% 7;
        },
    }
}

const Tally = struct {
    whole: usize = 0,
    frozen: usize = 0,
    refused: usize = 0,
    raw: usize = 0,
    bytes: usize = 0,
    control_caught: usize = 0,
    control_total: usize = 0,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingCheckout;
    const cases = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 20_000;
    const seed = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 4130;
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var tally: Tally = .{};

    for (kBrotliLog2Table, 0..) |theirs, i| if (theirs != poster.logOf(i)) return error.LogTableDiffers;

    var oracle = try poster.Oracle.init(gpa, poster.max_input);
    defer oracle.deinit();
    const buffer = try gpa.alloc(u8, poster.max_input);
    defer gpa.free(buffer);

    const root = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    const real = [_]corpus.Case{
        .{ .name = "robinhood", .bytes = try corpus.robinhood(init.arena.allocator(), root, init.io) },
        .{ .name = "router", .bytes = try corpus.router(init.arena.allocator(), root, init.io) },
    };
    if (try oracle.size(real[0].bytes) != 184) return error.MainnetReceiptDiffers;
    for (real) |case| {
        // Every truncation of every real transaction, and every split of it.
        for (1..case.bytes.len + 1) |n| try whole(gpa, &oracle, case.bytes[0..n], &tally);
        for (0..case.bytes.len + 1) |split| try variants(gpa, &oracle, r, buffer, case.bytes, split, 3, &tally);
    }
    for (0..cases) |i| {
        const s = buffer[0..pickLength(r, i % 16 == 0)];
        fill(r, r.enumValue(Kind), s);
        try whole(gpa, &oracle, s, &tally);
        if (s.len > 8192 and i % 64 != 0) continue;
        const template = try gpa.dupe(u8, s);
        defer gpa.free(template);
        try variants(gpa, &oracle, r, buffer, template, r.uintAtMost(usize, template.len), 4, &tally);
    }

    var out_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buffer);
    try stdout.interface.print(
        "seed {d}: whole {d} equal, frozen variants {d} equal, {d} refused; stored raw {d}; {d} bytes\n" ++
            "control: a proxy price (previous variant's size) is wrong on {d}/{d} variants\n",
        .{ seed, tally.whole, tally.frozen, tally.refused, tally.raw, tally.bytes, tally.control_caught, tally.control_total },
    );
    try stdout.interface.flush();
    // The comparison must be able to fail: stale prices have to be detected.
    if (tally.control_caught * 4 < tally.control_total) return error.ControlTooWeak;
    if (tally.raw == 0 or tally.frozen == 0) return error.CoverageMissing;
}

fn whole(gpa: std.mem.Allocator, oracle: *poster.Oracle, s: []const u8, tally: *Tally) !void {
    const want = try vendored.compressedSize(gpa, s, 1);
    const got = try oracle.size(s);
    if (want != got) return mismatch("whole", s, want, got);
    tally.whole += 1;
    tally.bytes += s.len;
    if (want >= s.len) tally.raw += 1;
}

fn variants(
    gpa: std.mem.Allocator,
    oracle: *poster.Oracle,
    r: std.Random,
    buffer: []u8,
    template: []const u8,
    split: usize,
    count: usize,
    tally: *Tally,
) !void {
    const frozen = try oracle.freeze(template, split);
    var previous: ?usize = null;
    for (0..count) |_| {
        const drift = r.uintAtMost(usize, 4);
        const n = std.math.clamp(template.len + drift -| 2, @max(1, split), buffer.len);
        const s = buffer[0..n];
        @memcpy(s[0..split], template[0..split]);
        if (n > split) fill(r, if (r.boolean()) .noise else r.enumValue(Kind), s[split..]);
        // Half of the variants keep most of the template's tail.
        if (r.boolean()) {
            const keep = @min(n, template.len);
            @memcpy(s[split..keep], template[split..keep]);
            if (keep > split) s[r.intRangeLessThan(usize, split, keep)] = r.int(u8);
        }
        if (!frozen.accepts(n)) {
            if (frozen.size(s)) |_| return error.RefusalIgnored else |e| if (e != error.VariantNeedsNewPrefix) return e;
            tally.refused += 1;
            continue;
        }
        const want = try vendored.compressedSize(gpa, s, 1);
        const got = try frozen.size(s);
        if (want != got) return mismatch("frozen", s, want, got);
        tally.frozen += 1;
        if (previous) |stale| {
            tally.control_total += 1;
            tally.control_caught += @intFromBool(stale != want);
        }
        previous = want;
    }
}

fn mismatch(what: []const u8, s: []const u8, want: usize, got: usize) error{SizesDiffer} {
    std.debug.print("{s}: len {d} vendored {d} oracle {d}\n{x}\n", .{ what, s.len, want, got, s[0..@min(s.len, 400)] });
    return error.SizesDiffer;
}
