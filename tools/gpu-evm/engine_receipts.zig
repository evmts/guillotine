//! Receipts of a batch as `types.Receipt`, with copies of their output and logs.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const threads = @import("engine_pool.zig");

const step: usize = 1024;
/// Below this receipt count, single-threaded decoding avoids two pthread wakeup barriers.
const parallel_min: usize = 16384;
const stack_chunks: usize = 64;

/// What the kernels wrote.
pub const Source = struct { receipts: []const abi.Receipt, logs: []const u32, out: []const u32 };

/// Exact room besides the receipts themselves.
const Need = struct {
    logs: usize = 0,
    topics: usize = 0,
    bytes: usize = 0,
};

fn hasCreated(addr: *const abi.Addr) bool {
    return (addr.w[0] | addr.w[1] | addr.w[2] | addr.w[3] | addr.w[4]) != 0;
}

/// Validates a receipt and adds its exact log, topic and payload byte counts to `need`.
fn measureReceipt(from: Source, receipt: *const abi.Receipt, need: *Need) bool {
    const out_end = @as(u64, receipt.out_off) * 4 + receipt.out_len;
    const log_end = @as(u64, receipt.log_off) + receipt.log_words;
    if (receipt.status == 0 or out_end > @as(u64, from.out.len) * 4 or log_end > from.logs.len) return false;
    need.bytes += receipt.out_len;
    if (receipt.log_count == 0) return true;
    need.logs += receipt.log_count;
    var words = from.logs[receipt.log_off..][0..receipt.log_words];
    for (0..receipt.log_count) |_| {
        if (words.len < abi.log_header or words[5] > 4) return false;
        const topic_count: usize = words[5];
        const len: usize = words[6];
        const size: u64 = @as(u64, abi.log_header) + @as(u64, topic_count) * 8 + (@as(u64, len) + 3) / 4;
        if (words.len < size) return false;
        need.topics += topic_count;
        need.bytes += len;
        words = words[@intCast(size)..];
    }
    return true;
}

fn keepBytes(bytes: []u8, data: []const u8, at: *Need) []const u8 {
    if (data.len == 0) return &.{};
    const room = bytes[at.bytes..][0..data.len];
    @memcpy(room, data);
    at.bytes += data.len;
    return room;
}

/// Copies the logs of a receipt, or returns null when their headers contradict its size.
fn copyLogs(
    from: Source,
    logs_buf: []types.Log,
    topics_buf: []u256,
    bytes_buf: []u8,
    receipt: *const abi.Receipt,
    at: *Need,
) ?[]const types.Log {
    if (at.logs + receipt.log_count > logs_buf.len) return null;
    var words = from.logs[receipt.log_off..][0..receipt.log_words];
    const logs = logs_buf[at.logs..][0..receipt.log_count];
    at.logs += logs.len;
    for (logs) |*log| {
        if (words.len < abi.log_header or words[5] > 4) return null;
        const addr: abi.Addr = .{ .w = words[0..5].* };
        const topic_count: usize = words[5];
        const topic_words = topic_count * 8;
        const len: usize = words[6];
        const size_u64: u64 = @as(u64, abi.log_header) + @as(u64, topic_words) + (@as(u64, len) + 3) / 4;
        if (words.len < size_u64) return null;
        if (at.topics + topic_count > topics_buf.len or at.bytes + len > bytes_buf.len) return null;
        const size: usize = @intCast(size_u64);
        const topics = topics_buf[at.topics..][0..topic_count];
        at.topics += topics.len;
        for (topics, 0..) |*topic, i| topic.* = @bitCast(words[abi.log_header + 8 * i ..][0..8].*);
        const data = std.mem.sliceAsBytes(words[abi.log_header + topic_words .. size])[0..len];
        log.* = .{ .address = addr.wire(), .topics = topics, .data = keepBytes(bytes_buf, data, at) };
        words = words[size..];
    }
    return logs;
}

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
                if (!measureReceipt(job.from, receipt, &need)) return job.corrupt.store(true, .monotonic);
            }
            job.needs[range.first / step] = need;
        }
    }

    fn fillPlain(job: *Job, _: u32) void {
        while (job.chunks.take()) |range| {
            for (job.from.receipts[range.first..range.last], job.receipts[range.first..range.last]) |*from, *to| {
                to.* = .{
                    .status = @fromBackingInt(from.status),
                    .gas_used = from.gas_used,
                    .gas_refund = from.gas_refund,
                    .created = if (hasCreated(&from.created)) from.created.wire() else null,
                };
            }
        }
    }

    fn fill(job: *Job, _: u32) void {
        const out_bytes = std.mem.sliceAsBytes(job.from.out);
        while (job.chunks.take()) |range| {
            var at = job.needs[range.first / step];
            for (job.from.receipts[range.first..range.last], job.receipts[range.first..range.last]) |*from, *to| {
                const output: []const u8 = if (from.out_len == 0)
                    &.{}
                else
                    keepBytes(job.bytes, out_bytes[@as(usize, from.out_off) * 4 ..][0..from.out_len], &at);
                to.* = .{
                    .status = @fromBackingInt(from.status),
                    .gas_used = from.gas_used,
                    .gas_refund = from.gas_refund,
                    .output = output,
                    .created = if (hasCreated(&from.created)) from.created.wire() else null,
                };
                if (from.log_count == 0) continue;
                to.logs = copyLogs(job.from, job.logs, job.topics, job.bytes, from, &at) orelse {
                    return job.corrupt.store(true, .monotonic);
                };
            }
        }
    }
};

