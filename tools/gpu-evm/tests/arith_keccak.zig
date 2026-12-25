//! Device tests of shaders/keccak.h, of the wire-order helpers and of the index hashes of abi.h.
//!
//!     dev.sh test tests/arith_keccak.zig shaders/unit.metal
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const U256 = abi.U256;
const Buffer = gpu.device.Buffer;
const Keccak256 = std.crypto.hash.sha3.Keccak256;

const seed: u64 = 0x6b656363616b3031;

fn digest(bytes: []const u8) u256 {
    var out: [32]u8 = undefined;
    Keccak256.hash(bytes, &out, .{});
    return std.mem.readInt(u256, &out, .big);
}

/// Word offset and byte length of one message in the data arena.
const Item = extern struct { offset: u32, len: u32 };

/// Hashes every item with `name` and compares the results with std.crypto.
fn hashAll(name: [:0]const u8, data: []const u8, items: []const Item) !void {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var lib = try dev.library(@embedFile("metallib"));
    defer lib.deinit();
    var kernel = try dev.pipeline(lib, name, &.{ 0, 0, 0 });
    defer kernel.deinit();
    var arena = try dev.buffer(data.len);
    defer arena.deinit();
    @memcpy(arena.slice(u8)[0..data.len], data);
    var list = try dev.buffer(items.len * @sizeOf(Item));
    defer list.deinit();
    @memcpy(list.slice(Item), items);
    var out = try dev.buffer(items.len * @sizeOf(U256));
    defer out.deinit();
    var table = try dev.buffer(24);
    defer table.deinit();
    table.slice(u64)[0..3].* = .{ arena.address, list.address, out.address };
    var commands = try dev.begin();
    commands.dispatch(kernel, table, &.{}, @intCast(items.len));
    commands.commit();
    _ = try commands.wait();
    for (items, out.slice(U256)) |item, got| {
        const want = digest(data[4 * item.offset ..][0..item.len]);
        if (got.int() == want) continue;
        std.debug.print("{s}: length {d} at word {d}, seed {x}\n got={x}\nwant={x}\n", .{
            name, item.len, item.offset, seed, got.int(), want,
        });
        return error.TestUnexpectedResult;
    }
}

test "every length from 0 to 600 bytes" {
    const allocator = std.testing.allocator;
    const patterns = 6;
    const stride = 152;
    const data = try allocator.alloc(u8, 4 * stride * 601 * patterns);
    defer allocator.free(data);
    // Bytes after the end of a message are random too: the kernels have to ignore them.
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(data);
    var items: [601 * patterns]Item = undefined;
    for (&items, 0..) |*item, i| {
        item.* = .{ .offset = @intCast(i * stride), .len = @intCast(i / patterns) };
        const message = data[4 * item.offset ..][0..item.len];
        if (i % patterns == 0) @memset(message, 0);
        if (i % patterns == 1) @memset(message, 0xff);
    }
    try hashAll("unit_sponge", data, &items);
    try hashAll("unit_read", data, &items);
}

test "long messages around the block boundaries" {
    const allocator = std.testing.allocator;
    // The largest init code of Osaka has 49,152 bytes, 361.4 blocks.
    const data = try allocator.alloc(u8, 136 * 364);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(seed +% 1);
    prng.random().bytes(data);
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(allocator);
    for ([_]u32{ 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33, 60, 120, 180, 181, 240, 300, 360, 361 }) |blocks| {
        for ([_]u32{ 1, 2, 3, 4, 5, 8, 132, 133, 134, 135, 136, 137, 138, 139, 140, 143 }) |tail| {
            const len = 136 * (blocks - 1) + tail;
            try items.append(allocator, .{ .offset = blocks % 3, .len = len });
        }
    }
    try hashAll("unit_sponge", data, items.items);
    try hashAll("unit_read", data, items.items);
}

/// Codes of `unit_apply` in shaders/unit.metal.
const Op = enum(u32) { bswap = 0x108, join = 0x109, bswap32 = 0x10a, words64 = 0x10b, word32 = 0x10c };

