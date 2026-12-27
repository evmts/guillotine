//! Receipts of a batch as `types.Receipt`, with copies of their output and logs.
const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const types = @import("types.zig");
const threads = @import("engine_pool.zig");
const kernels = @import("engine_kernels.zig");

comptime {
    std.debug.assert(@sizeOf(u256) == 32 and builtin.cpu.arch.endian() == .little);
}

const step: usize = 1024;
/// Below this receipt count, single-threaded decoding avoids pthread wakeup barriers for plain batches.
const parallel_min: usize = 16384;
const stack_chunks: usize = 64;
const known_stack_chunks: usize = 256;

/// What the kernels wrote. All slices, including iterator results, borrow the flight.
pub const Source = struct {
    receipts: []const abi.Receipt,
    logs: []const u32,
    out: []const u32,

    /// Iterate in emission order without allocating. Also safe on an unchecked view.
    pub fn logIterator(self: Source, index: usize) !LogIterator {
        if (index >= self.receipts.len) return error.CorruptReceipt;
        const item = &self.receipts[index];
        if (@as(u64, item.log_off) + item.log_words > self.logs.len) return error.CorruptReceipt;
        return .{ .words = self.logs[item.log_off..][0..item.log_words], .remaining = item.log_count };
    }
};

pub const LogView = struct {
    address: types.Address,
    // Logs start on a word boundary. A topic need not be aligned for a native u256.
    topics: []align(4) const u256,
    data: []const u8,
};

pub const LogIterator = struct {
    words: []const u32,
    remaining: u32,

    pub fn next(self: *LogIterator) !?LogView {
        if (self.remaining == 0) {
            if (self.words.len != 0) return error.CorruptReceipt;
            return null;
        }
        const event = readLog(&self.words) orelse return error.CorruptReceipt;
        self.remaining -= 1;
        return event;
    }
};

inline fn readLog(rest: *[]const u32) ?LogView {
    const words = rest.*;
    if (words.len < abi.log_header or words[5] > 4) return null;
    const payload = abi.log_header + @as(usize, words[5]) * 8;
    const len: usize = words[6];
    const size = payload + (len + 3) / 4;
    if (size > words.len) return null;
    const addr: abi.Addr = .{ .w = words[0..5].* };
    rest.* = words[size..];
    return .{
        .address = addr.wire(),
        .topics = @ptrCast(words[abi.log_header..payload]),
        .data = std.mem.sliceAsBytes(words[payload..size])[0..len],
    };
}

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
    if (receipt.log_count == 0) return receipt.log_words == 0;
    need.logs += receipt.log_count;
    var words = from.logs[receipt.log_off..][0..receipt.log_words];
    for (0..receipt.log_count) |_| {
        const event = readLog(&words) orelse return false;
        need.topics += event.topics.len;
        need.bytes += event.data.len;
    }
    return words.len == 0;
}

/// Checks the borrowed ABI data without allocating or copying payloads. Chunk totals are optional;
/// mismatched or flagged parts use the same whole-batch fallback as `decodeKnown`.
pub fn validate(from: Source, parts: ?[]const kernels.FeePart) !void {
    const count = from.receipts.len;
    if (count == 0) return;
    const chunk_step: usize = kernels.fee_chunk;
    const chunks = count / chunk_step + @intFromBool(count % chunk_step != 0);
    var known = parts;
    if (known) |totals| {
        if (totals.len != chunks) {
            known = null;
        } else {
            for (totals) |part| {
                if (part.corrupt != 0) {
                    known = null;
                    break;
                }
            }
        }
    }
    var first: usize = 0;
    var idx: usize = 0;
    while (first < count) : (idx += 1) {
        const last = first + @min(chunk_step, count - first);
        var need: Need = .{};
        for (from.receipts[first..last]) |*receipt| {
            if (!measureReceipt(from, receipt, &need)) return error.CorruptReceipt;
        }
        if (known) |totals| {
            const part = totals[idx];
            if (need.logs != part.logs or need.bytes != part.bytes or need.topics != part.topics)
                return error.CorruptReceipt;
        }
        first = last;
    }
}

