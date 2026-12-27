//! MODEXP against square-and-multiply on std.math.big.int and the gas formulas of EIP-2565 and EIP-7883.
const std = @import("std");
const h = @import("precompiles_harness.zig");
const Suite = h.Suite;
const Big = std.math.big.int.Managed;
const Fork = @FieldType(h.Mode, "fork");

fn read(arena: std.mem.Allocator, data: []const u8) !Big {
    if (data.len == 0) return Big.initSet(arena, 0);
    var x = try Big.initCapacity(arena, data.len / 8 + 2);
    var m = x.toMutable();
    m.readTwosComplement(data, data.len * 8, .big, .unsigned);
    x.setMetadata(m.positive, m.len);
    return x;
}

/// base ^ exponent mod modulus as modulus.len bytes, zero for a zero modulus.
fn power(arena: std.mem.Allocator, base: []const u8, exponent: []const u8, modulus: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, modulus.len);
    @memset(out, 0);
    const m = try read(arena, modulus);
    if (m.eqlZero()) return out;
    const b = try read(arena, base);
    var q = try Big.init(arena);
    var t = try Big.initSet(arena, 1);
    var r = try Big.init(arena);
    try q.divTrunc(&r, &t, &m);
    for (0..exponent.len * 8) |i| {
        try t.mul(&r, &r);
        try q.divTrunc(&r, &t, &m);
        if (exponent[i / 8] >> @intCast(7 - i % 8) & 1 == 0) continue;
        try t.mul(&r, &b);
        try q.divTrunc(&r, &t, &m);
    }
    r.toConst().writeTwosComplement(out, .big);
    return out;
}

/// The cost by the text of the EIPs.
fn price(fork: Fork, base_len: u64, exponent: []const u8, exp_len: u64, mod_len: u64) u64 {
    const size = @max(base_len, mod_len);
    const words = (size + 7) / 8;
    var head: u256 = 0;
    for (exponent[0..@min(exponent.len, 32)]) |byte| head = head << 8 | byte;
    if (exponent.len < @min(exp_len, 32)) head <<= @intCast(8 * (@min(exp_len, 32) - exponent.len));
    const bits: u64 = if (head == 0) 0 else 255 - @clz(head);
    const factor: u64 = if (fork == .osaka) 16 else 8;
    const count = @max(1, if (exp_len <= 32) bits else factor * (exp_len - 32) + bits);
    if (fork == .osaka) return @max(500, (if (size <= 32) 16 else 2 * words * words) * count);
    return @max(200, words * words * count / 3);
}

fn length(x: u64) [32]u8 {
    var out: [32]u8 = @splat(0);
    std.mem.writeInt(u64, out[24..], x, .big);
    return out;
}

/// Adds the call for three numbers; the last `cut` bytes of the input are left out and count as zero.
fn add(suite: *Suite, fork: Fork, base: []const u8, exponent: []const u8, modulus: []const u8, cut: usize) !void {
    const arena = suite.memory.allocator();
    const input = try std.mem.concat(arena, u8, &.{
        &length(base.len), &length(exponent.len), &length(modulus.len), base, exponent, modulus,
    });
    const keep = input.len - @min(cut, input.len - 96);
    @memset(input[keep..], 0);
    const e = input[96 + base.len ..][0..exponent.len];
    const m = input[96 + base.len + exponent.len ..];
    const cost: u32 = @intCast(price(fork, base.len, e, e.len, m.len));
    const want = try power(arena, input[96..][0..base.len], e, m);
    try suite.add(.{ .id = 5, .input = input[0..keep], .gas = cost }, .{ .gas = cost, .output = want });
}

/// Random bytes with many zeros, ones and special ends.
fn number(random: std.Random, buffer: []u8, len: usize) []u8 {
    const x = buffer[0..len];
    random.bytes(x);
    if (len == 0) return x;
    switch (random.uintLessThan(u8, 10)) {
        0 => @memset(x, 0),
        1 => @memset(x, 0xff),
        2 => @memset(x[0..random.uintAtMost(usize, len)], 0),
        3 => @memset(x[random.uintAtMost(usize, len)..], 0),
        4 => @memset(x[0..random.uintAtMost(usize, len)], 0xff),
        5 => {
            @memset(x, 0);
            x[random.uintLessThan(usize, len)] = @as(u8, 1) << random.int(u3);
        },
        6 => {
            @memset(x, 0);
            x[len - 1] = random.uintLessThan(u8, 4);
        },
        7 => x[0] |= 0x80,
        else => {},
    }
    return x;
}

test "MODEXP with numbers of up to 40 bytes" {
    var suite = try Suite.init();
    defer suite.deinit();
    var prng = std.Random.DefaultPrng.init(0x6d6f6465);
    const random = prng.random();
    var room: [3][40]u8 = undefined;
    for (0..6000) |i| {
        var n: [3]usize = undefined;
        for (&n) |*x| x.* = random.uintAtMost(usize, 40);
        if (i % 4 == 0) n = @splat(32);
        const base = number(random, &room[0], n[0]);
        const exponent = number(random, &room[1], n[1]);
        const modulus = number(random, &room[2], n[2]);
        const cut = if (i % 5 == 0) random.uintAtMost(usize, 50) else 0;
        try add(&suite, .osaka, base, exponent, modulus, cut);
    }
    _ = try suite.check(.{ .threads = 2048 });
    _ = try suite.check(.{ .threads = 2048, .slice = 300 });
}

