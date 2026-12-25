//! LogScope: typed event queries answered straight from raw, consensus-encoded receipts.
//!
//! Input is a concatenation of blocks. Each block is an RLP list of receipts; a receipt is a
//! legacy RLP list or an EIP-2718 envelope (byte string holding `type || rlp`), with the fields
//! `[status, cumulativeGas, bloom, [[address, [topic...], data]...]]`.
//!
//! * `scan` answers a query in one pass with no allocation and no intermediate object tree.
//! * `Index` keeps 24 bytes per log beside the raw bytes. It only proposes candidates: every
//!   candidate is checked against the raw bytes, so a fingerprint collision costs time, never
//!   a wrong row.
//! * `Event` compiles a Solidity event declaration, any integer width included, into a strict
//!   decoder that rejects non-canonical words instead of guessing.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Address = [20]u8;
pub const Word = [32]u8;

pub const FormatError = error{ Truncated, NonCanonical, BadShape };

// ---------------------------------------------------------------------------------------------
// RLP cursor (borrowing, canonical-form checking)

const Item = struct { list: bool, start: usize, end: usize };

fn item(raw: []const u8, at: usize, limit: usize) FormatError!Item {
    if (at >= limit) return error.Truncated;
    const p = raw[at];
    if (p < 0x80) return .{ .list = false, .start = at, .end = at + 1 };
    const list = p >= 0xc0;
    const short = p - @as(u8, if (list) 0xc0 else 0x80);
    if (short <= 55) {
        if (limit - at - 1 < short) return error.Truncated;
        if (!list and short == 1 and raw[at + 1] < 0x80) return error.NonCanonical;
        return .{ .list = list, .start = at + 1, .end = at + 1 + short };
    }
    const width: usize = short - 55;
    if (limit - at - 1 < width) return error.Truncated;
    if (raw[at + 1] == 0) return error.NonCanonical;
    var len: u64 = 0;
    for (raw[at + 1 ..][0..width]) |b| len = (len << 8) | b;
    if (len < 56) return error.NonCanonical;
    const start = at + 1 + width;
    if (limit - start < len) return error.Truncated;
    return .{ .list = list, .start = start, .end = start + @as(usize, @intCast(len)) };
}

fn expect(raw: []const u8, at: usize, limit: usize, list: bool) FormatError!Item {
    const it = try item(raw, at, limit);
    if (it.list != list) return error.BadShape;
    return it;
}

/// A log borrowed from the raw archive.
pub const Log = struct {
    raw: []const u8,
    block: u32,
    /// Offset of the log's RLP item in the archive.
    at: usize,
    addr_at: usize,
    topics_at: usize,
    topic_count: u8,
    data_start: usize,
    data_end: usize,

    pub inline fn address(l: *const Log) *const Address {
        return l.raw[l.addr_at..][0..20];
    }
    pub inline fn topicCount(l: *const Log) usize {
        return l.topic_count;
    }
    /// Topics are 33-byte RLP strings (0xa0 prefix), so the i-th one sits at a fixed stride.
    pub inline fn topic(l: *const Log, i: usize) *const Word {
        return l.raw[l.topics_at + 33 * i + 1 ..][0..32];
    }
    pub inline fn data(l: *const Log) []const u8 {
        return l.raw[l.data_start..l.data_end];
    }
};

fn readLog(raw: []const u8, at: usize, limit: usize, block: u32) FormatError!struct { log: Log, end: usize } {
    const outer = try expect(raw, at, limit, true);
    const addr = try expect(raw, outer.start, outer.end, false);
    if (addr.end - addr.start != 20) return error.BadShape;
    const topics = try expect(raw, addr.end, outer.end, true);
    const span = topics.end - topics.start;
    if (span % 33 != 0 or span > 4 * 33) return error.BadShape;
    var i = topics.start;
    while (i < topics.end) : (i += 33) if (raw[i] != 0xa0) return error.BadShape;
    const body = try expect(raw, topics.end, outer.end, false);
    if (body.end != outer.end) return error.BadShape;
    return .{ .end = outer.end, .log = .{
        .raw = raw,
        .block = block,
        .at = at,
        .addr_at = addr.start,
        .topics_at = topics.start,
        .topic_count = @intCast(span / 33),
        .data_start = body.start,
        .data_end = body.end,
    } };
}