fn keepBytes(bytes: []u8, data: []const u8, at: *Need) []const u8 {
    if (data.len == 0) return &.{};
    const room = bytes[at.bytes..][0..data.len];
    if (data.len == 32) {
        room[0..32].* = data[0..32].*;
    } else {
        @memcpy(room, data);
    }
    at.bytes += data.len;
    return room;
}

fn keepBytesChecked(bytes: []u8, data: []const u8, at: *Need) ?[]const u8 {
    if (data.len == 0) return &.{};
    if (at.bytes + data.len > bytes.len) return null;
    const room = bytes[at.bytes..][0..data.len];
    if (data.len == 32) {
        room[0..32].* = data[0..32].*;
    } else {
        @memcpy(room, data);
    }
    at.bytes += data.len;
    return room;
}

fn fillPlainKnownRange(from: Source, receipts: []types.Receipt, first: usize, last: usize) bool {
    const out_cap: u64 = @as(u64, from.out.len) * 4;
    const log_cap: u64 = from.logs.len;
    for (from.receipts[first..last], receipts[first..last]) |*src, *dst| {
        if (src.status == 0 or src.out_len != 0 or src.log_count != 0 or src.log_words != 0) return false;
        if (@as(u64, src.out_off) * 4 > out_cap or @as(u64, src.log_off) + src.log_words > log_cap) return false;
        dst.* = .{
            .status = @fromBackingInt(src.status),
            .gas_used = src.gas_used,
            .gas_refund = src.gas_refund,
            .created = if (hasCreated(&src.created)) src.created.wire() else null,
        };
    }
    return true;
}

