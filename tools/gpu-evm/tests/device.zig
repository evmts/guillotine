//! Device tests: the bridge, the address table and the layout of shaders/abi.h.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;

const source =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct Table { device uint* values; device atomic_uint* count; device uint* args; };
    \\constant uint SCALE [[function_constant(0)]];
    \\kernel void fill(constant Table& t [[buffer(0)]], constant uint& base [[buffer(1)]],
    \\                 uint i [[thread_position_in_grid]]) {
    \\    t.values[i] = base + i * SCALE;
    \\    atomic_fetch_add_explicit(t.count, 1u, memory_order_relaxed);
    \\}
    \\kernel void gate(constant Table& t [[buffer(0)]]) {
    \\    t.args[0] = atomic_load_explicit(t.count, memory_order_relaxed) == 100u ? 2u : 0u;
    \\    t.args[1] = 1u;
    \\    t.args[2] = 1u;
    \\}
    \\kernel void add(constant Table& t [[buffer(0)]], constant uint& n [[buffer(1)]],
    \\                uint i [[thread_position_in_grid]]) { t.values[i] += n; }
;

test "dispatches run in order, see earlier writes and obey indirect sizes" {
    const allocator = std.testing.allocator;
    var dev = try gpu.device.Device.init(allocator);
    defer dev.deinit();
    var lib = try dev.compile(source);
    defer lib.deinit();
    var fill = try dev.pipeline(lib, "fill", &.{3});
    defer fill.deinit();
    var gate = try dev.pipeline(lib, "gate", &.{3});
    defer gate.deinit();
    var add = try dev.pipeline(lib, "add", &.{3});
    defer add.deinit();
    var values = try dev.buffer(400);
    defer values.deinit();
    var count = try dev.buffer(4);
    defer count.deinit();
    var args = try dev.buffer(12);
    defer args.deinit();
    var table = try dev.buffer(24);
    defer table.deinit();
    @memcpy(table.slice(u64), &[_]u64{ values.address, count.address, args.address });

    var commands = try dev.begin();
    const base: u32 = 7;
    commands.dispatch(fill, table, std.mem.asBytes(&base), 100);
    commands.dispatch(gate, table, &.{}, 1);
    const n: u32 = 1000;
    commands.dispatchIndirect(add, table, std.mem.asBytes(&n), args, 0);
    commands.commit();
    const timing = try commands.wait();
    try std.testing.expect(timing.gpu_ns > 0);
    for (values.slice(u32), 0..) |value, i| {
        const added: u32 = if (i < 64) 1000 else 0;
        try std.testing.expectEqual(base + @as(u32, @intCast(i)) * 3 + added, value);
    }

    // Back-to-back unretained command buffers stay strictly fence-ordered while in flight, and
    // idle command buffers complete cleanly without a prior fence wait.
    var cb1 = try dev.beginUnretained();
    cb1.dispatch(add, table, std.mem.asBytes(&n), 64);
    var cb2 = try dev.beginUnretained();
    cb2.dispatch(add, table, std.mem.asBytes(&n), 64);
    cb1.commit();
    cb2.commit();
    const t1 = try cb1.wait();
    const t2 = try cb2.wait();
    try std.testing.expect(t1.gpu_ns > 0 and t2.gpu_ns > 0);
    for (values.slice(u32)[0..64], 0..) |value, i| {
        try std.testing.expectEqual(base + @as(u32, @intCast(i)) * 3 + 3000, value);
    }
}

test "a compile error reports diagnostics" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    try std.testing.expectError(error.LibraryFailed, dev.compile("kernel void broken( {"));
    try std.testing.expect(std.mem.indexOf(u8, dev.diagnostics(), "error") != null);
}

/// Writes the size and the field offsets of T in declaration order.
fn layout(comptime T: type, out: []u32, start: usize) usize {
    var n = start;
    out[n] = @sizeOf(T);
    n += 1;
    inline for (comptime std.meta.fieldNames(T)) |name| {
        out[n] = @offsetOf(T, name);
        n += 1;
    }
    return n;
}

