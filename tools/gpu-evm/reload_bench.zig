//! State preparation on shared Metal buffers, without submitting a command.
//! From the repository root, GE_OPT=fast bash tools/gpu-evm/dev.sh run reload_bench.zig
const std = @import("std");
const gpu = @import("gpu");
const State = gpu.state.State;
const types = gpu.types;
const Kind = enum { accounts, exchange, storage, reordered };
const allocator = std.heap.c_allocator;

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn compare(a: *const State, b: *const State) !void {
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(a.accts.list()), std.mem.sliceAsBytes(b.accts.list())) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(a.slots.list()), std.mem.sliceAsBytes(b.slots.list())))
        return error.DifferentRecords;
    for (a.accts.list(), 0..) |*rec, i| {
        if (b.accts.find(b.seed, rec) != @as(u32, @intCast(i))) return error.WrongAccount;
    }
    for (a.slots.list(), 0..) |*rec, i| {
        if (b.slots.find(b.seed, rec) != @as(u32, @intCast(i))) return error.WrongSlot;
    }
}

fn measure(dev: gpu.device.Device, io: std.Io, kind: Kind, count: usize, writer: *std.Io.Writer) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const accounts = try a.alloc(types.Account, count);
    const slots = try a.alloc(types.Slot, switch (kind) {
        .exchange => @max(4, count / 16),
        .storage => count,
        else => 0,
    });
    for (slots, 0..) |*slot, i| slot.* = .{ .key = i, .value = i + 1 };
    for (accounts, 0..) |*item, i| {
        var address: types.Address = @splat(0x41);
        std.mem.writeInt(u32, address[16..20], @intCast(i), .big);
        item.* = .{ .address = address, .balance = i + 1 };
        if (kind == .storage) item.storage = slots[i..][0..1];
    }
    if (kind == .exchange) {
        accounts[count - 1].storage = slots;
        accounts[count - 1].code = "\x60\x00\x54\x00";
    }
    const options: gpu.state.Options = .{
        .accounts = @intCast(count + 16),
        .slots = @intCast(slots.len + 16),
        .code_bytes = 4096,
    };
    var fresh = try State.init(allocator, dev, options);
    defer fresh.deinit();
    var reuse = try State.init(allocator, dev, options);
    defer reuse.deinit();
    for (0..22) |pair| {
        for (accounts, 0..) |*item, i| {
            item.balance = (i + 1) * (pair + 1);
            item.nonce = pair;
        }
        for (slots, 0..) |*slot, i| slot.value = (i + 1) * (pair + 2);
        if (kind == .reordered) std.mem.swap(types.Account, &accounts[count / 2], &accounts[count / 2 + 1]);
        var elapsed: [2]u64 = undefined;
        for (0..2) |step| {
            const side = (step + pair) % 2;
            const begin = now(io);
            if (side == 0) try fresh.load(accounts) else try reuse.reload(accounts);
            const end = now(io);
            if (end <= begin) return error.InvalidTiming;
            elapsed[side] = end - begin;
        }
        try compare(&fresh, &reuse);
        if (pair < 2) continue;
        try writer.print("{s},{d},{d},{d},{d},{d}\n", .{
            @tagName(kind), count, slots.len, pair - 2, elapsed[0], elapsed[1],
        });
    }
    try writer.flush();
}

pub fn main(init: std.process.Init) !void {
    var dev = try gpu.device.Device.init(allocator);
    defer dev.deinit();
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buf);
    const writer = &stdout.interface;
    try writer.writeAll("kind,accounts,slots,pair,fresh_ns,reload_ns\n");
    for ([_]Kind{ .accounts, .exchange, .storage, .reordered }) |kind| {
        for ([_]usize{ 256, 4096, 65536 }) |count| try measure(dev, init.io, kind, count, writer);
    }
}