/// Visit every log of one block. `ctx.log(*const Log) !void` is inlined. Returns the block's end.
pub fn walkBlock(raw: []const u8, at: usize, block: u32, ctx: anytype) !usize {
    const receipts = try expect(raw, at, raw.len, true);
    var r = receipts.start;
    while (r < receipts.end) {
        var receipt = try item(raw, r, receipts.end);
        r = receipt.end;
        if (!receipt.list) {
            if (receipt.end - receipt.start < 2 or raw[receipt.start] >= 0x80) return error.BadShape;
            const envelope_end = receipt.end;
            receipt = try expect(raw, receipt.start + 1, envelope_end, true);
            if (receipt.end != envelope_end) return error.BadShape;
        }
        const status = try expect(raw, receipt.start, receipt.end, false);
        const gas = try expect(raw, status.end, receipt.end, false);
        const bloom = try expect(raw, gas.end, receipt.end, false);
        if (bloom.end - bloom.start != 256) return error.BadShape;
        const logs = try expect(raw, bloom.end, receipt.end, true);
        if (logs.end != receipt.end) return error.BadShape;
        var l = logs.start;
        while (l < logs.end) {
            const got = try readLog(raw, l, logs.end, block);
            l = got.end;
            try ctx.log(&got.log);
        }
    }
    return receipts.end;
}

pub fn walk(raw: []const u8, ctx: anytype) !void {
    var at: usize = 0;
    var block: u32 = 0;
    while (at < raw.len) : (block += 1) at = try walkBlock(raw, at, block, ctx);
}

// ---------------------------------------------------------------------------------------------
// Filter: eth_getLogs semantics (AND across positions, OR inside a position, empty = any)

pub const Filter = struct {
    addresses: []const Address = &.{},
    topics: [4][]const Word = .{ &.{}, &.{}, &.{}, &.{} },
    from_block: u32 = 0,
    to_block: u32 = std.math.maxInt(u32),
};

fn Set(comptime T: type) type {
    return struct {
        const Self = @This();
        list: []const T,
        map: std.AutoHashMapUnmanaged(T, void) = .empty,

        fn init(gpa: Allocator, list: []const T) !Self {
            var s = Self{ .list = list };
            if (list.len > 4) {
                errdefer s.map.deinit(gpa);
                try s.map.ensureTotalCapacity(gpa, @intCast(list.len));
                for (list) |v| s.map.putAssumeCapacity(v, {});
            }
            return s;
        }
        inline fn has(s: *const Self, v: *const T) bool {
            if (s.list.len == 0) return true;
            if (s.list.len > 4) return s.map.contains(v.*);
            for (s.list) |*x| if (std.mem.eql(u8, x, v)) return true;
            return false;
        }
    };
}

/// A filter prepared for repeated tests. Works on any log type with
/// `address() / topicCount() / topic(i)` and a `block` field.
pub const Matcher = struct {
    filter: Filter,
    addresses: Set(Address),
    topics: [4]Set(Word),
    /// Topic positions that are constrained; a log needs at least this many topics.
    needed: usize,

    pub fn init(gpa: Allocator, filter: Filter) !Matcher {
        var m = Matcher{
            .filter = filter,
            .addresses = try .init(gpa, filter.addresses),
            .topics = @splat(.{ .list = &.{} }),
            .needed = 0,
        };
        errdefer m.deinit(gpa);
        for (&m.topics, filter.topics, 1..) |*set, list, n| {
            set.* = try .init(gpa, list);
            if (list.len > 0) m.needed = n;
        }
        return m;
    }
    pub fn deinit(m: *Matcher, gpa: Allocator) void {
        m.addresses.map.deinit(gpa);
        for (&m.topics) |*t| t.map.deinit(gpa);
    }
    pub inline fn matches(m: *const Matcher, log: anytype) bool {
        if (log.topicCount() < m.needed) return false;
        if (!m.addresses.has(log.address())) return false;
        for (0..m.needed) |i| if (!m.topics[i].has(log.topic(i))) return false;
        return log.block >= m.filter.from_block and log.block <= m.filter.to_block;
    }
};