test "the GPU compiler and abi.zig agree on every structure" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var lib = try dev.library(@embedFile("metallib"));
    defer lib.deinit();
    var kernel = try dev.pipeline(lib, "abi_layout", &.{});
    defer kernel.deinit();
    var seen = try dev.buffer(4096);
    defer seen.deinit();
    var commands = try dev.begin();
    commands.dispatch(kernel, seen, &.{}, 1);
    commands.commit();
    _ = try commands.wait();
    var want: [1024]u32 = undefined;
    var n: usize = 0;
    inline for (.{
        abi.Tx, abi.AccountRec, abi.SlotRec, abi.CodeRec, abi.Receipt, abi.Access, abi.Params,
    }) |T| n = layout(T, &want, n);
    want[n] = abi.none;
    try std.testing.expectEqualSlices(u32, want[0 .. n + 1], seen.slice(u32)[0 .. n + 1]);
}

test "host and device hash functions agree" {
    const HashIn = extern struct { addr: abi.Addr, key: abi.U256, seed: u32 };
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var lib = try dev.library(@embedFile("metallib"));
    defer lib.deinit();
    var kernel = try dev.pipeline(lib, "abi_hash", &.{});
    defer kernel.deinit();
    const count = 4096;
    var data = try dev.buffer(count * @sizeOf(HashIn));
    defer data.deinit();
    const input = try std.testing.allocator.alloc(HashIn, count);
    defer std.testing.allocator.free(input);
    var prng = std.Random.DefaultPrng.init(0x6765);
    prng.random().bytes(std.mem.sliceAsBytes(input));
    @memcpy(data.slice(HashIn), input);
    var commands = try dev.begin();
    commands.dispatch(kernel, data, &.{}, count);
    commands.commit();
    _ = try commands.wait();
    for (input, data.slice(HashIn)) |in, out| {
        try std.testing.expectEqual(abi.hashAddr(in.seed, in.addr), out.addr.w[0]);
        try std.testing.expectEqual(abi.hashSlot(in.seed, in.addr, in.key), out.addr.w[1]);
    }
}

test "created code writes exactly floor(len / 32) + 1 jump bitmap words" {
    const Case = extern struct { code: [128]u8, words: [5]u32 };
    const count = 256;
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var lib = try dev.library(@embedFile("metallib"));
    defer lib.deinit();
    var kernel = try dev.pipeline(lib, "abi_jumpdests", &.{});
    defer kernel.deinit();
    var data = try dev.buffer(count * @sizeOf(Case));
    defer data.deinit();

    // code_finish clears the final word's unused bytes. Exercise every length twice,
    // with a dense bitmap and with PUSH immediates that can hide jump destinations.
    var prng = std.Random.DefaultPrng.init(0xb17_5b);
    var expected: [count][5]u32 = undefined;
    const cases = data.slice(Case);
    for (cases, &expected, 0..) |*item, *want, i| {
        const len = i % item.code.len;
        item.code = @splat(0);
        @memset(item.code[0..len], 0x5b);
        if (i >= item.code.len) {
            for (item.code[0..len]) |*op| {
                if (prng.random().boolean()) op.* = prng.random().int(u8);
            }
        }
        item.words = @splat(0xd15ea5ed);
        want.* = item.words;
        gpu.state.codes.markJumpdests(item.code[0..len], want[0 .. len / 32 + 1]);
    }
    var commands = try dev.begin();
    commands.dispatch(kernel, data, &.{}, count);
    commands.commit();
    _ = try commands.wait();
    for (cases, &expected, 0..) |*item, *want, i| {
        errdefer std.debug.print("jump bitmap case {d}, length {d}\n", .{ i, i % item.code.len });
        try std.testing.expectEqualSlices(u32, want, &item.words);
    }
}
