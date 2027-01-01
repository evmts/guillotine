//! gen <logs> <seed> <file>   write a deterministic synthetic receipts archive
//! bench <file> <rounds>      original vs improved vs LogScope on the same bytes
//! rows <file> <query>        print result rows (compared with the independent oracle.py)
//! fuzz <cases> <seed>        corrupt small archives; all engines must agree on every one
//! ask <file> <declaration> [address]   ad hoc query
const std = @import("std");
const scope = @import("logscope.zig");
const base = @import("baseline.zig");
const Allocator = std.mem.Allocator;

// --------------------------------------------------------------------------- synthetic archive

const transfer = "Transfer(address indexed from,address indexed to,uint256 value)";
const mint = "Mint(address sender,address indexed owner,int24 indexed tickLower,int24 indexed tickUpper,uint128 amount,uint256 amount0,uint256 amount1)";
const swap = "Swap(address indexed sender,address indexed recipient,int256 amount0,int256 amount1,uint160 sqrtPriceX96,uint128 liquidity,int24 tick)";
const named = "NameRegistered(string name,bytes32 indexed label,address indexed owner,uint256 cost,uint256 expires)";

fn tagged(comptime n: usize, tag: u8, i: u64) [n]u8 {
    var out: [n]u8 = @splat(0);
    var h = std.hash.Wyhash.hash(tag, std.mem.asBytes(&i));
    for (&out, 0..) |*b, k| {
        if (k % 8 == 0) h = std.hash.Wyhash.hash(h, "x");
        b.* = @truncate(h >> @intCast(8 * (k % 8)));
    }
    return out;
}
fn contract(i: u64) scope.Address {
    return tagged(20, 1, i);
}
fn wallet(i: u64) scope.Address {
    return tagged(20, 2, i);
}
fn pad(a: scope.Address) scope.Word {
    var w: scope.Word = @splat(0);
    w[12..].* = a;
    return w;
}
const Gen = struct {
    gpa: Allocator,
    r: std.Random,
    topic0: [6]scope.Word,

    fn int(x: i256) scope.Word {
        var w: scope.Word = undefined;
        std.mem.writeInt(i256, &w, x, .big);
        return w;
    }
    /// Cubic skew: a few hot contracts and wallets, a long tail.
    fn skew(g: *Gen, n: u64) u64 {
        const u = g.r.float(f64);
        return @min(n - 1, @as(u64, @intFromFloat(u * u * u * @as(f64, @floatFromInt(n)))));
    }
    fn header(g: *Gen, out: *std.ArrayList(u8), kind: u8, len: usize) !void {
        if (len <= 55) return out.append(g.gpa, kind + @as(u8, @intCast(len)));
        var be: [8]u8 = undefined;
        std.mem.writeInt(u64, &be, len, .big);
        const skip = @clz(@as(u64, len)) / 8;
        try out.append(g.gpa, kind + 55 + @as(u8, @intCast(8 - skip)));
        try out.appendSlice(g.gpa, be[skip..]);
    }
    fn str(g: *Gen, out: *std.ArrayList(u8), s: []const u8) !void {
        if (s.len == 1 and s[0] < 0x80) return out.append(g.gpa, s[0]);
        try g.header(out, 0x80, s.len);
        try out.appendSlice(g.gpa, s);
    }
    fn wrap(g: *Gen, out: *std.ArrayList(u8), body: []const u8) !void {
        try g.header(out, 0xc0, body.len);
        try out.appendSlice(g.gpa, body);
    }

    fn log(g: *Gen, out: *std.ArrayList(u8), tmp: *std.ArrayList(u8)) !void {
        const r = g.r;
        var topics: [4]scope.Word = undefined;
        var n: usize = 3;
        var data: [320]u8 = undefined;
        var words: usize = 1;
        const D = struct {
            fn put(d: *[320]u8, i: usize, w: scope.Word) void {
                d[i * 32 ..][0..32].* = w;
            }
        };
        var address = contract(g.skew(20_000));
        const a = pad(wallet(g.skew(200_000)));
        const b = pad(wallet(g.skew(200_000)));
        const amount = int(@as(i256, r.int(u64)) * 1_000_000_007);
        const tick = @as(i256, r.intRangeAtMost(i32, -887272, 887272));
        const kind = r.uintLessThan(u8, 100);
        topics = .{ g.topic0[0], a, b, amount };
        D.put(&data, 0, amount);
        if (kind < 52) { // ERC-20 Transfer
        } else if (kind < 56) { // ERC-721 Transfer: same topic0, indexed id, no data
            n = 4;
            words = 0;
        } else if (kind < 66) {
            topics[0] = g.topic0[1]; // Approval
        } else if (kind < 80) {
            topics[0] = g.topic0[2]; // Uniswap V3 style Swap
            address = contract(20_000 + g.skew(3000));
            D.put(&data, 1, int(-@as(i256, r.int(u80))));
            D.put(&data, 2, int(r.int(u159)));
            D.put(&data, 3, int(r.int(u100)));
            D.put(&data, 4, int(tick));
            words = 5;
        } else if (kind < 82) {
            topics = .{ g.topic0[3], a, int(tick - 60), int(tick + 60) }; // V3 style Mint
            address = contract(20_000 + g.skew(3000));
            n = 4;
            D.put(&data, 0, b);
            for (1..4) |i| D.put(&data, i, int(r.int(u120)));
            words = 4;
        } else if (kind < 85) { // dynamic string
            topics = .{ g.topic0[4], tagged(32, 9, r.int(u32)), b, undefined };
            address = contract(30_000);
            D.put(&data, 0, int(96));
            D.put(&data, 1, amount);
            D.put(&data, 2, int(1_900_000_000));
            const len = r.intRangeAtMost(usize, 3, 40);
            D.put(&data, 3, int(@intCast(len)));
            @memset(data[128..192], 0);
            for (data[128..][0..len]) |*c| c.* = r.intRangeAtMost(u8, 'a', 'z');
            words = 4 + (len + 31) / 32;
        } else if (kind < 86) {
            n = 0; // anonymous LOG0
        } else { // long tail of other events
            topics[0] = tagged(32, 7, g.skew(4000));
            n = r.intRangeAtMost(usize, 1, 4);
            words = r.uintLessThan(usize, 10);
            for (0..words) |i| D.put(&data, i, tagged(32, 8, r.int(u64)));
        }
        tmp.clearRetainingCapacity();
        try g.str(tmp, &address);
        try g.header(tmp, 0xc0, n * 33);
        for (topics[0..n]) |*t| try g.str(tmp, t);
        try g.str(tmp, data[0 .. words * 32]);
        try g.wrap(out, tmp.items);
    }

    fn archive(g: *Gen, total: usize) ![]u8 {
        const gpa = g.gpa;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var bufs: [4]std.ArrayList(u8) = @splat(.empty);
        defer for (&bufs) |*b| b.deinit(gpa);
        const tmp, const logs, const receipt, const block = .{ &bufs[0], &bufs[1], &bufs[2], &bufs[3] };
        var left = total;
        while (left > 0) {
            block.clearRetainingCapacity();
            for (0..g.r.intRangeAtMost(usize, 50, 250)) |_| {
                logs.clearRetainingCapacity();
                const n = @min(left, g.skew(16));
                left -= n;
                for (0..n) |_| try g.log(logs, tmp);
                receipt.clearRetainingCapacity();
                try g.str(receipt, if (g.r.uintLessThan(u8, 50) == 0) "" else "\x01");
                try g.str(receipt, &.{ 0x01, g.r.int(u8), g.r.int(u8) });
                var bloom: [256]u8 = undefined; // the engines never consult it
                g.r.bytes(&bloom);
                try g.str(receipt, &bloom);
                try g.wrap(receipt, logs.items);
                if (g.r.uintLessThan(u8, 4) == 0) {
                    try g.wrap(block, receipt.items);
                    continue;
                }
                tmp.clearRetainingCapacity();
                try tmp.append(gpa, 2);
                try g.wrap(tmp, receipt.items);
                try g.str(block, tmp.items);
            }
            try g.wrap(&out, block.items);
        }
        return out.toOwnedSlice(gpa);
    }
};

