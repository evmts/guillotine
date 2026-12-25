//! Exact Nitro level-1 poster *size* oracle: the byte count that Google Brotli f4153a09
//! (quality 1, lgwin 22, one FINISH call) would emit, without emitting anything.
//!
//! Two differences from an encoder:
//!  * only bit totals are tracked, so no output buffer, bit codes, libc or C are needed;
//!  * the match finder can be frozen at the last point that has not looked at byte `split`.
//!    Every variant of the bytes after `split` (signature, nonce choice, calldata argument)
//!    then costs one short tail parse plus a Huffman length computation.
//!
//! The parse has to reproduce the pinned encoder's heuristics decision by decision, quirks
//! included; `verify.zig` holds it to that against the vendored C library.
const std = @import("std");

/// One Brotli two-pass block. Nitro rejects larger transactions long before this.
pub const max_input = 1 << 17;
const max_table = 1 << 17;
const reach = (1 << 18) - 16;
const margin = 16;
const sample = 43;

const Counts = struct {
    lit: [256]u32 = @splat(0),
    cmd: [128]u32 = @splat(0),
    /// Literals emitted so far.
    lits: usize = 0,
    /// Raw bits that follow command symbols.
    extra: usize = 0,
};

/// Everything the match finder carries from one probe to the next, except the table.
const Cursor = struct {
    next: usize = 0,
    hash: u32 = 0,
    skip: u32 = 32,
    /// Zero stands for "no previous distance".
    last: usize = 0,
    emitted: usize = 0,
    started: bool = false,
};

const Undo = struct { slot: u32, old: u32 };

fn load32(s: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, s[at..][0..4], .little);
}

fn load64(s: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, s[at..][0..8], .little);
}

fn tableBits(len: usize) u5 {
    if (len <= 256) return 8;
    return @intCast(@min(17, std.math.log2_int_ceil(usize, len)));
}

const Mode = enum {
    /// Parse to the end.
    whole,
    /// Parse to the end, recording the last probe that is independent of byte `split`.
    scout,
    /// Stop in front of probe number `stop`.
    freeze,
    /// Parse to the end, logging every table write.
    tail,
};