// ---------------------------------------------------------------------------------------------
// Typed events

pub const Value = union(enum) {
    uint: u256,
    int: i256,
    address: Address,
    boolean: bool,
    /// bytesN, left-aligned in its word.
    fixed: Word,
    /// Borrowed from the archive.
    bytes: []const u8,
    string: []const u8,
    /// An indexed dynamic value: only its hash is on chain.
    hash: Word,
};

pub const Kind = enum { uint, int, address, boolean, fixed, bytes, string };
pub const Field = struct { name: []const u8, kind: Kind, bits: u16, indexed: bool };

pub const ParseError = error{ BadDeclaration, UnsupportedType, OutOfMemory };
pub const DecodeError = error{ WrongTopics, BadWord, OutOfBounds, BadUtf8 };

pub const Event = struct {
    name: []const u8,
    fields: []const Field,
    topic0: Word,
    indexed: usize,

    /// Parse e.g. `Transfer(address indexed from, address indexed to, uint256 value)`.
    /// Names borrow from `text`; free with `deinit`.
    pub fn parse(gpa: Allocator, text: []const u8) ParseError!Event {
        const open = std.mem.indexOfScalar(u8, text, '(') orelse return error.BadDeclaration;
        if (open == 0 or text[text.len - 1] != ')') return error.BadDeclaration;
        var fields: std.ArrayList(Field) = .empty;
        errdefer fields.deinit(gpa);
        var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
        hasher.update(text[0 .. open + 1]);
        var indexed: usize = 0;
        const inner = text[open + 1 .. text.len - 1];
        var parts = std.mem.splitScalar(u8, inner, ',');
        while (parts.next()) |part| {
            if (inner.len == 0) break;
            var words = std.mem.tokenizeScalar(u8, part, ' ');
            const type_name = words.next() orelse return error.BadDeclaration;
            var f = try parseType(type_name);
            var next = words.next();
            if (next != null and std.mem.eql(u8, next.?, "indexed")) {
                f.indexed = true;
                indexed += 1;
                next = words.next();
            }
            f.name = next orelse "";
            if (words.next() != null) return error.BadDeclaration;
            if (fields.items.len > 0) hasher.update(",");
            hasher.update(type_name);
            if (std.mem.eql(u8, type_name, "uint") or std.mem.eql(u8, type_name, "int")) hasher.update("256");
            try fields.append(gpa, f);
        }
        if (indexed > 3) return error.BadDeclaration;
        hasher.update(")");
        var e = Event{ .name = text[0..open], .fields = undefined, .topic0 = undefined, .indexed = indexed };
        hasher.final(&e.topic0);
        e.fields = try fields.toOwnedSlice(gpa);
        return e;
    }
    pub fn deinit(e: *Event, gpa: Allocator) void {
        gpa.free(e.fields);
    }

    fn parseType(t: []const u8) ParseError!Field {
        const f = Field{ .name = "", .kind = .uint, .bits = 256, .indexed = false };
        const plain = .{ .{ "address", Kind.address }, .{ "bool", Kind.boolean }, .{ "bytes", Kind.bytes }, .{ "string", Kind.string } };
        inline for (plain) |p| if (std.mem.eql(u8, t, p[0])) return with(f, p[1], 256);
        inline for (.{ .{ "uint", Kind.uint }, .{ "int", Kind.int }, .{ "bytes", Kind.fixed } }) |p| {
            if (std.mem.startsWith(u8, t, p[0])) {
                const digits = t[p[0].len..];
                if (digits.len == 0) return with(f, p[1], 256);
                if (digits[0] == '0') return error.UnsupportedType;
                for (digits) |c| if (!std.ascii.isDigit(c)) return error.UnsupportedType;
                const n = std.fmt.parseInt(u16, digits, 10) catch return error.UnsupportedType;
                if (p[1] == .fixed) return if (n <= 32) with(f, .fixed, n * 8) else error.UnsupportedType;
                return if (n <= 256 and n % 8 == 0) with(f, p[1], n) else error.UnsupportedType;
            }
        }
        return error.UnsupportedType;
    }
    fn with(f: Field, kind: Kind, bits: u16) Field {
        var g = f;
        g.kind = kind;
        g.bits = bits;
        return g;
    }

    /// Decode into `out[0..fields.len]`. Byte values borrow from the archive.
    pub fn decode(e: *const Event, log: *const Log, out: []Value) DecodeError!void {
        // ERC-20 and ERC-721 Transfer share a topic0; the indexed count tells them apart.
        if (log.topicCount() != e.indexed + 1) return error.WrongTopics;
        const data = log.data();
        var topic: usize = 1;
        var head: usize = 0;
        for (e.fields, out[0..e.fields.len]) |f, *v| {
            if (f.indexed) {
                const w = log.topic(topic);
                topic += 1;
                v.* = switch (f.kind) {
                    .bytes, .string => .{ .hash = w.* },
                    else => try word(f, w),
                };
                continue;
            }
            if (data.len - head < 32) return error.OutOfBounds;
            const w = data[head..][0..32];
            head += 32;
            v.* = switch (f.kind) {
                .bytes => .{ .bytes = try tail(data, w) },
                .string => blk: {
                    const s = try tail(data, w);
                    if (!std.unicode.utf8ValidateSlice(s)) return error.BadUtf8;
                    break :blk .{ .string = s };
                },
                else => try word(f, w),
            };
        }
    }

    inline fn word(f: Field, w: *const Word) DecodeError!Value {
        const x = std.mem.readInt(u256, w, .big);
        switch (f.kind) {
            .uint => {
                if (f.bits < 256 and x >> @intCast(f.bits) != 0) return error.BadWord;
                return .{ .uint = x };
            },
            .int => {
                const s: i256 = @bitCast(x);
                const top = s >> @intCast(f.bits - 1);
                if (top != 0 and top != -1) return error.BadWord;
                return .{ .int = s };
            },
            .address => {
                if (x >> 160 != 0) return error.BadWord;
                return .{ .address = w[12..32].* };
            },
            .boolean => {
                if (x > 1) return error.BadWord;
                return .{ .boolean = x == 1 };
            },
            .fixed => {
                if (f.bits < 256 and x << @intCast(f.bits) != 0) return error.BadWord;
                return .{ .fixed = w.* };
            },
            .bytes, .string => return error.BadWord,
        }
    }
    fn tail(data: []const u8, w: *const Word) DecodeError![]const u8 {
        const offset = std.mem.readInt(u256, w, .big);
        if (offset > data.len or data.len - @as(usize, @intCast(offset)) < 32) return error.OutOfBounds;
        const at: usize = @intCast(offset);
        const len = std.mem.readInt(u256, data[at..][0..32], .big);
        const room = data.len - at - 32;
        if (len > room) return error.OutOfBounds;
        const n: usize = @intCast(len);
        if (std.mem.alignForward(usize, n, 32) > room) return error.OutOfBounds;
        return data[at + 32 ..][0..n];
    }
};

