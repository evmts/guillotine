//! What an unsigned Nitro transaction will cost to post, before anyone signs it.
//! Usage: demo <guillotine checkout> [signatures]
//!
//! 1. The whole distribution of poster sizes over possible signatures, next to the single
//!    padded number Nitro's gas estimation gives.
//! 2. A search over the two fields the sender may freely raise (gas limit and fee cap) for
//!    the encoding with the lowest expected poster size.
const std = @import("std");
const vendored = @import("vendored");
const poster = @import("poster");
const corpus = @import("corpus.zig");

const signature = 67; // yParity, 0xa0 r, 0xa0 s

const Field = struct { at: usize, len: usize };

/// Position of the numbered field in an EIP-1559 envelope with a one- or two-byte list length.
fn field(tx: []const u8, index: usize) !Field {
    if (tx.len < 4 or tx[0] != 2 or tx[1] < 0xf8 or tx[1] > 0xf9) return error.UnsupportedEnvelope;
    var at: usize = 2 + tx[1] - 0xf7;
    for (0..index + 1) |i| {
        if (at >= tx.len) return error.UnsupportedEnvelope;
        const head = tx[at];
        if (head >= 0xb8) return error.UnsupportedEnvelope;
        const short = head < 0x80;
        const n: usize = if (short) 1 else head - 0x80;
        const start = at + @intFromBool(!short);
        if (i == index) return .{ .at = start, .len = n };
        at = start + n;
    }
    unreachable;
}

/// A plausible signature: uniform r, uniform low s. Values with a leading zero byte would be
/// one byte shorter on the wire (1 in 85); they are redrawn, so this models full-length ones.
fn sign(r: std.Random, tail: *[signature]u8) void {
    r.bytes(tail);
    tail[0] = if (r.boolean()) 0x80 else 0x01;
    for ([_]usize{ 1, 34 }) |at| {
        tail[at] = 0xa0;
        tail[at + 1] = r.intRangeAtMost(u8, 1, if (at == 1) 0xff else 0x7f);
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.MissingCheckout;
    const draws = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 100_000;
    const root = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    var out_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buffer);
    const out = &stdout.interface;
    try report(init.io, arena, out, "Robinhood token call", try corpus.robinhood(arena, root, init.io), draws);
    try report(init.io, arena, out, "OP Mainnet router call", try corpus.router(arena, root, init.io), draws);
    try out.flush();
}