fn topicOf(gpa: Allocator, text: []const u8) !scope.Word {
    var e = try scope.Event.parse(gpa, text);
    defer e.deinit(gpa);
    return e.topic0;
}

fn generate(gpa: Allocator, total: usize, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    var g = Gen{ .gpa = gpa, .r = prng.random(), .topic0 = undefined };
    const names = [_][]const u8{ transfer, "Approval(address indexed owner,address indexed spender,uint256 value)", swap, mint, named, "Unused()" };
    for (&g.topic0, names) |*t, n| t.* = try topicOf(gpa, n);
    return g.archive(total);
}

// ------------------------------------------------------------------------------------ queries

const Query = struct {
    name: []const u8,
    event: scope.Event,
    filter: scope.Filter,
    /// Field summed into the answer.
    sum: usize,
};

const query_names = [_][]const u8{ "wallet", "token", "alltransfers", "walletany", "mint", "names", "watchlist" };

fn makeQuery(a: Allocator, name: []const u8) !Query {
    const eq = std.mem.eql;
    const text = if (eq(u8, name, "mint")) mint else if (eq(u8, name, "names")) named else transfer;
    const event = try scope.Event.parse(a, text);
    var q = Query{ .name = name, .event = event, .filter = .{}, .sum = 2 };
    q.filter.topics[0] = try a.dupe(scope.Word, &.{event.topic0});
    const hot = try a.dupe(scope.Address, &.{contract(0)});
    const me = try a.dupe(scope.Word, &.{pad(wallet(3))});
    if (eq(u8, name, "wallet")) { // deposits of the hottest token into one wallet
        q.filter.addresses = hot;
        q.filter.topics[2] = me;
    } else if (eq(u8, name, "token")) {
        q.filter.addresses = hot;
    } else if (eq(u8, name, "alltransfers")) { // adverse: more than half of all logs match
    } else if (eq(u8, name, "walletany")) { // adverse: no address to narrow the search
        q.filter.topics[2] = me;
    } else if (eq(u8, name, "mint")) {
        q.sum = 5;
    } else if (eq(u8, name, "names")) {
        q.sum = 3;
    } else if (eq(u8, name, "watchlist")) { // OR over 1,000 wallets, not expressible today
        const l = try a.alloc(scope.Word, 1000);
        for (l, 0..) |*w, i| w.* = pad(wallet(1000 + i));
        q.filter.topics[2] = l;
    } else return error.UnknownQuery;
    return q;
}