fn fillChunkKnown(
    from: Source,
    receipts: []types.Receipt,
    logs_buf: []types.Log,
    topics_buf: []u256,
    bytes_buf: []u8,
    first: usize,
    last: usize,
    start: Need,
    end: Need,
) bool {
    const out_bytes = std.mem.sliceAsBytes(from.out);
    const out_cap: u64 = @as(u64, from.out.len) * 4;
    const log_cap: u64 = from.logs.len;
    var at = start;
    for (from.receipts[first..last], receipts[first..last]) |*src, *dst| {
        const out_end = @as(u64, src.out_off) * 4 + src.out_len;
        const log_end = @as(u64, src.log_off) + src.log_words;
        if (src.status == 0 or out_end > out_cap or log_end > log_cap) return false;
        const output: []const u8 = if (src.out_len == 0)
            &.{}
        else
            keepBytesChecked(bytes_buf[0..end.bytes], out_bytes[@as(usize, src.out_off) * 4 ..][0..src.out_len], &at) orelse return false;
        dst.* = .{
            .status = @fromBackingInt(src.status),
            .gas_used = src.gas_used,
            .gas_refund = src.gas_refund,
            .output = output,
            .created = if (hasCreated(&src.created)) src.created.wire() else null,
        };
        if (src.log_count == 0) {
            if (src.log_words != 0) return false;
            continue;
        }
        dst.logs = copyLogs(from, logs_buf[0..end.logs], topics_buf[0..end.topics], bytes_buf[0..end.bytes], src, &at) orelse return false;
    }
    return at.logs == end.logs and at.topics == end.topics and at.bytes == end.bytes;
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
        const event = readLog(&words) orelse return null;
        if (at.topics + event.topics.len > topics_buf.len or at.bytes + event.data.len > bytes_buf.len) return null;
        const topics = topics_buf[at.topics..][0..event.topics.len];
        at.topics += topics.len;
        @memcpy(std.mem.sliceAsBytes(topics), std.mem.sliceAsBytes(event.topics));
        log.* = .{ .address = event.address, .topics = topics, .data = keepBytes(bytes_buf, event.data, at) };
    }
    if (words.len != 0) return null;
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

    fn fillPlainKnown(job: *Job, _: u32) void {
        while (job.chunks.take()) |range| {
            if (!fillPlainKnownRange(job.from, job.receipts, range.first, range.last)) {
                return job.corrupt.store(true, .monotonic);
            }
        }
    }

    fn fillKnown(job: *Job, _: u32) void {
        while (job.chunks.take()) |range| {
            const idx = range.first / kernels.fee_chunk;
            if (!fillChunkKnown(
                job.from,
                job.receipts,
                job.logs,
                job.topics,
                job.bytes,
                range.first,
                range.last,
                job.needs[idx],
                job.needs[idx + 1],
            )) {
                return job.corrupt.store(true, .monotonic);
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

/// One-pass decode using exact per-256-receipt log/topic/byte totals produced by the GPU commit kernel.
/// Validates every receipt and chunk total; falls back to `decode` if any chunk was flagged corrupt.
pub fn decodeKnown(
    pool: *threads.Pool,
    allocator: std.mem.Allocator,
    from: Source,
    parts: []const kernels.FeePart,
) ![]types.Receipt {
    const count = from.receipts.len;
    if (count == 0) return allocator.alloc(types.Receipt, 0);
    const chunk_step: usize = kernels.fee_chunk;
    const chunk_count = (count + chunk_step - 1) / chunk_step;
    if (parts.len != chunk_count) return decode(pool, allocator, from);
    var stack_needs: [known_stack_chunks + 1]Need = undefined;
    const heap_needs = if (chunk_count + 1 > stack_needs.len) try allocator.alloc(Need, chunk_count + 1) else null;
    defer if (heap_needs) |slice| allocator.free(slice);
    const needs = if (heap_needs) |slice| slice else stack_needs[0 .. chunk_count + 1];
    var total: Need = .{};
    for (parts, 0..) |*part, idx| {
        if (part.corrupt != 0) return decode(pool, allocator, from);
        needs[idx] = total;
        total.logs += part.logs;
        total.topics += part.topics;
        total.bytes += part.bytes;
    }
    needs[chunk_count] = total;

    // The producer reserves disjoint records. Synthetic sources can share
    // spans across receipts, so remeasure unusual totals before allocating
    // from device counts. A late corrupt flag above still discards all totals.
    if (total.topics > 4 * total.logs) return error.CorruptReceipt;
    if (total.logs > from.logs.len / abi.log_header or total.topics > from.logs.len / 8 or
        total.bytes > 4 * (from.logs.len + from.out.len))
        try validate(from, parts);

    const receipts = try allocator.alloc(types.Receipt, count);
    errdefer allocator.free(receipts);
    if (total.logs == 0 and total.bytes == 0) {
        if (count <= parallel_min or pool.width() == 1) {
            if (!fillPlainKnownRange(from, receipts, 0, count)) return error.CorruptReceipt;
            return receipts;
        }
        var plain_job: Job = .{
            .from = from,
            .needs = needs,
            .receipts = receipts,
            .chunks = .{ .len = count, .step = step },
        };
        pool.run(&plain_job, Job.fillPlainKnown);
        if (plain_job.corrupt.load(.monotonic)) return error.CorruptReceipt;
        return receipts;
    }
    const logs: []types.Log = if (total.logs == 0) &.{} else try allocator.alloc(types.Log, total.logs);
    errdefer if (total.logs != 0) allocator.free(logs);
    const topics: []u256 = if (total.topics == 0) &.{} else try allocator.alloc(u256, total.topics);
    errdefer if (total.topics != 0) allocator.free(topics);
    const bytes: []u8 = if (total.bytes == 0) &.{} else try allocator.alloc(u8, total.bytes);
    errdefer if (total.bytes != 0) allocator.free(bytes);

    if (count <= parallel_min or pool.width() == 1) {
        var first: usize = 0;
        var idx: usize = 0;
        while (first < count) : (idx += 1) {
            const last = @min(first + chunk_step, count);
            if (!fillChunkKnown(from, receipts, logs, topics, bytes, first, last, needs[idx], needs[idx + 1])) {
                return error.CorruptReceipt;
            }
            first = last;
        }
        return receipts;
    }

    var job: Job = .{
        .from = from,
        .needs = needs,
        .receipts = receipts,
        .logs = logs,
        .topics = topics,
        .bytes = bytes,
        .chunks = .{ .len = count, .step = chunk_step },
    };
    pool.run(&job, Job.fillKnown);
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

test "GPU chunk sizing validates offsets and confines writes to the assigned chunk" {
    var pool = try threads.Pool.init(std.testing.allocator, 2);
    defer pool.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var receipts: [257]abi.Receipt = @splat(.{ .status = 1 });
    const data = [_]u32{0x44434241};
    const source: Source = .{ .receipts = &receipts, .logs = &.{}, .out = &data };
    var parts: [2]kernels.FeePart = @splat(.{});
    receipts[256].out_off = 2;
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, &parts));
    receipts[256].out_off = 0;
    receipts[255].out_len = 2;
    receipts[256].out_len = 1;
    parts[0].bytes = 2;
    parts[1].bytes = 1;
    const good = try decodeKnown(&pool, arena.allocator(), source, &parts);
    try std.testing.expectEqualStrings("AB", good[255].output);
    try std.testing.expectEqualStrings("A", good[256].output);
    // A consistent grand total does not make a too-small chunk safe for another worker.
    parts[0].bytes = 1;
    parts[1].bytes = 2;
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, &parts));
    var buf: [3]u8 = @splat(0xff);
    var outs: [257]types.Receipt = undefined;
    try std.testing.expect(!fillChunkKnown(source, &outs, &.{}, &.{}, &buf, 0, 256, .{}, .{ .bytes = 1 }));
    try std.testing.expectEqual(@as(u8, 0xff), buf[1]);
    parts[0].corrupt = 1;
    const fallback = try decodeKnown(&pool, arena.allocator(), source, &parts);
    try std.testing.expectEqualStrings("AB", fallback[255].output);
}