fn expected(op: Op, a: u256, b: u256) u256 {
    var bytes: [64]u8 = undefined;
    std.mem.writeInt(u256, bytes[0..32], a, .big);
    std.mem.writeInt(u256, bytes[32..64], b, .big);
    return switch (op) {
        // Eight wire-order words, first word in the lowest limb, against the number they encode.
        .bswap => std.mem.readInt(u256, &@as([32]u8, @bitCast(U256.from(a).l)), .big),
        .join => @as(u64, @truncate(a)),
        .bswap32 => @byteSwap(@as(u32, @truncate(a))),
        .words64 => digest(&bytes),
        .word32 => digest(bytes[0..32]),
    };
}

test "wire order helpers and hashes of one and two words" {
    const count = 1 << 16;
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var lib = try dev.library(@embedFile("metallib"));
    defer lib.deinit();
    var a = try dev.buffer(count * @sizeOf(U256));
    defer a.deinit();
    var b = try dev.buffer(count * @sizeOf(U256));
    defer b.deinit();
    var out = try dev.buffer(count * @sizeOf(U256));
    defer out.deinit();
    var table = try dev.buffer(32);
    defer table.deinit();
    table.slice(u64)[0..4].* = .{ a.address, b.address, b.address, out.address };
    var prng = std.Random.DefaultPrng.init(seed +% 2);
    const r = prng.random();
    for (a.slice(U256), b.slice(U256), 0..) |*x, *y, i| {
        // Mapping keys are small numbers, addresses and hashes; the slot number is small.
        const small = r.int(u256) >> @truncate(r.int(u8));
        x.* = .from(if (i < 256) @as(u256, 1) << @intCast(i) else if (i % 2 == 0) small else r.int(u256));
        y.* = .from(if (i < 512) 0 else if (i < 768) std.math.maxInt(u256) else r.int(u256) >> @truncate(r.int(u8)));
    }
    for (std.enums.values(Op)) |op| {
        var kernel = try dev.pipeline(lib, "unit_arith", &.{ 0, 0, @backingInt(op) });
        defer kernel.deinit();
        var commands = try dev.begin();
        commands.dispatch(kernel, table, std.mem.sliceAsBytes(&[_]u32{ 0, 0, 0, 0 }), count);
        commands.commit();
        _ = try commands.wait();
        for (out.slice(U256), a.slice(U256), b.slice(U256), 0..) |got, x, y, i| {
            const want = expected(op, x.int(), y.int());
            if (got.int() == want) continue;
            std.debug.print("{t} case {d}\n a={x}\n b={x}\n got={x}\nwant={x}\n", .{
                op, i, x.int(), y.int(), got.int(), want,
            });
            return error.TestUnexpectedResult;
        }
    }
}

test "index hashes agree with abi.zig" {
    const count = 1 << 15;
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var lib = try dev.library(@embedFile("metallib"));
    defer lib.deinit();
    var kernel = try dev.pipeline(lib, "unit_index_hash", &.{ 0, 0, 0 });
    defer kernel.deinit();
    var keys = try dev.buffer(count * @sizeOf(U256));
    defer keys.deinit();
    var addrs = try dev.buffer(count * @sizeOf(abi.Addr));
    defer addrs.deinit();
    var out = try dev.buffer(count * 8);
    defer out.deinit();
    var table = try dev.buffer(24);
    defer table.deinit();
    table.slice(u64)[0..3].* = .{ keys.address, addrs.address, out.address };
    var prng = std.Random.DefaultPrng.init(seed +% 3);
    const r = prng.random();
    for (keys.slice(U256), addrs.slice(abi.Addr), 0..) |*key, *addr, i| {
        key.* = .from(switch (i % 4) {
            0 => i / 4,
            1 => @as(u256, std.math.maxInt(u256)) - i,
            else => r.int(u256),
        });
        addr.* = if (i % 8 == 0) .{} else .{ .w = @bitCast(r.int(u160)) };
    }
    for ([_]u32{ 0, 1, 0x9e3779b9, 0xffff_ffff }) |salt| {
        var commands = try dev.begin();
        commands.dispatch(kernel, table, std.mem.asBytes(&salt), count);
        commands.commit();
        _ = try commands.wait();
        for (out.slice([2]u32), keys.slice(U256), addrs.slice(abi.Addr)) |got, key, addr| {
            try std.testing.expectEqual([2]u32{ abi.hashAddr(salt, addr), abi.hashSlot(salt, addr, key) }, got);
        }
    }
}