const Answer = struct {
    field: usize = 0,
    rows: u64 = 0,
    rejected: u64 = 0,
    sum: u256 = 0,
    digest: u64 = 0,

    pub inline fn row(s: *Answer, block: u32, address: *const [20]u8, values: []const scope.Value) !void {
        s.rows += 1;
        s.sum +%= values[s.field].uint;
        var h = s.digest ^ block;
        h = mix(h, address);
        for (values) |*v| h = switch (v.*) {
            .uint => |x| mix(h, std.mem.asBytes(&x)),
            .int => |x| mix(h, std.mem.asBytes(&x)),
            .boolean => |x| h ^ @intFromBool(x),
            .address => |*x| mix(h, x),
            .fixed, .hash => |*x| mix(h, x),
            .bytes, .string => |x| std.hash.Wyhash.hash(h, x),
        };
        s.digest = h;
    }
    inline fn mix(h: u64, b: anytype) u64 {
        const n = @typeInfo(@TypeOf(b)).pointer.child;
        var x = h;
        var i: usize = 0;
        while (i + 4 <= @sizeOf(n)) : (i += 4) x = (x ^ std.mem.readInt(u32, b[i..][0..4], .little)) *% 0x9e3779b97f4a7c15 ^ x >> 29;
        return x;
    }
    pub inline fn reject(s: *Answer, _: u32, _: anyerror) !void {
        s.rejected += 1;
    }
    fn same(a: Answer, b: Answer) bool {
        return a.rows == b.rows and a.rejected == b.rejected and a.sum == b.sum and a.digest == b.digest;
    }
};