pub const max_fields = 16;

inline fn emit(event: *const Event, log: *const Log, sink: anytype) !void {
    var values: [max_fields]Value = undefined;
    if (event.decode(log, &values)) |_| {
        try sink.row(log.block, log.address(), values[0..event.fields.len]);
    } else |err| try sink.reject(log.block, err);
}

/// One pass over the raw bytes, no allocation.
/// `sink.row(block, address, values)` and `sink.reject(block, err)` receive the results in order.
pub fn scan(raw: []const u8, m: *const Matcher, event: *const Event, sink: anytype) !void {
    if (event.fields.len > max_fields) return error.TooManyFields;
    const Ctx = struct {
        m: *const Matcher,
        event: *const Event,
        sink: @TypeOf(sink),
        inline fn log(c: @This(), l: *const Log) !void {
            if (c.m.matches(l)) try emit(c.event, l, c.sink);
        }
    };
    try walk(raw, Ctx{ .m = m, .event = event, .sink = sink });
}

// ---------------------------------------------------------------------------------------------
// Index

pub const Index = struct {
    raw: []const u8,
    /// Offset of each block, plus the end of the archive.
    blocks: []const u64,
    /// By log ordinal: offset of the log in `raw`.
    at: []const u64,
    /// By posting (logs grouped by (address, topic0), chain order within a group).
    ordinal: []const u32,
    prints: [3][]const u32,
    /// Group g holds postings `starts[g]..starts[g + 1]`. Its key is kept only as fingerprints.
    starts: []const u32,
    address_prints: []const u32,
    topic0_prints: []const u32,

    /// XOR of the word's eight lanes: covers left- and right-aligned values alike.
    inline fn fingerprint(w: anytype) u32 {
        const n = @sizeOf(@TypeOf(w.*)) / 4;
        const lanes: @Vector(n, u32) = @bitCast(w.*);
        return @reduce(.Xor, lanes);
    }

    /// Validates the whole archive. `raw` is borrowed and must outlive the index.
    pub fn build(gpa: Allocator, raw: []const u8) !Index {
        const Pair = struct { address: Address, has: bool, topic0: Word };
        const Builder = struct {
            gpa: Allocator,
            at: std.ArrayList(u64) = .empty,
            group: std.ArrayList(u32) = .empty,
            prints: std.ArrayList([3]u32) = .empty,
            pairs: std.AutoArrayHashMapUnmanaged(Pair, u32) = .empty,

            fn log(b: *@This(), l: *const Log) !void {
                const n = l.topicCount();
                const pair = Pair{ .address = l.address().*, .has = n > 0, .topic0 = if (n > 0) l.topic(0).* else @splat(0) };
                const slot = try b.pairs.getOrPut(b.gpa, pair);
                if (!slot.found_existing) slot.value_ptr.* = 0;
                slot.value_ptr.* += 1;
                var p: [3]u32 = @splat(0);
                for (&p, 1..) |*x, i| if (i < n) {
                    x.* = fingerprint(l.topic(i));
                };
                if (b.at.items.len == std.math.maxInt(u32)) return error.TooManyLogs;
                try b.at.append(b.gpa, l.at);
                try b.group.append(b.gpa, @intCast(slot.index));
                try b.prints.append(b.gpa, p);
            }
        };
        var b = Builder{ .gpa = gpa };
        defer {
            b.group.deinit(gpa);
            b.prints.deinit(gpa);
            b.pairs.deinit(gpa);
        }
        errdefer b.at.deinit(gpa);
        var blocks: std.ArrayList(u64) = .empty;
        errdefer blocks.deinit(gpa);
        var pos: usize = 0;
        while (pos < raw.len) {
            const n: u32 = @intCast(blocks.items.len);
            try blocks.append(gpa, pos);
            pos = try walkBlock(raw, pos, n, &b);
        }
        try blocks.append(gpa, raw.len);

        // Counting sort of logs into their groups.
        const count = b.at.items.len;
        const n_groups = b.pairs.count();
        const table = try gpa.alloc(u32, n_groups * 3 + 1);
        errdefer gpa.free(table);
        const starts, const address_prints, const topic0_prints = split(table);
        const cursor = try gpa.alloc(u32, n_groups);
        defer gpa.free(cursor);
        var start: u32 = 0;
        for (b.pairs.keys(), b.pairs.values(), 0..) |*k, n, g| {
            starts[g] = start;
            cursor[g] = start;
            address_prints[g] = fingerprint(&k.address);
            topic0_prints[g] = fingerprint(&k.topic0);
            start += n;
        }
        starts[n_groups] = start;
        const ordinal = try gpa.alloc(u32, count);
        errdefer gpa.free(ordinal);
        const lanes = try gpa.alloc(u32, count * 3);
        errdefer gpa.free(lanes);
        for (b.group.items, b.prints.items, 0..) |g, p, i| {
            const c = cursor[g];
            cursor[g] += 1;
            ordinal[c] = @intCast(i);
            for (0..3) |k| lanes[k * count + c] = p[k];
        }
        const at = try b.at.toOwnedSlice(gpa);
        errdefer gpa.free(at);
        return .{
            .raw = raw,
            .blocks = try blocks.toOwnedSlice(gpa),
            .at = at,
            .ordinal = ordinal,
            .prints = .{ lanes[0..count], lanes[count..][0..count], lanes[2 * count ..][0..count] },
            .starts = starts,
            .address_prints = address_prints,
            .topic0_prints = topic0_prints,
        };
    }
    /// One allocation holds the three group columns; `starts` has one extra entry.
    fn split(table: []u32) struct { []u32, []u32, []u32 } {
        const n = table.len / 3;
        return .{ table[0 .. n + 1], table[n + 1 ..][0..n], table[2 * n + 1 ..][0..n] };
    }
    pub fn deinit(x: *Index, gpa: Allocator) void {
        gpa.free(x.blocks);
        gpa.free(x.at);
        gpa.free(x.ordinal);
        gpa.free(x.prints[0].ptr[0 .. x.at.len * 3]);
        gpa.free(x.starts.ptr[0 .. x.address_prints.len * 3 + 1]);
    }
    pub fn bytes(x: *const Index) usize {
        return x.blocks.len * 8 + x.at.len * 24 + x.address_prints.len * 12 + 4;
    }

    /// Same rows, in the same order, as `scan` on the same bytes.
    pub fn query(x: *const Index, gpa: Allocator, m: *const Matcher, event: *const Event, sink: anytype) !void {
        if (event.fields.len > max_fields) return error.TooManyFields;
        // Candidates are marked by ordinal, which restores chain order without sorting.
        const marks = try gpa.alloc(u64, (x.at.len + 63) / 64);
        defer gpa.free(marks);
        @memset(marks, 0);
        var probes: [5]?Probe = @splat(null);
        defer for (&probes) |*p| if (p.*) |*q| q.deinit(gpa);
        if (m.filter.addresses.len > 0) probes[0] = try .init(gpa, m.filter.addresses);
        for (probes[1..], m.filter.topics) |*p, list| if (list.len > 0) {
            p.* = try .init(gpa, list);
        };
        var groups = Hits(2).init(probes[0..2].*, .{ x.address_prints, x.topic0_prints }, 0, x.address_prints.len);
        while (groups.next()) |g| {
            var postings = Hits(3).init(probes[2..5].*, x.prints, x.starts[g], x.starts[g + 1]);
            while (postings.next()) |i| set(marks, x.ordinal[i]);
        }
        var block: u32 = 0;
        for (marks, 0..) |bits, w| {
            var left = bits;
            while (left != 0) : (left &= left - 1) {
                const at = x.at[w * 64 + @ctz(left)];
                while (x.blocks[block + 1] <= at) block += 1;
                const got = try readLog(x.raw, @intCast(at), x.raw.len, block);
                if (m.matches(&got.log)) try emit(event, &got.log, sink);
            }
        }
    }

    const lanes_n = 16;
    const Lane = @Vector(lanes_n, u32);

    /// Positions in `start..end` where every column passes its probe (null passes all).
    fn Hits(comptime n: usize) type {
        return struct {
            probes: [n]?Probe,
            columns: [n][]const u32,
            /// First position not yet tested; `hit` holds passes in the 16 before it.
            at: usize,
            end: usize,
            hit: u16 = 0,

            fn init(probes: [n]?Probe, columns: [n][]const u32, start: usize, end: usize) @This() {
                return .{ .probes = probes, .columns = columns, .at = start, .end = end };
            }
            inline fn next(s: *@This()) ?usize {
                while (s.hit == 0) {
                    if (s.at + lanes_n > s.end) return s.slow();
                    s.hit = std.math.maxInt(u16);
                    for (&s.probes, s.columns) |*p, col| if (p.*) |*q| {
                        s.hit &= q.many(col[s.at..][0..lanes_n].*);
                    };
                    s.at += lanes_n;
                }
                defer s.hit &= s.hit - 1;
                return s.at - lanes_n + @ctz(s.hit);
            }
            fn slow(s: *@This()) ?usize {
                while (s.at < s.end) {
                    const i = s.at;
                    s.at += 1;
                    for (&s.probes, s.columns) |*p, col| {
                        if (p.*) |*q| if (!q.one(col[i])) break;
                    } else return i;
                }
                return null;
            }
        };
    }
    inline fn set(marks: []u64, n: u32) void {
        marks[n / 64] |= @as(u64, 1) << @intCast(n % 64);
    }

    /// Membership of a fingerprint in a topic list: a vector compare for one value,
    /// a 64 Kbit table for more.
    const Probe = struct {
        single: u32,
        table: ?[]u64,
        fn init(gpa: Allocator, list: anytype) !Probe {
            if (list.len == 1) return .{ .single = fingerprint(&list[0]), .table = null };
            const t = try gpa.alloc(u64, 1024);
            @memset(t, 0);
            for (list) |*w| set(t, fingerprint(w) & 0xffff);
            return .{ .single = 0, .table = t };
        }
        fn deinit(p: *Probe, gpa: Allocator) void {
            if (p.table) |t| gpa.free(t);
        }
        inline fn one(p: *const Probe, v: u32) bool {
            const t = p.table orelse return v == p.single;
            const low = v & 0xffff;
            return t[low / 64] >> @intCast(low % 64) & 1 == 1;
        }
        inline fn many(p: *const Probe, v: Lane) u16 {
            if (p.table == null) return @bitCast(v == @as(Lane, @splat(p.single)));
            var hit: u16 = 0;
            const a: [lanes_n]u32 = v;
            for (a, 0..) |y, i| hit |= @as(u16, @intFromBool(p.one(y))) << @intCast(i);
            return hit;
        }
    };
};

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "event declarations hash to their published topic0" {
    var e = try Event.parse(testing.allocator, "Transfer(address indexed from, address indexed to, uint value)");
    defer e.deinit(testing.allocator);
    var want: Word = undefined;
    _ = try std.fmt.hexToBytes(&want, "ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef");
    try testing.expectEqual(want, e.topic0);
    try testing.expectEqual(@as(usize, 2), e.indexed);
}