test "decodeKnown plain fast path and 32-byte ERC-20 style receipts match exact layout" {
    var pool = try threads.Pool.init(std.testing.allocator, 2);
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // Plain receipts (zero logs, zero bytes): serial fast path validates status and zero lengths.
    var plain_src: [300]abi.Receipt = @splat(.{ .status = 1, .gas_used = 21_000 });
    const zero_parts = [_]kernels.FeePart{ .{}, .{} };
    const plain = try decodeKnown(&pool, arena.allocator(), .{ .receipts = &plain_src, .logs = &.{}, .out = &.{} }, &zero_parts);
    try std.testing.expectEqual(@as(usize, 300), plain.len);
    try std.testing.expectEqual(@as(u64, 21_000), plain[299].gas_used);
    try std.testing.expectEqual(@as(usize, 0), plain[0].output.len);
    plain_src[42].out_len = 1;
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), .{
        .receipts = &plain_src,
        .logs = &.{},
        .out = &.{0},
    }, &zero_parts));

    // 32-byte output + 1 log with 3 topics and 32-byte data (ERC-20 Transfer shape).
    var logs_words: [39]u32 = @splat(0);
    const addr = abi.Addr.from(.{
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa,
        0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01, 0x02, 0x03, 0x04, 0x05,
    });
    logs_words[0..5].* = addr.w;
    logs_words[5] = 3;
    logs_words[6] = 32;
    logs_words[7] = 0xdeadbeef;
    logs_words[15] = 0xcafebabe;
    logs_words[23] = 0x12345678;
    logs_words[31] = 0x01020304;
    const out_words = [_]u32{ 0, 0, 0, 0, 0, 0, 0, 0x01000000 };
    const erc20_src: [4]abi.Receipt = @splat(.{
        .status = 1,
        .gas_used = 51_000,
        .out_off = 0,
        .out_len = 32,
        .log_off = 0,
        .log_count = 1,
        .log_words = 39,
    });
    const erc20_parts = [_]kernels.FeePart{.{ .logs = 4, .topics = 12, .bytes = 4 * 64 }};
    const decoded = try decodeKnown(&pool, arena.allocator(), .{
        .receipts = &erc20_src,
        .logs = &logs_words,
        .out = &out_words,
    }, &erc20_parts);
    try std.testing.expectEqual(@as(usize, 4), decoded.len);
    try std.testing.expectEqual(@as(usize, 32), decoded[0].output.len);
    try std.testing.expectEqual(@as(u8, 1), decoded[0].output[31]);
    try std.testing.expectEqualSlices(u8, &addr.wire(), &decoded[0].logs[0].address);
    try std.testing.expectEqual(@as(u256, 0xdeadbeef), decoded[0].logs[0].topics[0]);
    try std.testing.expectEqual(@as(u256, 0xcafebabe), decoded[0].logs[0].topics[1]);
    try std.testing.expectEqual(@as(u256, 0x12345678), decoded[0].logs[0].topics[2]);
    try std.testing.expectEqual(@as(usize, 32), decoded[0].logs[0].data.len);
    try std.testing.expectEqual(@as(u8, 0x04), decoded[0].logs[0].data[0]);
}