const Printer = struct {
    w: *std.Io.Writer,
    pub fn row(p: Printer, block: u32, address: *const [20]u8, values: []const scope.Value) !void {
        try p.w.print("{d} {x}", .{ block, address });
        for (values) |*v| switch (v.*) {
            .uint => |x| try p.w.print(" {d}", .{x}),
            .int => |x| try p.w.print(" {d}", .{x}),
            .boolean => |x| try p.w.print(" {}", .{x}),
            .address => |*x| try p.w.print(" {x}", .{x}),
            .fixed, .hash => |*x| try p.w.print(" {x}", .{x}),
            .bytes, .string => |x| try p.w.print(" {x}", .{x}),
        };
        try p.w.writeByte('\n');
    }
    pub fn reject(p: Printer, block: u32, _: anyerror) !void {
        try p.w.print("{d} rejected\n", .{block});
    }
};

// ---------------------------------------------------------------------------------- benchmark

const Timer = struct {
    io: std.Io,
    t: std.Io.Timestamp,
    fn start(io: std.Io) Timer {
        return .{ .io = io, .t = std.Io.Timestamp.now(io, .awake) };
    }
    fn us(s: Timer) f64 {
        return @as(f64, @floatFromInt(s.t.untilNow(s.io, .awake).nanoseconds)) / 1000;
    }
};

fn median(xs: []f64) f64 {
    std.mem.sort(f64, xs, {}, std.sort.asc(f64));
    return xs[xs.len / 2];
}

const engines = [_][]const u8{ "original cold", "improved cold", "logscope cold", "original warm", "improved warm", "logscope warm" };

fn bench(io: std.Io, a: Allocator, w: *std.Io.Writer, raw: []const u8, rounds: usize) !void {
    const gpa = std.heap.smp_allocator;
    var t = Timer.start(io);
    var index = try scope.Index.build(gpa, raw);
    defer index.deinit(gpa);
    const build_us = t.us();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    t = Timer.start(io);
    const logs = try base.Improved.load(arena.allocator(), raw);
    const load_us = t.us();
    // Live bytes only: no allocator slack, and log data is borrowed from the archive.
    var live: usize = logs.len * @sizeOf(@TypeOf(logs[0]));
    for (logs) |l| live += l.topics.len * 32;
    try w.print("archive {d} bytes, {d} blocks, {d} logs, {d} groups\n", .{ raw.len, index.blocks.len - 1, index.at.len, index.address_prints.len });
    try w.print("prepare: logscope index {d:.1} ms, {d} bytes; EventLog array {d:.1} ms, {d} bytes\n", .{ build_us / 1000, index.bytes(), load_us / 1000, live });
    try w.print("{s:<13}{s:>9}{s:>9}", .{ "query (us)", "rows", "rejected" });
    for (engines) |e| try w.print("{s:>15}", .{e});
    try w.writeByte('\n');
    const samples = try a.alloc(f64, rounds * engines.len);
    for (query_names) |name| {
        const q = try makeQuery(a, name);
        const sig = try base.signature(a, &q.event);
        var want: ?Answer = null;
        var skipped: [engines.len]bool = @splat(false);
        for (0..rounds) |round| for (0..engines.len) |e| {
            // Rotate the order so that no engine always runs on a warm or a cold cache.
            const k = (e + round) % engines.len;
            var got = Answer{ .field = q.sum };
            t = Timer.start(io);
            var m = try scope.Matcher.init(gpa, q.filter);
            defer m.deinit(gpa);
            const run: anyerror!void = switch (k) {
                0 => base.Original.cold(gpa, raw, q.filter, sig, q.event.indexed, &got),
                1 => base.Improved.cold(gpa, raw, &m, sig, q.event.indexed, &got),
                2 => scope.scan(raw, &m, &q.event, &got),
                3 => base.Original.select(gpa, logs, q.filter, sig, q.event.indexed, &got),
                4 => base.Improved.select(gpa, logs, &m, sig, q.event.indexed, &got),
                else => index.query(gpa, &m, &q.event, &got),
            };
            samples[k * rounds + round] = t.us();
            run catch |err| {
                if (err != error.Unsupported) return err;
                skipped[k] = true;
                continue;
            };
            if (want == null) want = got;
            if (!want.?.same(got)) {
                try w.print("MISMATCH {s} {s}: {any} vs {any}\n", .{ name, engines[k], want.?, got });
                return error.Mismatch;
            }
        };
        try w.print("{s:<13}{d:>9}{d:>9}", .{ name, want.?.rows, want.?.rejected });
        for (0..engines.len) |k| if (skipped[k]) {
            try w.print("{s:>15}", .{"unsupported"});
        } else try w.print("{d:>15.1}", .{median(samples[k * rounds ..][0..rounds])});
        try w.writeByte('\n');
        try w.flush();
    }
}

