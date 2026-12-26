//! Times the precompiles on the device. Every row runs one call on many threads at the same time.
//!
//!   GE_LOCK=exclusive tools/gpu-evm/dev.sh run tests/precompiles_bench.zig shaders/precompile_unit.metal -- [FILTER]
//!
//! Lane-cycles are device time x 2560 lanes x 1.578 GHz (Apple M4 Pro, 20 cores) / calls. The work
//! units of precompile.h are 64 lane-cycles.
const std = @import("std");
const h = @import("precompiles_harness.zig");

const lanes_hz = 2560.0 * 1.578e9;

const Row = struct { name: []const u8, call: h.Call, calls: u32, mode: h.Mode = .{} };

fn word(x: u64) [32]u8 {
    var out: [32]u8 = @splat(0);
    std.mem.writeInt(u64, out[24..], x, .big);
    return out;
}

/// A MODEXP call with random numbers of the given lengths; the modulus is odd.
fn modexp(arena: std.mem.Allocator, random: std.Random, base: usize, exponent: []const u8, modulus: usize) !h.Call {
    const input = try arena.alloc(u8, 96 + base + exponent.len + modulus);
    random.bytes(input);
    @memcpy(input[0..96], &(word(base) ++ word(exponent.len) ++ word(modulus)));
    input[96 + base + exponent.len] |= 0x80;
    input[input.len - 1] |= 1;
    @memcpy(input[96 + base ..][0..exponent.len], exponent);
    return .{ .id = 5, .input = input, .gas = std.math.maxInt(u32) };
}

fn rows(arena: std.mem.Allocator) ![]const Row {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    const data = try arena.alloc(u8, 4096);
    random.bytes(data);
    var list: std.ArrayList(Row) = .empty;
    for ([_]usize{ 32, 64, 256, 1024 }) |n| {
        const name = try std.fmt.allocPrint(arena, "sha256 {d}", .{n});
        try list.append(arena, .{ .name = name, .call = .{ .id = 2, .input = data[0..n] }, .calls = 262144 });
        const other = try std.fmt.allocPrint(arena, "ripemd160 {d}", .{n});
        try list.append(arena, .{ .name = other, .call = .{ .id = 3, .input = data[0..n] }, .calls = 262144 });
    }
    for ([_]u32{ 12, 1200 }) |rounds| {
        const input = try arena.dupe(u8, data[0..213]);
        std.mem.writeInt(u32, input[0..4], rounds, .big);
        input[212] = 1;
        const name = try std.fmt.allocPrint(arena, "blake2f {d}", .{rounds});
        try list.append(arena, .{ .name = name, .call = .{ .id = 9, .input = input }, .calls = 65536 });
    }
    // geth, ecRecover.json, "ValidKey".
    const signature = try h.hex(arena, "18c547e4f7b0f325ad1e56f57e26c745b09a3e503d86e00e5255ff7f715d3d1c" ++
        "000000000000000000000000000000000000000000000000000000000000001c" ++
        "73b1693892219d736caba55bdb67216e485557ea6b6af75f37096c9aa6a5a75f" ++
        "eeb940b1d03b21e36b0e47e79769f095fe2ab855bd91e3a38756b7d75a9c4549");
    try list.append(arena, .{ .name = "ecrecover", .call = .{ .id = 1, .input = signature }, .calls = 16384 });
    // wycheproof ecdsa_secp256r1_sha256, "signature malleability".
    const p256 = try h.hex(arena, "bb5a52f42f9c9261ed4361f59422a1e30036e7c32b270c8807a419feca605023" ++
        "2ba3a8be6b94d5ec80a6d9d1190a436effe50d85a1eee859b8cc6af9bd5c2e18" ++
        "4cd60b855d442f5b3c7b11eb6c4e0ae7525fe710fab9aa7c77a67f79e6fadd76" ++
        "2927b10512bae3eddcfe467828128bad2903269919f7086069c8c4df6c732838" ++
        "c7787964eaac00e5921fb1498a60f4606766b3d9685001558d1a974e7341513e");
    try list.append(arena, .{ .name = "p256verify", .call = .{ .id = 0x100, .input = p256 }, .calls = 16384 });
    const f4 = "\x01\x00\x01";
    var ones: [32]u8 = @splat(0xff);
    var mixed: [32]u8 = undefined;
    random.bytes(&mixed);
    mixed[0] = 0x80;
    const Shape = struct { []const u8, usize, []const u8, u32 };
    for ([_]Shape{
        .{ "modexp 32^32 ones", 32, &ones, 8192 }, .{ "modexp 32^32", 32, &mixed, 8192 },
        .{ "modexp 32^f4", 32, f4, 8192 },         .{ "modexp 8^32", 8, &mixed, 8192 },
        .{ "modexp 48^32", 48, &mixed, 4096 },     .{ "modexp 64^32", 64, &mixed, 4096 },
        .{ "modexp 128^f4", 128, f4, 4096 },       .{ "modexp 256^f4", 256, f4, 4096 },
        .{ "modexp 512^f4", 512, f4, 4096 },       .{ "modexp 1024^f4", 1024, f4, 2560 },
    }) |shape| {
        const call = try modexp(arena, random, shape[1], shape[2], shape[1]);
        try list.append(arena, .{ .name = shape[0], .call = call, .calls = shape[3] });
    }
    return list.items;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &file.interface;
    var harness = try h.Harness.initWith(arena);
    defer harness.deinit();
    try out.print("{s:<20} {s:>8} {s:>10} {s:>12} {s:>10} {s:>8} {s:>10}\n", .{
        "call", "calls", "gpu ms", "cycles/call", "Mcalls/s", "gas", "cycles/gas",
    });
    for (try rows(arena)) |row| {
        if (args.len > 1 and std.mem.find(u8, row.name, args[1]) == null) continue;
        const calls = try arena.alloc(h.Call, row.calls);
        @memset(calls, row.call);
        var mode = row.mode;
        mode.threads = row.calls;
        mode.stride = 8;
        var best: u64 = std.math.maxInt(u64);
        var gas: u32 = 0;
        for (0..4) |_| {
            const got = try harness.run(arena, mode, calls);
            if (got[0].status != .success) return error.CallFailed;
            gas = got[0].gas;
            best = @min(best, harness.gpu_ns);
        }
        const ns: f64 = @floatFromInt(best);
        const n: f64 = @floatFromInt(row.calls);
        const cycles = ns * 1e-9 * lanes_hz / n;
        try out.print("{s:<20} {d:>8} {d:>10.3} {d:>12.0} {d:>10.4} {d:>8} {d:>10.1}\n", .{
            row.name, row.calls, ns / 1e6, cycles, n / ns * 1e3, gas, cycles / @as(f64, @floatFromInt(gas)),
        });
        try out.flush();
    }
}