pub const Oracle = struct {
    gpa: std.mem.Allocator,
    table: []u32,
    log: []Undo,
    logged: usize = 0,
    capacity: usize,

    /// `capacity` is the longest input that will be priced.
    pub fn init(gpa: std.mem.Allocator, capacity: usize) !Oracle {
        if (capacity > max_input) return error.EnvelopeTooLarge;
        const table = try gpa.alloc(u32, @as(usize, 1) << tableBits(capacity));
        errdefer gpa.free(table);
        // A probe advances at least one byte per write; a match of four or more bytes writes seven.
        return .{ .gpa = gpa, .table = table, .log = try gpa.alloc(Undo, 2 * capacity + 16), .capacity = capacity };
    }

    pub fn deinit(self: *Oracle) void {
        self.gpa.free(self.table);
        self.gpa.free(self.log);
        self.* = undefined;
    }

    /// Compressed size of `input` in bytes.
    pub fn size(self: *Oracle, input: []const u8) !usize {
        if (input.len > self.capacity) return error.EnvelopeTooLarge;
        if (input.len == 0) return 1;
        var counts: Counts = .{};
        var cursor: Cursor = .{};
        var probe: Probe = .{};
        self.clear(tableBits(input.len));
        self.dispatch(.whole, input, &cursor, &counts, &probe);
        return finish(input, &counts);
    }

    fn clear(self: *Oracle, bits: u5) void {
        @memset(self.table[0 .. @as(usize, 1) << bits], 0);
    }

    fn dispatch(self: *Oracle, comptime mode: Mode, s: []const u8, cursor: *Cursor, counts: *Counts, probe: *Probe) void {
        const bits = tableBits(s.len);
        if (bits <= 15) {
            self.parse(mode, 4, bits, s, cursor, counts, probe);
        } else self.parse(mode, 6, bits, s, cursor, counts, probe);
    }

    inline fn put(self: *Oracle, comptime mode: Mode, slot: u32, at: usize) void {
        if (mode == .tail) {
            self.log[self.logged] = .{ .slot = slot, .old = self.table[slot] };
            self.logged += 1;
        }
        self.table[slot] = @intCast(at);
    }

    fn parse(
        self: *Oracle,
        comptime mode: Mode,
        comptime need: usize,
        bits: u5,
        s: []const u8,
        cursor: *Cursor,
        counts: *Counts,
        probe: *Probe,
    ) void {
        var c = cursor.*;
        defer cursor.* = c;
        const shift: u6 = @intCast(@as(u7, 64) - bits);
        const n = s.len;
        // Highest byte examined, exclusive. Only the scout pass reports it.
        var seen: usize = 0;
        if (n >= margin) scan: {
            const limit = @min(n - need, n - margin);
            if (!c.started) {
                c = .{ .next = 1, .hash = hashAt(need, s, 1, shift), .started = true };
                seen = 1 + need;
            }
            while (true) {
                // One probe. `freeze` and `tail` resume exactly here.
                if (mode == .scout) {
                    if (seen <= probe.split) probe.stop = probe.index else if (!probe.passed) {
                        probe.passed = true;
                        break :scan;
                    }
                    probe.index += 1;
                }
                if (mode == .freeze) {
                    if (probe.index == probe.stop) return;
                    probe.index += 1;
                }
                const slot = c.hash;
                var ip = c.next;
                const next = ip + (c.skip >> 5);
                c.skip += 1;
                if (next > limit) break :scan;
                c.next = next;
                c.hash = hashAt(need, s, next, shift);
                if (mode == .scout) seen = @max(seen, next + need);
                var from = ip - c.last;
                const repeat = c.last != 0 and same(need, s, ip, from);
                if (!repeat) from = self.table[slot];
                self.put(mode, slot, ip);
                if (!repeat and (!same(need, s, ip, from) or ip - from > reach)) continue;

                var length = extend(need, s, from, ip);
                insertion(counts, s[c.emitted..ip]);
                const distance = ip - from;
                if (distance == c.last) {
                    counts.cmd[64] += 1;
                } else far(counts, distance);
                c.last = distance;
                shortCopy(counts, length);
                ip += length;
                if (mode == .scout) seen = @max(seen, @min(n, ip + 1));
                c.emitted = ip;
                if (ip >= limit) break :scan;
                from = self.refresh(mode, need, s, ip, shift, true);
                if (mode == .scout) seen = @max(seen, ip + need);
                while (ip - from <= reach and same(need, s, ip, from)) {
                    length = extend(need, s, from, ip);
                    c.last = ip - from;
                    copy(counts, length);
                    far(counts, c.last);
                    ip += length;
                    if (mode == .scout) seen = @max(seen, @min(n, ip + 1));
                    c.emitted = ip;
                    if (ip >= limit) break :scan;
                    from = self.refresh(mode, need, s, ip, shift, false);
                    if (mode == .scout) seen = @max(seen, ip + need);
                }
                c.next = ip + 1;
                c.hash = hashAt(need, s, c.next, shift);
                c.skip = 32;
                if (mode == .scout) seen = @max(seen, c.next + need);
            }
        }
        if (c.emitted < n) insertion(counts, s[c.emitted..n]);
    }

    /// Index the bytes behind a finished copy and return the candidate for `ip`.
    inline fn refresh(
        self: *Oracle,
        comptime mode: Mode,
        comptime need: usize,
        s: []const u8,
        ip: usize,
        shift: u6,
        comptime first: bool,
    ) usize {
        if (need == 4) {
            self.put(mode, hashAt(4, s, ip - 3, shift), ip - 3);
            self.put(mode, hashAt(4, s, ip - 2, shift), ip - 2);
            // After the first copy of a run the pinned encoder files ip - 1 under the hash of ip - 3.
            self.put(mode, hashAt(4, s, if (first) ip - 3 else ip - 1, shift), ip - 1);
        } else {
            inline for (.{ 5, 4, 3, 2, 1 }) |back| self.put(mode, hashAt(6, s, ip - back, shift), ip - back);
        }
        const slot = hashAt(need, s, ip, shift);
        const from = self.table[slot];
        self.put(mode, slot, ip);
        return from;
    }

    /// Freeze the parse of `template` in front of byte `split`. The oracle stays borrowed
    /// until the returned value is no longer used.
    pub fn freeze(self: *Oracle, template: []const u8, split: usize) !Frozen {
        if (template.len > self.capacity) return error.EnvelopeTooLarge;
        if (split > template.len) return error.InvalidSplit;
        const bits = tableBits(template.len);
        var out: Frozen = .{ .oracle = self, .split = split, .bits = bits, .cursor = .{}, .counts = .{} };
        var probe: Probe = .{ .split = split };
        self.clear(bits);
        if (template.len == 0) return out;
        var cursor: Cursor = .{};
        var counts: Counts = .{};
        self.dispatch(.scout, template, &cursor, &counts, &probe);
        self.clear(bits);
        const stop = probe.stop orelse return out;
        probe = .{ .stop = stop };
        self.dispatch(.freeze, template, &out.cursor, &out.counts, &probe);
        return out;
    }
};

