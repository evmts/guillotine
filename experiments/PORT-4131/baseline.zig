//! The two reference designs, written against the public API of the owning `voltaire` package
//! (`Rlp.decode`, `EventLog.filterLogsByTopics`, `EventLog.parseEventLog`).
//!
//! * `Original`: what a user can write today: decode each block to an RLP tree, copy it into
//!   `EventLog`s, filter by topics, check the address, parse.
//! * `Improved`: the same materialise-filter-parse architecture at its best: borrowed log data,
//!   arenas, one combined filter that runs before any parsing.
const std = @import("std");
const scope = @import("logscope.zig");
const v = @import("primitives");
const Allocator = std.mem.Allocator;
const EventLog = v.EventLog.EventLog;
const AbiType = @FieldType(v.EventLog.EventInput, "type");
const Data = v.Rlp.Data;

/// `AbiType` has no uint24/int24/uint160/..., so those are widened to the next width it has.
pub fn signature(gpa: Allocator, e: *const scope.Event) !v.EventLog.EventSignature {
    const inputs = try gpa.alloc(v.EventLog.EventInput, e.fields.len);
    errdefer gpa.free(inputs);
    for (inputs, e.fields) |*i, f| i.* = .{ .name = f.name, .indexed = f.indexed, .type = switch (f.kind) {
        .uint => if (f.bits <= 8) .uint8 else if (f.bits <= 16) .uint16 else if (f.bits <= 32) .uint32 else if (f.bits <= 64) .uint64 else if (f.bits <= 128) .uint128 else .uint256,
        .int => if (f.bits <= 8) .int8 else if (f.bits <= 16) .int16 else if (f.bits <= 32) .int32 else if (f.bits <= 64) .int64 else if (f.bits <= 128) .int128 else .int256,
        .address => .address,
        .boolean => .bool,
        .bytes => .bytes,
        .string => .string,
        .fixed => if (f.bits == 256) .bytes32 else return error.UnsupportedType,
    } };
    return .{ .name = e.name, .inputs = inputs };
}

fn toValue(x: v.AbiEncoding.AbiValue, indexed: bool) !scope.Value {
    return switch (x) {
        inline .uint8, .uint16, .uint32, .uint64, .uint128, .uint256 => |n| .{ .uint = n },
        inline .int8, .int16, .int32, .int64, .int128, .int256 => |n| .{ .int = n },
        .address => |a| .{ .address = a.bytes },
        .bool => |b| .{ .boolean = b },
        .bytes32 => |b| .{ .fixed = b },
        .string => |s| .{ .string = s },
        .bytes => |b| if (indexed) .{ .hash = b[0..32].* } else .{ .bytes = b },
        else => error.UnsupportedType,
    };
}

fn parseRow(gpa: Allocator, log: *const EventLog, sig: v.EventLog.EventSignature, indexed: usize, sink: anytype) !void {
    const block: u32 = @intCast(log.block_number.?);
    if (log.topics.len != indexed + 1) return sink.reject(block, error.WrongTopics);
    const parsed = v.EventLog.parseEventLog(gpa, log.*, sig) catch |err| {
        if (err == error.OutOfMemory) return err;
        return sink.reject(block, err);
    };
    defer v.AbiEncoding.freeAbiValues(gpa, parsed);
    var row: [scope.max_fields]scope.Value = undefined;
    for (parsed, sig.inputs, row[0..parsed.len]) |p, i, *r| r.* = try toValue(p, i.indexed);
    try sink.row(block, &log.address.bytes, row[0..parsed.len]);
}

fn list(d: Data, n: ?usize) ![]Data {
    if (d != .List) return error.BadShape;
    if (n) |want| if (d.List.len != want) return error.BadShape;
    return d.List;
}
fn string(d: Data, n: ?usize) ![]const u8 {
    if (d != .String) return error.BadShape;
    if (n) |want| if (d.String.len != want) return error.BadShape;
    return d.String;
}

fn receiptLogs(gpa: Allocator, r: Data, block: u32, out: *std.ArrayList(EventLog)) !void {
    const fields = try list(r, 4);
    _ = try string(fields[0], null);
    _ = try string(fields[1], null);
    _ = try string(fields[2], 256);
    for (try list(fields[3], null)) |l| {
        const parts = try list(l, 3);
        const address = try string(parts[0], 20);
        const topics_in = try list(parts[1], null);
        if (topics_in.len > 4) return error.BadShape;
        for (topics_in) |t| _ = try string(t, 32);
        const body = try string(parts[2], null);
        const topics = try gpa.alloc([32]u8, topics_in.len);
        errdefer gpa.free(topics);
        for (topics, topics_in) |*t, in| t.* = in.String[0..32].*;
        const data = try gpa.dupe(u8, body);
        errdefer gpa.free(data);
        try out.append(gpa, .{
            .address = .{ .bytes = address[0..20].* },
            .topics = topics,
            .data = data,
            .block_number = block,
            .transaction_hash = null,
            .transaction_index = null,
            .log_index = null,
            .removed = false,
        });
    }
}