// --------------------------------------------------------------------------------------- fuzz

fn attempt(run: anyerror!void, got: Answer) !?Answer {
    run catch |err| return switch (err) {
        error.OutOfMemory, error.Unsupported => err,
        else => null,
    };
    return got;
}

fn fuzz(a: Allocator, w: *std.Io.Writer, cases: usize, seed: u64) !void {
    const gpa = std.heap.smp_allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const queries = [_]Query{ try makeQuery(a, "alltransfers"), try makeQuery(a, "mint"), try makeQuery(a, "names"), try makeQuery(a, "walletany") };
    const clean = try generate(a, 60, seed);
    const buf = try a.alloc(u8, clean.len + 8);
    var accepted: usize = 0;
    var refused: usize = 0;
    var lenient: usize = 0;
    for (0..cases) |case| {
        @memcpy(buf[0..clean.len], clean);
        var len = clean.len;
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            const at = r.uintLessThan(usize, len);
            switch (r.uintLessThan(u8, 8)) {
                0 => buf[at] = r.int(u8),
                1, 2 => buf[at] ^= @as(u8, 1) << r.int(u3),
                3 => buf[at] = ([_]u8{ 0, 0x80, 0xa0, 0xb8, 0xc0, 0xf8, 0xff, 0x7f })[r.int(u3)],
                4 => len = at + 1,
                else => { // aim at a log: find a topic prefix and disturb its neighbourhood
                    const p = std.mem.indexOfScalarPos(u8, buf[0..len], at, 0xa0) orelse at;
                    buf[@min(len - 1, p + r.uintLessThan(usize, 36))] = r.int(u8);
                },
            }
        }
        const raw = buf[0..len];
        const q = &queries[case % queries.len];
        const sig = try base.signature(a, &q.event);
        var m = try scope.Matcher.init(gpa, q.filter);
        defer m.deinit(gpa);
        var got: [4]Answer = @splat(.{ .field = q.sum });
        const original = try attempt(base.Original.cold(gpa, raw, q.filter, sig, q.event.indexed, &got[0]), got[0]);
        const improved = try attempt(base.Improved.cold(gpa, raw, &m, sig, q.event.indexed, &got[1]), got[1]);
        const scanned = try attempt(scope.scan(raw, &m, &q.event, &got[2]), got[2]);
        const indexed = blk: {
            var x = scope.Index.build(gpa, raw) catch |err| if (err == error.OutOfMemory) return err else break :blk null;
            defer x.deinit(gpa);
            break :blk try attempt(x.query(gpa, &m, &q.event, &got[3]), got[3]);
        };
        const agree = (original == null) == (scanned == null) and (improved == null) == (scanned == null) and (indexed == null) == (scanned == null);
        if (!agree) {
            try w.print("case {d}: original={any} improved={any} scan={any} index={any}\n", .{ case, original, improved, scanned, indexed });
            return error.Disagreement;
        }
        const s = scanned orelse {
            refused += 1;
            continue;
        };
        accepted += 1;
        if (!s.same(indexed.?)) return error.IndexDiffers;
        if (!original.?.same(improved.?)) return error.BaselinesDiffer;
        if (!s.same(original.?)) {
            // The only permitted difference: LogScope refuses a word the library accepts.
            if (s.rejected <= original.?.rejected) {
                try w.print("case {d}: original={any} scan={any}\n", .{ case, original, scanned });
                return error.Disagreement;
            }
            lenient += 1;
        }
    }
    try w.print("fuzz: {d} cases, {d} archives accepted by all four engines, {d} refused by all four, " ++
        "{d} where only LogScope rejects a non-canonical ABI word\n", .{ cases, accepted, refused, lenient });
}