const Probe = struct {
    split: usize = 0,
    index: usize = 0,
    stop: ?usize = null,
    passed: bool = false,
};

pub const Frozen = struct {
    oracle: *Oracle,
    split: usize,
    bits: u5,
    cursor: Cursor,
    counts: Counts,

    /// Can `size` take a variant of this length? Otherwise call `freeze` again.
    pub fn accepts(self: *const Frozen, len: usize) bool {
        if (len < self.split or len > self.oracle.capacity or len == 0) return false;
        if (tableBits(len) != self.bits) return false;
        // Every probe in the frozen part must also have been in bounds for this length.
        return !self.cursor.started or self.cursor.next + margin <= len;
    }

    /// Size of `input`, whose first `split` bytes must equal the template's.
    pub fn size(self: *const Frozen, input: []const u8) !usize {
        if (!self.accepts(input.len)) return error.VariantNeedsNewPrefix;
        var cursor = self.cursor;
        var counts = self.counts;
        var probe: Probe = .{};
        const oracle = self.oracle;
        oracle.logged = 0;
        oracle.dispatch(.tail, input, &cursor, &counts, &probe);
        while (oracle.logged > 0) {
            oracle.logged -= 1;
            const undo = oracle.log[oracle.logged];
            oracle.table[undo.slot] = undo.old;
        }
        return finish(input, &counts);
    }
};

inline fn hashAt(comptime need: usize, s: []const u8, at: usize, shift: u6) u32 {
    // Positions close to the end only matter through their first `need` bytes.
    const word = if (need == 4) @as(u64, load32(s, at)) << 32 else (@as(u64, load32(s, at)) << 16) |
        (@as(u64, std.mem.readInt(u16, s[at + 4 ..][0..2], .little)) << 48);
    return @intCast((word *% 0x1E35A7BD) >> shift);
}

inline fn same(comptime need: usize, s: []const u8, a: usize, b: usize) bool {
    if (load32(s, a) != load32(s, b)) return false;
    return need == 4 or std.mem.readInt(u16, s[a + 4 ..][0..2], .little) == std.mem.readInt(u16, s[b + 4 ..][0..2], .little);
}

inline fn extend(comptime need: usize, s: []const u8, from: usize, at: usize) usize {
    var n = need;
    const max = s.len - at;
    while (n + 8 <= max) : (n += 8) {
        const diff = load64(s, from + n) ^ load64(s, at + n);
        if (diff != 0) return n + (@ctz(diff) >> 3);
    }
    while (n < max and s[from + n] == s[at + n]) n += 1;
    return n;
}

inline fn emit(counts: *Counts, code: usize, bits: usize) void {
    counts.cmd[code] += 1;
    counts.extra += bits;
}