/// Single-threaded decode: writes scalar fields during the sizing pass so batches with no output or
/// logs finish in one streaming pass and zero extra allocations.
fn decodeSerial(allocator: std.mem.Allocator, from: Source) ![]types.Receipt {
    const receipts = try allocator.alloc(types.Receipt, from.receipts.len);
    errdefer allocator.free(receipts);
    var total: Need = .{};
    for (from.receipts, receipts) |*src, *dst| {
        if (!measureReceipt(from, src, &total)) return error.CorruptReceipt;
        dst.* = .{
            .status = @fromBackingInt(src.status),
            .gas_used = src.gas_used,
            .gas_refund = src.gas_refund,
            .created = if (hasCreated(&src.created)) src.created.wire() else null,
        };
    }
    if (total.logs == 0 and total.bytes == 0) return receipts;
    const logs: []types.Log = if (total.logs == 0) &.{} else try allocator.alloc(types.Log, total.logs);
    errdefer if (total.logs != 0) allocator.free(logs);
    const topics: []u256 = if (total.topics == 0) &.{} else try allocator.alloc(u256, total.topics);
    errdefer if (total.topics != 0) allocator.free(topics);
    const bytes: []u8 = if (total.bytes == 0) &.{} else try allocator.alloc(u8, total.bytes);
    errdefer if (total.bytes != 0) allocator.free(bytes);
    const out_bytes = std.mem.sliceAsBytes(from.out);
    var at: Need = .{};
    for (from.receipts, receipts) |*src, *dst| {
        if (src.out_len != 0) {
            dst.output = keepBytes(bytes, out_bytes[@as(usize, src.out_off) * 4 ..][0..src.out_len], &at);
        }
        if (src.log_count != 0) {
            dst.logs = copyLogs(from, logs, topics, bytes, src, &at) orelse return error.CorruptReceipt;
        }
    }
    return receipts;
}