pub const Original = struct {
    fn free(gpa: Allocator, logs: *std.ArrayList(EventLog)) void {
        for (logs.items) |l| {
            gpa.free(l.topics);
            gpa.free(l.data);
        }
        logs.clearRetainingCapacity();
    }

    fn block(gpa: Allocator, raw: []const u8, n: u32, out: *std.ArrayList(EventLog)) !usize {
        const got = try v.Rlp.decode(gpa, raw, true);
        defer got.data.deinit(gpa);
        for (try list(got.data, null)) |r| switch (r) {
            .List => try receiptLogs(gpa, r, n, out),
            .String => |s| {
                if (s.len < 2 or s[0] >= 0x80) return error.BadShape;
                const inner = try v.Rlp.decode(gpa, s[1..], false);
                defer inner.data.deinit(gpa);
                try receiptLogs(gpa, inner.data, n, out);
            },
        };
        return raw.len - got.remainder.len;
    }

    /// `parseEventLog` and `filterLogsByTopics` take one value per position and no address.
    pub fn select(gpa: Allocator, logs: []const EventLog, f: scope.Filter, sig: v.EventLog.EventSignature, indexed: usize, sink: anytype) !void {
        var want: [4]?[32]u8 = @splat(null);
        var needed: usize = 0;
        for (&want, f.topics, 1..) |*w, l, i| {
            if (l.len > 1) return error.Unsupported;
            if (l.len == 1) {
                w.* = l[0];
                needed = i;
            }
        }
        const hits = try v.EventLog.filterLogsByTopics(gpa, logs, want[0..needed]);
        defer gpa.free(hits);
        for (hits) |*l| {
            const ok = f.addresses.len == 0 or for (f.addresses) |a| {
                if (std.mem.eql(u8, &a, &l.address.bytes)) break true;
            } else false;
            if (ok) try parseRow(gpa, l, sig, indexed, sink);
        }
    }

    pub fn cold(gpa: Allocator, raw: []const u8, f: scope.Filter, sig: v.EventLog.EventSignature, indexed: usize, sink: anytype) !void {
        var logs: std.ArrayList(EventLog) = .empty;
        defer logs.deinit(gpa);
        defer free(gpa, &logs);
        var at: usize = 0;
        var n: u32 = 0;
        while (at < raw.len) : (n += 1) {
            at += try block(gpa, raw[at..], n, &logs);
            try select(gpa, logs.items, f, sig, indexed, sink);
            free(gpa, &logs);
        }
    }
};

pub const Improved = struct {
    const View = struct {
        log: *const EventLog,
        block: u32,
        pub inline fn address(x: *const View) *const [20]u8 {
            return &x.log.address.bytes;
        }
        pub inline fn topicCount(x: *const View) usize {
            return x.log.topics.len;
        }
        pub inline fn topic(x: *const View, i: usize) *const [32]u8 {
            return &x.log.topics[i];
        }
    };
    const Collect = struct {
        arena: Allocator,
        out: *std.ArrayList(EventLog),
        pub fn log(c: @This(), l: *const scope.Log) !void {
            const topics = try c.arena.alloc([32]u8, l.topicCount());
            for (topics, 0..) |*t, i| t.* = l.topic(i).*;
            try c.out.append(c.arena, .{
                .address = .{ .bytes = l.address().* },
                .topics = topics,
                .data = l.data(),
                .block_number = l.block,
                .transaction_hash = null,
                .transaction_index = null,
                .log_index = null,
                .removed = false,
            });
        }
    };

    /// Everything in the archive, retained in `arena`.
    pub fn load(arena: Allocator, raw: []const u8) ![]EventLog {
        var out: std.ArrayList(EventLog) = .empty;
        try scope.walk(raw, Collect{ .arena = arena, .out = &out });
        return out.items;
    }

    pub fn select(gpa: Allocator, logs: []const EventLog, m: *const scope.Matcher, sig: v.EventLog.EventSignature, indexed: usize, sink: anytype) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        for (logs) |*l| {
            const view = View{ .log = l, .block = @intCast(l.block_number.?) };
            if (!m.matches(&view)) continue;
            try parseRow(arena.allocator(), l, sig, indexed, sink);
            _ = arena.reset(.retain_capacity);
        }
    }

    pub fn cold(gpa: Allocator, raw: []const u8, m: *const scope.Matcher, sig: v.EventLog.EventSignature, indexed: usize, sink: anytype) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var at: usize = 0;
        var n: u32 = 0;
        while (at < raw.len) : (n += 1) {
            var out: std.ArrayList(EventLog) = .empty;
            at = try scope.walkBlock(raw, at, n, Collect{ .arena = arena.allocator(), .out = &out });
            try select(gpa, out.items, m, sig, indexed, sink);
            _ = arena.reset(.retain_capacity);
        }
    }
};