/// Bucket index for lengths coded as two buckets per power of two.
inline fn halves(tail: usize) struct { usize, usize } {
    const bits = @as(usize, std.math.log2_int(usize, tail)) - 1;
    return .{ 2 * bits + (tail >> @intCast(bits)), bits };
}

inline fn insertion(counts: *Counts, lits: []const u8) void {
    const n = lits.len;
    for (lits) |b| counts.lit[b] += 1;
    counts.lits += n;
    if (n < 6) return emit(counts, n, 0);
    if (n < 130) {
        const code, const bits = halves(n - 2);
        return emit(counts, code + 2, bits);
    }
    if (n < 2114) {
        const bits: usize = std.math.log2_int(usize, n - 66);
        return emit(counts, bits + 10, bits);
    }
    if (n < 6210) return emit(counts, 21, 12);
    if (n < 22594) return emit(counts, 22, 14);
    emit(counts, 23, 24);
}

inline fn copy(counts: *Counts, n: usize) void {
    if (n < 10) return emit(counts, n + 38, 0);
    if (n < 134) {
        const code, const bits = halves(n - 6);
        return emit(counts, code + 44, bits);
    }
    if (n < 2118) {
        const bits: usize = std.math.log2_int(usize, n - 70);
        return emit(counts, bits + 52, bits);
    }
    emit(counts, 63, 24);
}

/// Copy that shares its command with an insertion; long ones repeat the distance explicitly.
inline fn shortCopy(counts: *Counts, n: usize) void {
    if (n < 12) return emit(counts, n + 20, 0);
    if (n < 72) {
        const code, const bits = halves(n - 8);
        return emit(counts, code + 28, bits);
    }
    counts.cmd[64] += 1;
    if (n < 136) return emit(counts, ((n - 8) >> 5) + 54, 5);
    if (n < 2120) {
        const bits: usize = std.math.log2_int(usize, n - 72);
        return emit(counts, bits + 52, bits);
    }
    emit(counts, 63, 24);
}

inline fn far(counts: *Counts, distance: usize) void {
    const code, const bits = halves(distance + 3);
    // halves() yields 2 * bits + {2, 3}; distance symbols are 80 + 2 * (bits - 1) + {0, 1}.
    emit(counts, code + 76, bits);
}

fn finish(input: []const u8, counts: *Counts) usize {
    const n = input.len;
    const window = 4;
    const header: usize = if (n <= 1 << 16) 20 else 24;
    const raw = std.mem.alignForward(usize, window + header, 8) + 8 * n;
    var total = raw;
    if (worthwhile(input, counts.lits)) {
        const rest = window + header + 13 + commandBits(&counts.cmd) + counts.extra;
        // Longer than this and the encoder throws its work away and stores the block raw.
        const most = window + 31 + 8 * n;
        // Short transactions usually are stored raw. Prove that without building the tree.
        const hopeless = 2 * counts.lits > n and rest + leastLiteralBits(&counts.lit) > most;
        if (!hopeless) {
            const bits = rest + literalBits(&counts.lit);
            if (bits <= most) total = bits;
        }
    }
    return (total + 2 + 7) >> 3;
}

/// The encoder's log table is stored in single precision.
const logs: [256]f64 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]f64 = @splat(0);
    for (t[1..], 1..) |*v, i| v.* = @as(f32, @floatCast(@log2(@as(f64, i))));
    break :blk t;
};

pub fn logOf(n: usize) f64 {
    return if (n < logs.len) logs[n] else @log2(@as(f64, @floatFromInt(n)));
}

fn worthwhile(input: []const u8, lits: usize) bool {
    const corpus: f64 = @floatFromInt(input.len);
    if (@as(f64, @floatFromInt(lits)) < 0.98 * corpus) return true;
    var histogram: [256]u32 = @splat(0);
    var i: usize = 0;
    while (i < input.len) : (i += sample) histogram[input[i]] += 1;
    const total: f64 = @floatFromInt((input.len + sample - 1) / sample);
    var entropy: f64 = 0;
    for (histogram) |count| entropy -= @as(f64, @floatFromInt(count)) * logOf(count);
    entropy += total * logOf(@intFromFloat(total));
    return @max(entropy, total) < corpus * 8 * 0.98 / sample;
}