test "validate checks every receipt and log without changing decoder acceptance" {
    var pool = try threads.Pool.init(std.testing.allocator, 1);
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = [_]u32{ 0, 0x44434241, 0x45 };
    const base: abi.Receipt = .{
        .status = 1,
        .out_off = 1,
        .out_len = 5,
        .log_off = 1,
        .log_count = 2,
        .log_words = 57,
    };
    for (0..20) |case| {
        _ = arena.reset(.retain_capacity);
        var receipt = base;
        var logs: [59]u32 = @splat(0);
        logs[6] = 1;
        logs[7] = 5;
        logs[23] = 4;
        logs[24] = 1;
        logs[58] = std.math.maxInt(u32);
        switch (case) {
            0 => {},
            1 => receipt.status = std.math.maxInt(u32),
            2 => receipt.log_words += 1,
            3 => receipt.status = 0,
            4 => receipt.out_off = std.math.maxInt(u32),
            5 => receipt.out_len = std.math.maxInt(u32),
            6 => receipt.log_off = std.math.maxInt(u32),
            7 => receipt.log_words = std.math.maxInt(u32),
            8 => receipt.log_count = std.math.maxInt(u32),
            9 => receipt.log_words = abi.log_header - 1,
            10 => receipt.log_words = abi.log_header + 7,
            11 => receipt.log_words = 56,
            12 => logs[6] = 5,
            13 => logs[23] = 5,
            14 => logs[7] = std.math.maxInt(u32),
            15 => logs[24] = std.math.maxInt(u32),
            16 => {
                receipt.out_off = out.len;
                receipt.out_len = 0;
            },
            17 => {
                receipt.out_off = out.len + 1;
                receipt.out_len = 0;
            },
            18 => {
                receipt.log_off = logs.len;
                receipt.log_words = 0;
                receipt.log_count = 0;
            },
            19 => {
                receipt.log_off = logs.len + 1;
                receipt.log_words = 0;
                receipt.log_count = 0;
            },
            else => return error.BadTestCase,
        }
        const source: Source = .{ .receipts = &.{receipt}, .logs = &logs, .out = &out };
        const valid = case <= 1 or case == 16 or case == 18;
        const parts = [_]kernels.FeePart{.{
            .logs = if (case == 18) 0 else 2,
            .topics = if (case == 18) 0 else 5,
            .bytes = if (case == 16) 6 else if (case == 18) 5 else 11,
        }};
        if (valid) {
            try validate(source, null);
            try validate(source, &parts);
            _ = try decode(&pool, arena.allocator(), source);
            _ = try decodeKnown(&pool, arena.allocator(), source, &parts);
        } else {
            try std.testing.expectError(error.CorruptReceipt, validate(source, null));
            try std.testing.expectError(error.CorruptReceipt, validate(source, &parts));
            try std.testing.expectError(error.CorruptReceipt, decode(&pool, arena.allocator(), source));
            try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, &parts));
        }
    }
}