test "unsupported and malformed declarations are errors, not guesses" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "E(uint7)", "E(uint264)", "E(uint0)", "E(bytes33)", "E(address[])", "E(uint256[2] a)", "E(fixed)" }) |t|
        try testing.expectError(error.UnsupportedType, Event.parse(gpa, t));
    for ([_][]const u8{ "E", "(uint8)", "E(uint8", "E(uint8 a b)", "E(uint8,)", "E(bool indexed a,bool indexed b,bool indexed c,bool indexed d)" }) |t|
        try testing.expectError(error.BadDeclaration, Event.parse(gpa, t));
    var e = try Event.parse(gpa, "E()");
    e.deinit(gpa);
}

test "words are checked at every width boundary" {
    const F = struct {
        fn f(kind: Kind, bits: u16) Field {
            return .{ .name = "", .kind = kind, .bits = bits, .indexed = false };
        }
        fn w(x: u256) Word {
            var out: Word = undefined;
            std.mem.writeInt(u256, &out, x, .big);
            return out;
        }
    };
    const neg: u256 = @bitCast(@as(i256, -887272));
    try testing.expectEqual(@as(i256, -887272), (try Event.word(F.f(.int, 24), &F.w(neg))).int);
    try testing.expectError(error.BadWord, Event.word(F.f(.int, 24), &F.w(1 << 23)));
    try testing.expectEqual(@as(i256, 1 << 23) - 1, (try Event.word(F.f(.int, 24), &F.w((1 << 23) - 1))).int);
    try testing.expectError(error.BadWord, Event.word(F.f(.uint, 160), &F.w(1 << 160)));
    try testing.expectError(error.BadWord, Event.word(F.f(.address, 256), &F.w(1 << 160)));
    try testing.expectError(error.BadWord, Event.word(F.f(.boolean, 256), &F.w(2)));
    try testing.expectError(error.BadWord, Event.word(F.f(.fixed, 32), &F.w(1)));
    try testing.expectEqual(std.math.maxInt(u256), (try Event.word(F.f(.uint, 256), &F.w(std.math.maxInt(u256)))).uint);
}

test "non-canonical RLP is refused" {
    const cases = [_]struct { []const u8, FormatError }{
        .{ &.{ 0x81, 0x05 }, error.NonCanonical }, // single byte written long
        .{ &.{ 0xb8, 0x01, 0x80 }, error.NonCanonical }, // long form for a short string
        .{ &.{ 0xb9, 0x00, 0x40 }, error.NonCanonical }, // leading zero in the length
        .{ &.{ 0x83, 1, 2 }, error.Truncated },
        .{ &.{ 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, error.Truncated },
        .{ &.{}, error.Truncated },
    };
    for (cases) |c| try testing.expectError(c[1], item(c[0], 0, c[0].len));
}
