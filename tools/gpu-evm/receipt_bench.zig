//! Host-only receipt projection benchmark. Run from the repository root with
//! zig run tools/gpu-evm/receipt_bench.zig -lc -O ReleaseFast > receipts.csv
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const threads = @import("engine_pool.zig");
const receipts = @import("engine_receipts.zig");
const kernels = @import("engine_kernels.zig");

const Result = extern struct { success: bool, gas: u64, logs: usize };
const Kind = enum { transfer, revert, log };
const allocator = std.heap.c_allocator;

fn success(status: types.Status) !bool {
    return switch (status.class()) {
        .success => true,
        .revert, .halt => false,
        else => error.Refused,
    };
}

fn copy(pool: *threads.Pool, from: receipts.Source, parts: []const kernels.FeePart, out: []Result) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const full = try receipts.decodeKnown(pool, arena.allocator(), from, parts);
    std.mem.doNotOptimizeAway(full.ptr);
    for (full, out) |*item, *dst| {
        dst.* = .{ .success = try success(item.status), .gas = item.gas_used, .logs = item.logs.len };
    }
}

fn project(from: receipts.Source, parts: []const kernels.FeePart, out: []Result) !void {
    try receipts.validate(from, parts);
    for (from.receipts, out) |*item, *dst| {
        dst.* = .{ .success = try success(@fromBackingInt(item.status)), .gas = item.gas_used, .logs = item.log_count };
    }
}

fn measure(pool: *threads.Pool, kind: Kind, count: usize, writer: *std.Io.Writer) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const records = try a.alloc(abi.Receipt, count);
    const parts = try a.alloc(kernels.FeePart, (count + kernels.fee_chunk - 1) / kernels.fee_chunk);
    @memset(parts, .{});
    const words = try a.alloc(u32, if (kind == .transfer) 0 else count * 8);
    const stride = abi.log_header + 8 + 8;
    const logs = try a.alloc(u32, if (kind == .log) count * stride else 0);
    for (words, 0..) |*v, i| v.* = @intCast(i);
    for (logs, 0..) |*v, i| v.* = @intCast(i);
    for (records, 0..) |*r, i| {
        r.* = .{
            .status = @backingInt(if (kind == .revert) types.Status.revert else types.Status.success),
            .gas_used = @intCast(21_000 + i),
        };
        const part = &parts[i / kernels.fee_chunk];
        if (kind != .transfer) {
            r.out_off = @intCast(i * 8);
            r.out_len = 32;
            part.bytes += 32;
        }
        if (kind == .log) {
            r.log_off = @intCast(i * stride);
            r.log_words = stride;
            r.log_count = 1;
            logs[r.log_off + 5] = 1;
            logs[r.log_off + 6] = 32;
            part.logs += 1;
            part.topics += 1;
            part.bytes += 32;
        }
    }
    const from: receipts.Source = .{ .receipts = records, .out = words, .logs = logs };
    const owned = try a.alloc(Result, count);
    const borrowed = try a.alloc(Result, count);
    // Repeat small projections to keep a pair above the clock's resolution.
    const repeats = @max(1, 16384 / count);
    for (0..14) |pair| {
        var times: [2]u64 = undefined;
        for (0..2) |i| {
            const side = (pair + i) % 2;
            const begin = threads.now();
            for (0..repeats) |_| {
                if (side == 0) try copy(pool, from, parts, owned) else try project(from, parts, borrowed);
                std.mem.doNotOptimizeAway(if (side == 0) owned.ptr else borrowed.ptr);
            }
            times[side] = threads.now() - begin;
            if (times[side] == 0) return error.InvalidTiming;
        }
        for (owned, borrowed, 0..) |x, y, i| {
            const expected: Result = .{
                .success = kind != .revert,
                .gas = 21_000 + i,
                .logs = @intFromBool(kind == .log),
            };
            if (!std.meta.eql(x, expected) or !std.meta.eql(y, expected)) return error.ProjectionMismatch;
        }
        if (pair < 2) continue;
        try writer.print("{s},{d},{d},{d},{d},{d},{d}\n", .{
            @tagName(kind), count, pool.width(), pair - 2, repeats, times[0], times[1],
        });
    }
    try writer.flush();
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buf);
    const writer = &stdout.interface;
    try writer.writeAll("kind,count,workers,pair,repeats,copy_ns,project_ns\n");
    for ([_]u32{ 1, 8 }) |width| {
        var pool = try threads.Pool.init(allocator, width);
        defer pool.deinit();
        for ([_]Kind{ .transfer, .revert, .log }) |kind| {
            for ([_]usize{ 64, 4096, 65536 }) |count| try measure(&pool, kind, count, writer);
        }
    }
}
