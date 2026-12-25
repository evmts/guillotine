//! Receipts of a batch as `types.Receipt`, with copies of their output and logs.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const threads = @import("engine_pool.zig");

const step: usize = 1024;

/// What the kernels wrote.
pub const Source = struct { receipts: []const abi.Receipt, logs: []const u32, out: []const u32 };

/// Room besides the receipts themselves. The number of topics is an upper bound.
const Need = struct {
    logs: usize = 0,
    topics: usize = 0,
    bytes: usize = 0,

    fn add(self: *Need, receipt: *const abi.Receipt) void {
        const payload = @as(usize, receipt.log_words) -| @as(usize, receipt.log_count) * abi.log_header;
        self.logs += receipt.log_count;
        self.topics += payload / 8;
        self.bytes += receipt.out_len + payload * 4;
    }
};

const Job = struct {
    from: Source,
    /// Room of every piece of `step` receipts, later the start of its room.
    needs: []Need,
    receipts: []types.Receipt,
    logs: []types.Log = &.{},
    topics: []u256 = &.{},
    bytes: []u8 = &.{},
    chunks: threads.Chunks,
    corrupt: std.atomic.Value(bool) = .init(false),

    fn measure(job: *Job, _: u32) void {
        while (job.chunks.take()) |range| {
            var need: Need = .{};
            for (job.from.receipts[range.first..range.last]) |*receipt| {
                if (!job.sound(receipt)) return job.corrupt.store(true, .monotonic);
                need.add(receipt);
            }
            job.needs[range.first / step] = need;
        }
    }

    /// The transaction has run and its results lie inside the arenas.
    fn sound(job: *const Job, receipt: *const abi.Receipt) bool {
        const out_end = @as(u64, receipt.out_off) * 4 + receipt.out_len;
        const log_end = @as(u64, receipt.log_off) + receipt.log_words;
        return receipt.status != 0 and out_end <= job.from.out.len * 4 and log_end <= job.from.logs.len;
    }

    fn fill(job: *Job, _: u32) void {
        while (job.chunks.take()) |range| {
            var at = job.needs[range.first / step];
            for (job.from.receipts[range.first..range.last], job.receipts[range.first..range.last]) |*from, *to| {
                const output = std.mem.sliceAsBytes(job.from.out)[@as(usize, from.out_off) * 4 ..][0..from.out_len];
                const created = !std.mem.allEqual(u32, &from.created.w, 0);
                to.* = .{
                    .status = @fromBackingInt(from.status),
                    .gas_used = from.gas_used,
                    .gas_refund = from.gas_refund,
                    .output = job.keep(output, &at),
                    .created = if (created) from.created.wire() else null,
                };
                if (from.log_count == 0) continue;
                to.logs = job.logsOf(from, &at) orelse return job.corrupt.store(true, .monotonic);
            }
        }
    }

    fn keep(job: *Job, data: []const u8, at: *Need) []const u8 {
        const room = job.bytes[at.bytes..][0..data.len];
        @memcpy(room, data);
        at.bytes += data.len;
        return room;
    }

    /// Copies the logs of a receipt, or returns null when their headers contradict its size.
    fn logsOf(job: *Job, receipt: *const abi.Receipt, at: *Need) ?[]const types.Log {
        var words = job.from.logs[receipt.log_off..][0..receipt.log_words];
        const logs = job.logs[at.logs..][0..receipt.log_count];
        at.logs += logs.len;
        for (logs) |*log| {
            if (words.len < abi.log_header or words[5] > 4) return null;
            const addr: abi.Addr = .{ .w = words[0..5].* };
            const topic_words = words[5] * 8;
            const len: usize = words[6];
            const size = abi.log_header + topic_words + (len + 3) / 4;
            if (words.len < size) return null;
            const topics = job.topics[at.topics..][0..words[5]];
            at.topics += topics.len;
            for (topics, 0..) |*topic, i| topic.* = @bitCast(words[abi.log_header + 8 * i ..][0..8].*);
            const data = std.mem.sliceAsBytes(words[abi.log_header + topic_words .. size])[0..len];
            log.* = .{ .address = addr.wire(), .topics = topics, .data = job.keep(data, at) };
            words = words[size..];
        }
        return logs;
    }
};