test "validate preserves plain totals and whole batch fallback across chunk boundaries" {
    var pool = try threads.Pool.init(std.testing.allocator, 1);
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var receipts: [513]abi.Receipt = @splat(.{ .status = 1 });
    const out = [_]u32{0x44434241};
    const source: Source = .{ .receipts = &receipts, .logs = &.{}, .out = &out };
    var parts: [4]kernels.FeePart = @splat(.{});
    // Even plain batches cannot have topics without logs.
    parts[2].topics = 7;
    try std.testing.expectError(error.CorruptReceipt, validate(source, parts[0..3]));
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, parts[0..3]));
    parts[2].topics = 0;
    receipts[255].out_len = 2;
    receipts[256].out_len = 1;
    receipts[511].out_len = 3;
    receipts[512].out_len = 4;
    parts[0].bytes = 2;
    parts[1].bytes = 4;
    parts[2].bytes = 4;
    try validate(source, parts[0..3]);
    _ = try decodeKnown(&pool, arena.allocator(), source, parts[0..3]);
    parts[0].bytes -= 1;
    parts[2].bytes += 1;
    try std.testing.expectError(error.CorruptReceipt, validate(source, parts[0..3]));
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, parts[0..3]));
    // A late flag must discard even earlier, inconsistent totals.
    parts[2].corrupt = 1;
    try validate(source, parts[0..3]);
    _ = try decodeKnown(&pool, arena.allocator(), source, parts[0..3]);
    parts[2].corrupt = 0;
    for ([_]usize{ 0, 1, 2, 4 }) |count| {
        try validate(source, parts[0..count]);
        _ = try decodeKnown(&pool, arena.allocator(), source, parts[0..count]);
    }
    receipts[512].status = 0;
    parts[2].corrupt = 1;
    try std.testing.expectError(error.CorruptReceipt, validate(source, parts[0..3]));
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, parts[0..3]));
    const empty: Source = .{ .receipts = &.{}, .logs = &.{}, .out = &.{} };
    try validate(empty, &parts);
    _ = try decodeKnown(&pool, arena.allocator(), empty, &parts);
}