/// Converts all receipts. The result is one block per kind of item, so `allocator` is best an arena.
pub fn decode(pool: *threads.Pool, allocator: std.mem.Allocator, from: Source) ![]types.Receipt {
    const count = from.receipts.len;
    if (count <= parallel_min or pool.width() == 1) return decodeSerial(allocator, from);
    const chunk_count = count / step + 1;
    var stack_needs: [stack_chunks]Need = undefined;
    const heap_needs = if (chunk_count > stack_chunks) try allocator.alloc(Need, chunk_count) else null;
    defer if (heap_needs) |slice| allocator.free(slice);
    const needs = if (heap_needs) |slice| slice else stack_needs[0..chunk_count];
    @memset(needs, .{});
    const receipts = try allocator.alloc(types.Receipt, count);
    errdefer allocator.free(receipts);
    var job: Job = .{
        .from = from,
        .needs = needs,
        .receipts = receipts,
        .chunks = .{ .len = count, .step = step },
    };
    pool.run(&job, Job.measure);
    if (job.corrupt.load(.monotonic)) return error.CorruptReceipt;
    var total: Need = .{};
    for (needs) |*need| {
        const size = need.*;
        need.* = total;
        total.logs += size.logs;
        total.topics += size.topics;
        total.bytes += size.bytes;
    }
    job.chunks = .{ .len = count, .step = step };
    if (total.logs == 0 and total.bytes == 0) {
        pool.run(&job, Job.fillPlain);
        return receipts;
    }
    job.logs = if (total.logs == 0) &.{} else try allocator.alloc(types.Log, total.logs);
    errdefer if (total.logs != 0) allocator.free(job.logs);
    job.topics = if (total.topics == 0) &.{} else try allocator.alloc(u256, total.topics);
    errdefer if (total.topics != 0) allocator.free(job.topics);
    job.bytes = if (total.bytes == 0) &.{} else try allocator.alloc(u8, total.bytes);
    errdefer if (total.bytes != 0) allocator.free(job.bytes);
    pool.run(&job, Job.fill);
    if (job.corrupt.load(.monotonic)) return error.CorruptReceipt;
    return receipts;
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

test "decode uses exact log sizing, handles plain receipts and parallel threshold" {
    var pool = try threads.Pool.init(std.testing.allocator, 4);
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // One log with 4 topics and 32 bytes of data: exact footprint avoids 2x topic/data bloat.
    var logs: [64]u32 = @splat(0);
    logs[0..7].* = .{ 7, 0, 0, 0, 0, 4, 32 };
    for (0..4) |t| logs[7 + 8 * t] = @intCast(t + 1);
    logs[39] = 0x11223344;
    const out = [_]u32{0};
    const n = 20_000;
    const receipts = try arena.allocator().alloc(abi.Receipt, n);
    for (receipts, 0..) |*receipt, i| {
        receipt.* = .{ .status = 1, .gas_used = @intCast(21_000 + i), .log_off = 0, .log_count = 1, .log_words = 47 };
    }
    const exact_bytes = n * (@sizeOf(types.Receipt) + @sizeOf(types.Log) + 4 * @sizeOf(u256) + 32) + 4096;
    const slab = try std.testing.allocator.alloc(u8, exact_bytes);
    defer std.testing.allocator.free(slab);
    var fba = std.heap.FixedBufferAllocator.init(slab);
    const decoded = try decode(&pool, fba.allocator(), .{ .receipts = receipts, .logs = &logs, .out = &out });
    try std.testing.expectEqual(@as(usize, n), decoded.len);
    try std.testing.expectEqual(@as(u256, 4), decoded[n - 1].logs[0].topics[3]);

    // Plain receipts (no logs, no output) take the single-pass fast path.
    for (receipts, 0..) |*receipt, i| receipt.* = .{ .status = 1, .gas_used = @intCast(21_000 + i) };
    fba.reset();
    const plain = try decode(&pool, fba.allocator(), .{ .receipts = receipts[0..512], .logs = &logs, .out = &out });
    try std.testing.expectEqual(@as(usize, 512), plain.len);
    try std.testing.expectEqual(@as(usize, 0), plain[0].output.len);
    try std.testing.expectEqual(@as(usize, 0), plain[0].logs.len);

    // Corrupt log header (topic count > 4) fails cleanly during measure.
    logs[5] = 5;
    receipts[0] = .{ .status = 1, .gas_used = 21_000, .log_off = 0, .log_count = 1, .log_words = 47 };
    try std.testing.expectError(error.CorruptReceipt, decode(&pool, arena.allocator(), .{
        .receipts = receipts[0..1],
        .logs = &logs,
        .out = &out,
    }));
}