// --------------------------------------------------------------------------------------- main

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    var buffer: [1 << 16]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buffer);
    const w = &out.interface;
    defer w.flush() catch |err| std.log.err("stdout: {t}", .{err});
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4) return error.Usage;
    const eq = std.mem.eql;
    const cmd = args[1];
    if (eq(u8, cmd, "gen")) {
        if (args.len < 5) return error.Usage;
        const raw = try generate(a, try std.fmt.parseInt(usize, args[2], 10), try std.fmt.parseInt(u64, args[3], 10));
        return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = raw });
    }
    if (eq(u8, cmd, "fuzz"))
        return fuzz(a, w, try std.fmt.parseInt(usize, args[2], 10), try std.fmt.parseInt(u64, args[3], 10));
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, args[2], a, .unlimited);
    if (eq(u8, cmd, "bench")) return bench(io, a, w, raw, try std.fmt.parseInt(usize, args[3], 10));
    var q: Query = undefined;
    if (eq(u8, cmd, "ask")) {
        q = .{ .name = "ask", .event = try scope.Event.parse(a, args[3]), .filter = .{}, .sum = 0 };
        q.filter.topics[0] = try a.dupe(scope.Word, &.{q.event.topic0});
        if (args.len > 4) {
            const list = try a.alloc(scope.Address, 1);
            const text = if (std.mem.startsWith(u8, args[4], "0x")) args[4][2..] else args[4];
            if (text.len != 40) return error.BadAddress;
            _ = try std.fmt.hexToBytes(&list[0], text);
            q.filter.addresses = list;
        }
    } else if (eq(u8, cmd, "rows")) {
        q = try makeQuery(a, args[3]);
    } else return error.Usage;
    var m = try scope.Matcher.init(a, q.filter);
    var index = try scope.Index.build(a, raw);
    try index.query(a, &m, &q.event, Printer{ .w = w });
}

test {
    _ = scope;
}

test "index and scan agree on every query, block range included" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const raw = try generate(arena.allocator(), 20_000, 5);
    var index = try scope.Index.build(gpa, raw);
    defer index.deinit(gpa);
    for (query_names) |name| for ([_][2]u32{ .{ 0, std.math.maxInt(u32) }, .{ 3, 7 }, .{ 9, 2 } }) |range| {
        var q = try makeQuery(arena.allocator(), name);
        q.filter.from_block, q.filter.to_block = range;
        var m = try scope.Matcher.init(gpa, q.filter);
        defer m.deinit(gpa);
        var x = Answer{ .field = q.sum };
        var y = x;
        try scope.scan(raw, &m, &q.event, &x);
        try index.query(gpa, &m, &q.event, &y);
        try std.testing.expect(x.same(y));
        // A single wallet may have no rows this small an archive; every other query must.
        const sparse = std.mem.startsWith(u8, name, "wallet");
        if (range[0] == 0 and !sparse) try std.testing.expect(x.rows > 0);
        if (range[0] > range[1]) try std.testing.expectEqual(@as(u64, 0), x.rows + x.rejected);
    };
}

test "building an index never leaks when memory runs out" {
    const raw = try generate(std.testing.allocator, 40, 1);
    defer std.testing.allocator.free(raw);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator, bytes: []const u8) !void {
            var x = try scope.Index.build(gpa, bytes);
            x.deinit(gpa);
        }
    }.run, .{raw});
}