test "MODEXP with a modulus of up to 1024 bytes and a short exponent" {
    var suite = try Suite.init();
    defer suite.deinit();
    var prng = std.Random.DefaultPrng.init(0x6c6f6e67);
    const random = prng.random();
    var room: [3][1024]u8 = undefined;
    for (0..700) |i| {
        const top: usize = if (i % 7 == 0) 1024 else 260;
        const base = number(random, &room[0], if (i % 9 == 0) top else random.uintAtMost(usize, top));
        const exponent = number(random, &room[1], random.uintAtMost(usize, 4));
        const modulus = number(random, &room[2], if (i % 3 == 0) top else random.uintAtMost(usize, top));
        try add(&suite, .osaka, base, exponent, modulus, if (i % 11 == 0) random.uintAtMost(usize, top) else 0);
    }
    _ = try suite.check(.{ .threads = 256 });
    _ = try suite.check(.{ .threads = 256, .slice = 20_000 });
}

test "MODEXP with long exponents, in slices" {
    var suite = try Suite.init();
    defer suite.deinit();
    var prng = std.Random.DefaultPrng.init(0x65787073);
    const random = prng.random();
    var room: [3][256]u8 = undefined;
    for (0..64) |i| {
        const size: usize = if (i < 32) 64 else if (i < 56) 128 else 256;
        random.bytes(&room[0]);
        random.bytes(&room[1]);
        random.bytes(&room[2]);
        const zeros = if (i % 2 == 0) 0 else random.uintLessThan(usize, size);
        @memset(room[2][size - zeros .. size], 0);
        if (zeros == 0) room[2][size - 1] |= 1;
        try add(&suite, .osaka, room[0][0..size], room[1][0..size], room[2][0..size], 0);
    }
    _ = try suite.check(.{ .threads = 64, .slice = 200_000 });
}

test "MODEXP on Cancun: old prices, long bases, no answer for a modulus above 1024 bytes" {
    var suite = try Suite.init();
    defer suite.deinit();
    const arena = suite.memory.allocator();
    var prng = std.Random.DefaultPrng.init(0x63616e63);
    const random = prng.random();
    const long = try arena.alloc(u8, 5000);
    var room: [2][100]u8 = undefined;
    for (0..64) |_| {
        const base = number(random, long, 1000 + random.uintAtMost(usize, 4000));
        const exponent = number(random, &room[0], random.uintAtMost(usize, 3));
        try add(&suite, .cancun, base, exponent, number(random, &room[1], random.uintAtMost(usize, 100)), 0);
        const few = base[0..random.uintAtMost(usize, 40)];
        try add(&suite, .cancun, few, number(random, &room[0], 40), room[1][0..20], 0);
    }
    _ = try suite.check(.{ .fork = .cancun, .threads = 64 });
    _ = try suite.check(.{ .fork = .cancun, .threads = 64, .slice = 5000 });
    const big = try std.mem.concat(arena, u8, &.{ &length(1), &length(1), &length(1025), "\x02\x02\x01" });
    const got = try suite.harness.run(arena, .{ .fork = .prague }, &.{.{ .id = 5, .input = big }});
    try std.testing.expectEqual(h.Status.unsupported_precompile, got[0].status);
}

test "MODEXP prices of the EIP tables and one gas less" {
    var suite = try Suite.init();
    defer suite.deinit();
    const arena = suite.memory.allocator();
    // Size of base and modulus, exponent, price by EIP-2565, price by EIP-7883.
    const Row = struct { usize, []const u8, u32, u32 };
    const ones: [32]u8 = @splat(0xff);
    const zeros: [32]u8 = @splat(0);
    const rows = [_]Row{
        .{ 64, "\x02", 200, 500 },               .{ 64, "\x01\x00\x01", 341, 2048 },
        .{ 128, "\x02", 200, 512 },              .{ 128, "\x01\x00\x01", 1365, 8192 },
        .{ 256, "\x03", 341, 2048 },             .{ 256, "\x01\x00\x01", 5461, 32768 },
        .{ 512, "\x03", 1365, 8192 },            .{ 512, "\x01\x00\x01", 21845, 131072 },
        .{ 1024, "\x02", 5461, 32768 },          .{ 1024, "\x01\x00\x01", 87381, 524288 },
        .{ 32, &ones, 1360, 4080 },              .{ 0, "", 200, 500 },
        .{ 32, &(ones ++ .{0xff}), 1402, 4336 }, .{ 1, &(zeros ++ .{1}), 200, 500 },
    };
    for ([_]Fork{ .cancun, .prague, .osaka }) |fork| {
        var calls: std.ArrayList(h.Call) = .empty;
        for (rows) |row| {
            const input = try std.mem.concat(arena, u8, &.{ &length(row[0]), &length(row[1].len), &length(row[0]) });
            const full = try arena.alloc(u8, 96 + 2 * row[0] + row[1].len);
            @memset(full, 0x35);
            @memcpy(full[0..96], input);
            @memcpy(full[96 + row[0] ..][0..row[1].len], row[1]);
            const cost = if (fork == .osaka) row[3] else row[2];
            try std.testing.expectEqual(cost, price(fork, row[0], row[1], row[1].len, row[0]));
            try calls.append(arena, .{ .id = 5, .input = full, .gas = cost });
            try calls.append(arena, .{ .id = 5, .input = full, .gas = cost - 1 });
        }
        const got = try suite.harness.run(arena, .{ .fork = fork, .threads = 28 }, calls.items);
        for (got, 0..) |r, i| {
            try std.testing.expectEqual(if (i % 2 == 0) h.Status.success else h.Status.out_of_gas, r.status);
            try std.testing.expectEqual(calls.items[i].gas, r.gas);
        }
    }
}