/// How equally frequent symbols are ordered. It decides which of them gets the shorter code,
/// and through that the length of the tree description.
const Ties = enum { descending, gapped };

/// Length-limited Huffman depths with the encoder's tie-breaking. Returns used symbols.
fn depths(comptime ties: Ties, comptime size: usize, histogram: *const [size]u32, cap: u8, out: *[size]u8) usize {
    out.* = @splat(0);
    var floor: u32 = 1;
    while (true) : (floor *= 2) {
        // Leaves in ascending count, descending symbol.
        var symbol: [size]u16 = undefined;
        var weight: [2 * size + 1]u32 = undefined;
        const n = switch (ties) {
            .descending => sortLeaves(size, histogram, floor, 1, &symbol, &weight),
            .gapped => sortLeaves(size, histogram, floor, 0, &symbol, &weight),
        };
        if (n == 0) return 0;
        if (n == 1) {
            out[symbol[0]] = 1;
            return 1;
        }
        // Leaves occupy [0, n), a sentinel n, inner nodes [n + 1, 2n). Leaves win ties.
        var parent: [2 * size + 1]u16 = undefined;
        weight[n] = std.math.maxInt(u32);
        weight[n + 1] = std.math.maxInt(u32);
        var leaf: usize = 0;
        var node: usize = n + 1;
        for (n + 1..2 * n) |fresh| {
            var sum: u32 = 0;
            for (0..2) |_| {
                const side = if (weight[leaf] <= weight[node]) &leaf else &node;
                sum += weight[side.*];
                parent[side.*] = @intCast(fresh);
                side.* += 1;
            }
            weight[fresh] = sum;
            weight[fresh + 1] = std.math.maxInt(u32);
        }
        var level: [2 * size]u8 = undefined;
        level[2 * n - 1] = 0;
        var deepest: u8 = 0;
        var i = 2 * n - 1;
        while (i > n + 1) {
            i -= 1;
            level[i] = level[parent[i]] +| 1;
        }
        for (level[0..n], parent[0..n]) |*l, above| {
            l.* = level[above] +| 1;
            deepest = @max(deepest, l.*);
        }
        if (deepest > cap) continue;
        for (symbol[0..n], level[0..n]) |sym, depth| out[sym] = depth;
        return n;
    }
}

/// Ascending counts. With `strict`, ties are broken by descending symbol. Without it only
/// counts are compared, and ties land wherever the encoder's unstable gapped insertion sort,
/// with these exact gaps, leaves them.
inline fn sortLeaves(
    comptime size: usize,
    histogram: *const [size]u32,
    floor: u32,
    comptime strict: u1,
    symbol: *[size]u16,
    weight: *[2 * size + 1]u32,
) usize {
    // Counts need 18 bits even when raised to `floor`; 512 - symbol keeps the scan order.
    var items: [size]u32 = undefined;
    var n: usize = 0;
    var i: usize = size;
    while (i > 0) {
        i -= 1;
        items[n] = @max(histogram[i], floor) << 9 | @as(u32, @intCast(size - 1 - i));
        n += @intFromBool(histogram[i] != 0);
    }
    const drop: u5 = if (strict == 1) 0 else 9;
    const gaps = [_]usize{ 132, 57, 23, 10, 4, 1 };
    for (gaps[if (strict == 1 or n < 13) 5 else if (n < 57) 2 else 0..]) |gap| {
        if (gap >= n) continue;
        for (gap..n) |at| {
            const item = items[at];
            var k = at;
            while (k >= gap and items[k - gap] >> drop > item >> drop) : (k -= gap) items[k] = items[k - gap];
            items[k] = item;
        }
    }
    for (items[0..n], symbol[0..n], weight[0..n]) |item, *sym, *w| {
        sym.* = @intCast(size - 1 - (item & 511));
        w.* = item >> 9;
    }
    return n;
}

