//! Device test of shaders/layout.h: distinct indexes, no word outside the allocation, and
//! lane_load / lane_store agree with lane_ix at every offset.
//!
//!   tools/gpu-evm/dev.sh test perf/layout_test.zig perf/layout_unit.metal
const std = @import("std");
const gpu = @import("gpu");

const lanes: u32 = 96;
const metallib = @embedFile("metallib");

test "lane layout is a bijection into the allocation and loads match stores" {
    const allocator = std.testing.allocator;
    var dev = try gpu.device.Device.init(allocator);
    defer dev.deinit();
    var lib = try dev.library(metallib);
    defer lib.deinit();
    var write = try dev.pipeline(lib, "layout_write", &.{});
    defer write.deinit();
    var check = try dev.pipeline(lib, "layout_check", &.{});
    defer check.deinit();

    for ([_]u32{ 8, 13, 64, 200 }) |cap| {
        const per_lane = std.mem.alignForward(u32, cap, 8);
        const words: usize = @as(usize, per_lane) * lanes;
        var memory = try dev.buffer(words * 4);
        defer memory.deinit();
        var index = try dev.buffer(@as(usize, cap) * lanes * 4);
        defer index.deinit();
        var failures = try dev.buffer(lanes * 4);
        defer failures.deinit();
        var table = try dev.buffer(24);
        defer table.deinit();
        table.slice(u64)[0..3].* = .{ memory.address, index.address, failures.address };
        const params = std.mem.asBytes(&[2]u32{ cap, 0 });

        var commands = try dev.begin();
        commands.dispatch(write, table, params, lanes);
        commands.dispatch(check, table, params, lanes);
        commands.commit();
        _ = try commands.wait();

        const seen = try allocator.alloc(bool, words);
        defer allocator.free(seen);
        @memset(seen, false);
        for (index.slice(u32)) |at| {
            try std.testing.expect(at < words);
            try std.testing.expect(!seen[at]);
            seen[at] = true;
        }
        for (failures.slice(u32)) |n| try std.testing.expectEqual(0, n);
    }
}