test "MODEXP length rules" {
    var suite = try Suite.init();
    defer suite.deinit();
    const arena = suite.memory.allocator();
    const huge: [32]u8 = @splat(0xff);
    const word33: [32]u8 = .{ 0, 0, 0, 1 } ++ @as([28]u8, @splat(0));
    // Base, exponent and modulus length; the status on Cancun and on Osaka.
    const Row = struct { [32]u8, [32]u8, [32]u8, h.Status, h.Status };
    const rows = [_]Row{
        .{ length(0), length(0), length(0), .success, .success },
        .{ length(0), huge, length(0), .success, .precompile },
        .{ length(0), word33, length(0), .success, .precompile },
        .{ huge, length(1), length(1), .out_of_gas, .precompile },
        .{ length(1), huge, length(1), .out_of_gas, .precompile },
        .{ length(1), length(1), huge, .out_of_gas, .precompile },
        .{ length(1025), length(0), length(1), .success, .precompile },
        .{ length(1), length(1025), length(1), .success, .precompile },
        .{ length(1), length(0), length(1025), .unsupported_precompile, .precompile },
        .{ length(1024), length(0), length(1024), .success, .success },
        .{ length(1 << 32), length(0), length(0), .out_of_gas, .precompile },
        .{ length(3), length(0), length(0), .success, .success },
    };
    for ([_]Fork{ .cancun, .osaka }) |fork| {
        var calls: [rows.len]h.Call = undefined;
        for (rows, &calls) |row, *call| {
            call.* = .{ .id = 5, .input = try std.mem.concat(arena, u8, &.{ &row[0], &row[1], &row[2], "\x07" }) };
        }
        const got = try suite.harness.run(arena, .{ .fork = fork, .threads = 32 }, &calls);
        for (rows, got) |row, r| {
            const want = if (fork == .osaka) row[4] else row[3];
            try std.testing.expectEqual(want, r.status);
            const len = std.mem.readInt(u256, &row[2], .big);
            if (want == .success) try std.testing.expectEqual(len, r.output.len);
            if (want == .out_of_gas or want == .precompile) try std.testing.expectEqual(30_000_000, r.gas);
        }
    }
    // Inputs shorter than the three lengths, and the light kernel.
    var short: [97]h.Call = undefined;
    for (&short, 0..) |*call, n| call.* = .{ .id = 5, .input = (try arena.dupe(u8, &@as([96]u8, @splat(0))))[0..n] };
    for (try suite.harness.run(arena, .{ .heavy = false }, &short)) |r| {
        try std.testing.expectEqual(h.Status.success, r.status);
        try std.testing.expectEqual(500, r.gas);
    }
    const one = try std.mem.concat(arena, u8, &.{ &length(1), &length(1), &length(1), "\x02\x02\x05" });
    const light = try suite.harness.run(arena, .{ .heavy = false }, &.{.{ .id = 5, .input = one }});
    try std.testing.expectEqual(h.retry, light[0].status);
}

test "MODEXP serializes every byte across vector boundaries" {
    var suite = try Suite.init();
    defer suite.deinit();
    // With exponent one and a larger modulus the result is the input,
    // left-padded to the requested width. No big integer oracle is needed.
    const exponent = [_]u8{1};
    const modulus: [65]u8 = @splat(0xff);
    var data: [65]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @intCast(i + 1);
    for (1..66) |width| {
        for ([_]usize{ width, 1 }) |len| {
            const input = try std.mem.concat(suite.memory.allocator(), u8, &.{
                &length(len), &length(1), &length(width), data[0..len], &exponent, modulus[0..width],
            });
            var expected: [65]u8 = @splat(0);
            @memcpy(expected[width - len .. width], data[0..len]);
            const gas: u32 = @intCast(price(.osaka, len, &exponent, 1, width));
            try suite.add(.{ .id = 5, .input = input, .gas = gas }, .{ .gas = gas, .output = expected[0..width] });
        }
    }
    try std.testing.expectEqual(130, try suite.check(.{}));
    try std.testing.expectEqual(130, try suite.check(.{ .slice = 100 }));
}