fn report(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, name: []const u8, tx: []const u8, draws: usize) !void {
    const gpa = std.heap.c_allocator;
    const split = tx.len - signature;
    var oracle = try poster.Oracle.init(gpa, tx.len);
    defer oracle.deinit();
    const mined = try oracle.size(tx);
    try out.print("\n{s}: {d} bytes, priced at {d}\n", .{ name, tx.len, mined });

    const before = try distribution(io, &oracle, tx, split, draws, .oracle);
    const check = try distribution(io, &oracle, tx, split, draws, .vendored);
    if (!std.mem.eql(u32, before.histogram, check.histogram)) return error.DistributionsDiffer;
    try out.print("{d} signatures: {d:.1} ms frozen, {d:.1} ms vendored, identical histograms\n", .{ draws, before.ms, check.ms });
    const padded = (mined * 16 + 256) * 10_100 / 10_000;
    try out.print("poster units: mean {d:.1}, p50 {d}, p99.9 {d}, max {d}; padded estimate {d}\n", .{
        before.mean * 16, before.at(0.5) * 16, before.at(0.999) * 16, before.at(1) * 16, padded,
    });

    // Expected size of each allowed encoding, all judged on the same signatures.
    var prng = std.Random.DefaultPrng.init(99);
    const r = prng.random();
    const seen = 64;
    var tails: [seen][signature]u8 = undefined;
    for (&tails) |*t| sign(r, t);
    const gas = try field(tx, 4);
    const cap = try field(tx, 3);
    const candidates = 4096;
    const s = try arena.dupe(u8, tx);
    var best = try arena.dupe(u8, tx);
    var least: usize = std.math.maxInt(usize);
    var plain: usize = 0;
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    for (0..candidates) |i| {
        @memcpy(s, tx);
        if (i > 0) {
            raise(r, s[gas.at..][0..gas.len]);
            raise(r, s[cap.at..][0..cap.len]);
        }
        const frozen = try oracle.freeze(s, split);
        var total: usize = 0;
        for (&tails) |*t| {
            s[split..][0..signature].* = t.*;
            total += try frozen.size(s);
        }
        if (i == 0) plain = total;
        if (total < least) {
            least = total;
            @memcpy(best, s);
        }
    }
    const spent = std.Io.Clock.awake.now(io).nanoseconds - start;
    // Judge the winner on fresh signatures and on the vendored encoder, not on its own sample.
    const old = try distribution(io, &oracle, tx, split, 20_000, .vendored);
    const new = try distribution(io, &oracle, best, split, 20_000, .vendored);
    try out.print("{d} encodings x {d} signatures in {d:.0} ms\n", .{ candidates, seen, @as(f64, @floatFromInt(spent)) / 1e6 });
    try out.print("expected size, fresh signatures: {d:.2} -> {d:.2} bytes ({d:.2}%); in-sample {d:.2} -> {d:.2}\n", .{
        old.mean, new.mean, 100 * (new.mean - old.mean) / old.mean, mean(plain, seen), mean(least, seen),
    });
    try out.print("gas limit {x} -> {x}, fee cap {x} -> {x}\n", .{
        tx[gas.at..][0..gas.len], best[gas.at..][0..gas.len], tx[cap.at..][0..cap.len], best[cap.at..][0..cap.len],
    });
}

fn mean(total: usize, n: usize) f64 {
    return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(n));
}

/// Raise a big-endian quantity by at most 25% without changing its length.
fn raise(r: std.Random, bytes: []u8) void {
    var value: u64 = 0;
    for (bytes) |b| value = value << 8 | b;
    const top = (@as(u64, 1) << @intCast(8 * bytes.len)) - 1;
    value = r.intRangeAtMost(u64, value, @min(top, value + value / 4));
    var i = bytes.len;
    while (i > 0) : (value >>= 8) {
        i -= 1;
        bytes[i] = @truncate(value);
    }
}

const Spread = struct {
    histogram: []u32,
    draws: usize,
    mean: f64,
    ms: f64,

    fn at(self: Spread, q: f64) usize {
        const want: usize = @intFromFloat(@ceil(q * @as(f64, @floatFromInt(self.draws))));
        var n: usize = 0;
        for (self.histogram, 0..) |count, size| {
            n += count;
            if (n >= want) return size;
        }
        return self.histogram.len;
    }
};

fn distribution(
    io: std.Io,
    oracle: *poster.Oracle,
    tx: []const u8,
    split: usize,
    draws: usize,
    engine: enum { oracle, vendored },
) !Spread {
    const gpa = std.heap.c_allocator;
    const histogram = try gpa.alloc(u32, tx.len + 8);
    errdefer gpa.free(histogram);
    @memset(histogram, 0);
    const s = try gpa.dupe(u8, tx);
    defer gpa.free(s);
    var prng = std.Random.DefaultPrng.init(7);
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    const frozen = try oracle.freeze(tx, split);
    var total: usize = 0;
    for (0..draws) |_| {
        sign(prng.random(), s[split..][0..signature]);
        const size = switch (engine) {
            .oracle => try frozen.size(s),
            .vendored => try vendored.compressedSize(gpa, s, 1),
        };
        histogram[size] += 1;
        total += size;
    }
    const spent = std.Io.Clock.awake.now(io).nanoseconds - start;
    return .{ .histogram = histogram, .draws = draws, .mean = mean(total, draws), .ms = @as(f64, @floatFromInt(spent)) / 1e6 };
}