/// Converts all receipts. The result is one block per kind of item, so `allocator` is best an arena.
pub fn decode(pool: *threads.Pool, allocator: std.mem.Allocator, from: Source) ![]types.Receipt {
    const count = from.receipts.len;
    const needs = try allocator.alloc(Need, count / step + 1);
    defer allocator.free(needs);
    @memset(needs, .{});
    const receipts = try allocator.alloc(types.Receipt, count);
    errdefer allocator.free(receipts);
    var job: Job = .{
        .from = from,
        .needs = needs,
        .receipts = receipts,
        .chunks = .{ .len = count, .step = step },
    };
    run(pool, &job, Job.measure);
    if (job.corrupt.load(.monotonic)) return error.CorruptReceipt;
    var total: Need = .{};
    for (needs) |*need| {
        const size = need.*;
        need.* = total;
        total.logs += size.logs;
        total.topics += size.topics;
        total.bytes += size.bytes;
    }
    job.logs = try allocator.alloc(types.Log, total.logs);
    errdefer allocator.free(job.logs);
    job.topics = try allocator.alloc(u256, total.topics);
    errdefer allocator.free(job.topics);
    job.bytes = try allocator.alloc(u8, total.bytes);
    errdefer allocator.free(job.bytes);
    job.chunks = .{ .len = count, .step = step };
    run(pool, &job, Job.fill);
    if (job.corrupt.load(.monotonic)) return error.CorruptReceipt;
    return receipts;
}

fn run(pool: *threads.Pool, job: *Job, comptime body: fn (*Job, u32) void) void {
    if (job.receipts.len <= step) body(job, 0) else pool.run(job, body);
}

test "receipts carry output and logs" {
    var pool = try threads.Pool.init(std.testing.allocator, 3);
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // A log with one topic and five bytes, then a log without topics and data.
    var logs: [40]u32 = @splat(0);
    logs[10..][0..7].* = .{ 1, 0, 0, 0, 0, 1, 5 };
    logs[17] = 42;
    logs[25..][0..2].* = .{ 0x64636261, 0x65 };
    logs[27..][0..7].* = .{ 2, 0, 0, 0, 0, 0, 0 };
    const out = [_]u32{ 0, 0x44434241, 0x45 };
    const receipts = try arena.allocator().alloc(abi.Receipt, 3000);
    for (receipts, 0..) |*receipt, i| {
        receipt.* = .{ .status = 1, .gas_used = @intCast(i), .out_off = 1, .out_len = @intCast(i % 6) };
        if (i % 2 == 0) {
            receipt.log_off = 10;
            receipt.log_count = 2;
            receipt.log_words = 24;
        }
        if (i % 5 == 0) receipt.created = .{ .w = .{ 9, 0, 0, 0, 0 } };
    }
    const source: Source = .{ .receipts = receipts, .logs = &logs, .out = &out };
    for (try decode(&pool, arena.allocator(), source), 0..) |receipt, i| {
        try std.testing.expectEqual(i, receipt.gas_used);
        try std.testing.expectEqualStrings("ABCDE"[0 .. i % 6], receipt.output);
        try std.testing.expectEqual(i % 5 == 0, receipt.created != null);
        try std.testing.expectEqual(@as(usize, if (i % 2 == 0) 2 else 0), receipt.logs.len);
        if (receipt.logs.len == 0) continue;
        try std.testing.expectEqualStrings("abcde", receipt.logs[0].data);
        try std.testing.expectEqualSlices(u256, &.{42}, receipt.logs[0].topics);
        try std.testing.expectEqual(@as(u8, 2), receipt.logs[1].address[19]);
        try std.testing.expectEqual(@as(usize, 0), receipt.logs[1].data.len);
    }
    receipts[7].out_off = 3;
    receipts[7].out_len = 1;
    try std.testing.expectError(error.CorruptReceipt, decode(&pool, arena.allocator(), source));
}