test "validate differential generated receipts and mutated chunk totals" {
    var pool = try threads.Pool.init(std.testing.allocator, 1);
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const counts = [_]usize{ 1, 255, 256, 257, 511, 512, 513 };
    for (0..28) |seed| {
        var prng = std.Random.DefaultPrng.init(0xc4ec_0000 + seed);
        const random = prng.random();
        var receipts: [513]abi.Receipt = undefined;
        var logs: [513 * 100]u32 = @splat(0);
        var out: [513 * 16]u32 = undefined;
        for (&out) |*value| value.* = random.int(u32);
        var parts: [3]kernels.FeePart = @splat(.{});
        const count = counts[seed % counts.len];
        const chunks = (count + kernels.fee_chunk - 1) / kernels.fee_chunk;
        var used: usize = 0;
        // Totals come from the generated layout, independently of measureReceipt.
        for (receipts[0..count], 0..) |*receipt, i| {
            const part = &parts[i / kernels.fee_chunk];
            receipt.* = .{
                .status = random.int(u32) | 1,
                .gas_used = random.int(u32),
                .gas_refund = random.int(u32),
                .out_off = @intCast(i * 16),
                .out_len = random.uintLessThan(u32, 65),
                .log_off = @intCast(used),
                .log_count = random.uintLessThan(u32, 3),
            };
            part.bytes += receipt.out_len;
            part.logs += receipt.log_count;
            for (0..receipt.log_count) |_| {
                const topics = random.uintLessThan(u32, 5);
                const len = random.uintLessThan(u32, 34);
                const size = abi.log_header + topics * 8 + (len + 3) / 4;
                for (logs[used..][0..size]) |*value| value.* = random.int(u32);
                logs[used + 5] = topics;
                logs[used + 6] = len;
                used += size;
                part.topics += topics;
                part.bytes += len;
            }
            receipt.log_words = @intCast(used - receipt.log_off);
            // Arena gaps between reservations are outside each receipt.
            used += random.uintLessThan(usize, 3);
        }
        const source: Source = .{ .receipts = receipts[0..count], .logs = logs[0..used], .out = &out };
        try validate(source, parts[0..chunks]);
        const owned = try decodeKnown(&pool, arena.allocator(), source, parts[0..chunks]);
        for (owned, 0..) |item, i| {
            var it = try source.logIterator(i);
            for (item.logs) |expected| {
                const event = (try it.next()).?;
                try std.testing.expectEqual(expected.address, event.address);
                try std.testing.expectEqual(expected.topics.len, event.topics.len);
                for (expected.topics, event.topics) |a, b| try std.testing.expectEqual(a, b);
                try std.testing.expectEqualSlices(u8, expected.data, event.data);
            }
            try std.testing.expect(try it.next() == null);
        }
        const index = random.uintLessThan(usize, count);
        const original = receipts[index];
        const totals = parts;
        for (0..21) |mutation| {
            _ = arena.reset(.retain_capacity);
            receipts[index] = original;
            parts = totals;
            const part = &parts[index / kernels.fee_chunk];
            switch (mutation) {
                0 => {},
                1 => receipts[index].status = 0,
                2 => receipts[index].out_off = std.math.maxInt(u32),
                3 => receipts[index].out_len = std.math.maxInt(u32),
                4 => receipts[index].log_off = std.math.maxInt(u32),
                5 => receipts[index].log_words = std.math.maxInt(u32),
                6 => receipts[index].log_count += 1,
                7 => part.logs += 1,
                8 => part.topics += 1,
                9 => part.bytes += 1,
                10 => part.bytes -|= 1,
                11 => {
                    parts[0].bytes += 1;
                    parts[chunks - 1].corrupt = 1;
                },
                12 => {
                    parts[0].bytes += 1;
                    receipts[index].status = 0;
                    parts[chunks - 1].corrupt = 1;
                },
                13, 14, 15 => {},
                19 => receipts[index].log_words += 1,
                20 => receipts[index].log_count -|= 1,
                16, 17, 18 => {
                    inline for (.{ "logs", "topics", "bytes" }, 16..) |field, tag| {
                        if (mutation == tag and chunks > 1 and @field(parts[chunks - 1], field) != 0) {
                            @field(parts[0], field) += 1;
                            @field(parts[chunks - 1], field) -= 1;
                        }
                    }
                },
                else => return error.BadTestCase,
            }
            const known: ?[]const kernels.FeePart = switch (mutation) {
                13 => parts[0 .. chunks - 1],
                14 => null,
                else => parts[0..chunks],
            };
            // Change headers independently of the receipt fields and GPU totals.
            const topic = if (original.log_count != 0) &logs[original.log_off + 5] else null;
            const before = if (topic) |value| value.* else 0;
            if (mutation == 15) {
                if (topic) |value| value.* = 5;
            }
            const verdict = validate(source, known);
            const decoded = if (known) |sums|
                decodeKnown(&pool, arena.allocator(), source, sums)
            else
                decode(&pool, arena.allocator(), source);
            if (topic) |value| value.* = before;
            if (decoded) |_| {
                try verdict;
            } else |err| {
                if (err != error.CorruptReceipt) return err;
                try std.testing.expectError(error.CorruptReceipt, verdict);
            }
        }
    }
}

test "validate matches parallel decoding for plain, payload and corrupt batches" {
    var pool = try threads.Pool.init(std.testing.allocator, 3);
    defer pool.deinit();
    const count = parallel_min + 1;
    const receipts = try std.testing.allocator.alloc(abi.Receipt, count);
    defer std.testing.allocator.free(receipts);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var parts: [(count + kernels.fee_chunk - 1) / kernels.fee_chunk]kernels.FeePart = @splat(.{});
    const source: Source = .{ .receipts = receipts, .logs = &.{}, .out = &.{0} };
    @memset(receipts, .{ .status = 1 });
    try validate(source, &parts);
    _ = try decodeKnown(&pool, arena.allocator(), source, &parts);
    for (receipts, 0..) |*receipt, i| {
        receipt.out_len = 1;
        parts[i / kernels.fee_chunk].bytes += 1;
    }
    try validate(source, &parts);
    _ = try decodeKnown(&pool, arena.allocator(), source, &parts);
    parts[0].bytes -= 1;
    parts[parts.len - 1].bytes += 1;
    try std.testing.expectError(error.CorruptReceipt, validate(source, &parts));
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, &parts));
    parts[parts.len - 1].corrupt = 1;
    try validate(source, &parts);
    _ = try decodeKnown(&pool, arena.allocator(), source, &parts);
    receipts[count - 1].status = 0;
    try std.testing.expectError(error.CorruptReceipt, validate(source, &parts));
    try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, &parts));
}