fn literalBits(histogram: *const [256]u32) usize {
    var depth: [256]u8 = undefined;
    const n = depths(.gapped, 256, histogram, 14, &depth);
    if (n <= 1) return 4 + 8;
    var total: usize = 0;
    for (histogram, depth) |count, d| total += @as(usize, count) * d;
    if (n <= 4) return total + 4 + 8 * n + @intFromBool(n == 4);

    // Static code-length code: 40 bits, then runs.
    total += 40;
    var end: usize = 256;
    while (depth[end - 1] == 0) end -= 1;
    var previous: u8 = 8;
    var i: usize = 0;
    while (i < end) {
        const d = depth[i];
        var run: usize = 1;
        while (i + run < end and depth[i + run] == d) run += 1;
        i += run;
        if (d == 0) {
            total += zeroRun(run);
            continue;
        }
        const plain: usize = if (d > 12) 5 else 4;
        if (d != previous) {
            total += plain;
            run -= 1;
        }
        previous = d;
        total += if (run < 3) run * plain else 6 * repeats(run, 2);
    }
    return total;
}

/// Lower bound on `literalBits`. The payload of an unlimited Huffman code is the sum of its
/// inner weights however ties fall, and the zero runs of the description depend only on
/// which bytes occur.
fn leastLiteralBits(histogram: *const [256]u32) usize {
    const small = 64;
    var tally: [small]u16 = @splat(0);
    var weight: [514]u32 = undefined;
    var n: usize = 0;
    var total: usize = 40;
    var gap: usize = 0;
    for (histogram) |count| {
        if (count == 0) {
            gap += 1;
            continue;
        }
        if (gap > 0) total += 4 + zeroRun(gap);
        gap = 0;
        n += 1;
        if (count < small) tally[count] += 1;
    }
    if (n <= 4) return 0;
    var at: usize = 0;
    for (tally, 0..) |many, w| {
        @memset(weight[at..][0..many], @intCast(w));
        at += many;
    }
    const base = at;
    if (at < n) for (histogram) |count| {
        if (count < small) continue;
        var k = at;
        while (k > base and weight[k - 1] > count) : (k -= 1) weight[k] = weight[k - 1];
        weight[k] = count;
        at += 1;
    };
    weight[n] = std.math.maxInt(u32);
    weight[n + 1] = std.math.maxInt(u32);
    var leaf: usize = 0;
    var node: usize = n + 1;
    for (n + 1..2 * n) |fresh| {
        var sum: u32 = 0;
        for (0..2) |_| {
            const pick = @intFromBool(weight[leaf] <= weight[node]);
            sum += @min(weight[leaf], weight[node]);
            leaf += pick;
            node += 1 - @as(usize, pick);
        }
        weight[fresh] = sum;
        weight[fresh + 1] = std.math.maxInt(u32);
        total += sum;
    }
    return total;
}

fn zeroRun(run: usize) usize {
    return switch (run) {
        1 => 4,
        2 => 8,
        11 => 4 + 7,
        else => 7 * repeats(run, 3),
    };
}

/// Number of chained repeat symbols, each carrying `bits` raw bits, that cover `run` >= 3.
fn repeats(run: usize, comptime bits: u3) usize {
    var left = run - 3;
    var n: usize = 1;
    while (true) : (n += 1) {
        left >>= bits;
        if (left == 0) return n;
        left -= 1;
    }
}

/// Where each of the 64 insert/copy symbols sits in Brotli's 704-symbol alphabet.
const place: [64]u16 = blk: {
    var t: [64]u16 = undefined;
    for (0..8) |i| {
        t[i] = 128 + 8 * i;
        t[8 + i] = 256 + 8 * i;
        t[16 + i] = 448 + 8 * i;
        t[24 + i] = i;
        t[32 + i] = 64 + i;
        t[40 + i] = 128 + i;
        t[48 + i] = 192 + i;
        t[56 + i] = 384 + i;
    }
    break :blk t;
};

/// Alphabet order of the symbols. Slot 40 collides with slot 0 but needs a two-byte copy,
/// which the parse never produces.
const order: [63]u8 = blk: {
    @setEvalBranchQuota(200_000);
    var t: [63]u8 = undefined;
    var n: usize = 0;
    for (0..704) |at| {
        for (place, 0..) |p, i| {
            if (p != at or i == 40) continue;
            t[n] = i;
            n += 1;
        }
    }
    break :blk t;
};

fn commandBits(histogram: *[128]u32) usize {
    // The encoder seeds four symbols so that both trees have at least two leaves.
    // The seeds shape the trees, but no such commands are written.
    const seeds = [_]usize{ 1, 2, 64, 84 };
    for (seeds) |i| histogram[i] += 1;
    var depth: [128]u8 = undefined;
    _ = depths(.descending, 64, histogram[0..64], 15, depth[0..64]);
    _ = depths(.descending, 64, histogram[64..128], 14, depth[64..128]);
    for (seeds) |i| histogram[i] -= 1;
    var total: usize = 0;
    for (histogram, depth) |count, d| total += @as(usize, count) * d;

    var runs: Runs = .{};
    var at: usize = 0;
    for (order) |i| {
        if (depth[i] == 0) continue;
        runs.add(0, place[i] - at);
        runs.add(depth[i], 1);
        at = place[i] + 1;
    }
    total += runs.bits();
    runs = .{};
    for (depth[64..]) |d| runs.add(d, 1);
    return total + runs.bits();
}

/// Run-length view of a depth array, priced as Brotli's adaptive tree description.
const Runs = struct {
    value: [128]u8 = undefined,
    length: [128]u16 = undefined,
    n: usize = 0,

    fn add(self: *Runs, value: u8, length: usize) void {
        if (length == 0) return;
        if (self.n > 0 and self.value[self.n - 1] == value) {
            self.length[self.n - 1] += @intCast(length);
            return;
        }
        self.value[self.n] = value;
        self.length[self.n] = @intCast(length);
        self.n += 1;
    }

    fn bits(self: *Runs) usize {
        if (self.n > 0 and self.value[self.n - 1] == 0) self.n -= 1;
        var zeros: [2]usize = .{ 0, 1 };
        var others: [2]usize = .{ 0, 1 };
        for (self.value[0..self.n], self.length[0..self.n]) |value, length| {
            const group = if (value == 0) &zeros else &others;
            if (length < @as(u16, if (value == 0) 3 else 4)) continue;
            group[0] += length;
            group[1] += 1;
        }
        const pack_zeros = zeros[0] > 2 * zeros[1];
        const pack_others = others[0] > 2 * others[1];

        var symbols: [18]u32 = @splat(0);
        var previous: u8 = 8;
        for (self.value[0..self.n], self.length[0..self.n]) |value, length| {
            var run: usize = length;
            if (value == 0) {
                if (pack_zeros and run == 11) {
                    symbols[0] += 1;
                    run -= 1;
                }
                if (pack_zeros and run >= 3) symbols[17] += @intCast(repeats(run, 3)) else symbols[0] += @intCast(run);
                continue;
            }
            if (pack_others) {
                if (value != previous) {
                    symbols[value] += 1;
                    run -= 1;
                }
                if (run == 7) {
                    symbols[value] += 1;
                    run -= 1;
                }
            }
            if (pack_others and run >= 3) symbols[16] += @intCast(repeats(run, 2)) else symbols[value] += @intCast(run);
            previous = value;
        }

        var depth: [18]u8 = undefined;
        const used = depths(.descending, 18, &symbols, 5, &depth);
        const storage = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
        const width = [6]u8{ 2, 4, 3, 2, 2, 4 };
        var end: usize = 18;
        if (used > 1) while (depth[storage[end - 1]] == 0) {
            end -= 1;
        };
        const skip: usize = if (depth[1] != 0 or depth[2] != 0) 0 else if (depth[3] != 0) 2 else 3;
        var total: usize = 2 + 2 * @as(usize, symbols[16]) + 3 * @as(usize, symbols[17]);
        for (storage[skip..end]) |i| total += width[depth[i]];
        if (used > 1) for (symbols, depth) |count, d| {
            total += count * d;
        };
        return total;
    }
};