test "borrowed log iterator confines even unchecked input to the receipt" {
    var words: [20]u32 = @splat(0);
    words[5] = 1;
    words[6] = 5;
    words[7] = 1;
    words[14] = 0x80000000;
    var item: abi.Receipt = .{ .status = 1, .log_words = 17, .log_count = 1 };
    const from: Source = .{ .receipts = (&item)[0..1], .logs = &words, .out = &.{} };
    try std.testing.expectError(error.CorruptReceipt, from.logIterator(1));
    var it = try from.logIterator(0);
    const first = (try it.next()).?;
    try std.testing.expectEqual((@as(u256, 1) << 255) | 1, first.topics[0]);
    try std.testing.expect(first.data.ptr == std.mem.sliceAsBytes(words[15..]).ptr);
    try std.testing.expectEqual(5, first.data.len);
    try std.testing.expect(try it.next() == null);
    for (0..17) |n| {
        item.log_words = @intCast(n);
        it = try from.logIterator(0);
        try std.testing.expectError(error.CorruptReceipt, it.next());
    }
    item.log_words = 20;
    item.log_count = 2;
    it = try from.logIterator(0);
    _ = try it.next();
    try std.testing.expectError(error.CorruptReceipt, it.next());
    words[5] = 5;
    it = try from.logIterator(0);
    try std.testing.expectError(error.CorruptReceipt, it.next());
    item.log_off = std.math.maxInt(u32);
    try std.testing.expectError(error.CorruptReceipt, from.logIterator(0));
}

test "a receipt cannot hide log records beyond its declared count" {
    var pool = try threads.Pool.init(std.testing.allocator, 2);
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const words: [2 * abi.log_header]u32 = @splat(0);
    for ([_]u32{ 0, 1 }) |declared| {
        const item: abi.Receipt = .{ .status = 1, .log_words = words.len, .log_count = declared };
        const source: Source = .{ .receipts = &.{item}, .logs = &words, .out = &.{} };
        const parts = [_]kernels.FeePart{.{ .logs = declared }};
        try std.testing.expectError(error.CorruptReceipt, validate(source, &parts));
        try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, arena.allocator(), source, &parts));
        try std.testing.expectError(error.CorruptReceipt, decode(&pool, arena.allocator(), source));
        var it = try source.logIterator(0);
        for (0..declared) |_| _ = (try it.next()).?;
        try std.testing.expectError(error.CorruptReceipt, it.next());
    }
}

test "impossible chunk totals fail before allocating payloads" {
    var pool = try threads.Pool.init(std.testing.allocator, 1);
    defer pool.deinit();
    const source: Source = .{ .receipts = &.{.{ .status = 1 }}, .logs = &.{}, .out = &.{} };
    for ([_]kernels.FeePart{
        .{ .logs = std.math.maxInt(u32) },
        .{ .bytes = std.math.maxInt(u32) },
        .{ .topics = std.math.maxInt(u32) },
    }) |part| {
        var tiny: [256]u8 = undefined;
        var buf = std.heap.FixedBufferAllocator.init(&tiny);
        try std.testing.expectError(error.CorruptReceipt, decodeKnown(&pool, buf.allocator(), source, &.{part}));
        try std.testing.expectError(error.CorruptReceipt, validate(source, &.{part}));
    }
}
