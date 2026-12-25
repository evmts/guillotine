//! Device tests of shaders/u256.h: every function against Zig integer arithmetic.
//!
//!     dev.sh test tests/arith.zig shaders/unit.metal
//!
//! A failure prints the function, the seed, the case index and the operands.
const std = @import("std");
const gpu = @import("gpu");
const U256 = gpu.abi.U256;
const Buffer = gpu.device.Buffer;

/// Codes of `unit_apply` in shaders/unit.metal: EVM opcodes, then helpers.
const Op = enum(u32) {
    add = 0x01,
    mul,
    sub,
    div,
    sdiv,
    mod,
    smod,
    addmod,
    mulmod,
    exp,
    signextend,
    lt = 0x10,
    gt,
    slt,
    sgt,
    eq,
    iszero,
    @"and",
    @"or",
    xor,
    not,
    byte,
    shl,
    shr,
    sar,
    clz,
    add_carry = 0x100,
    carry,
    sub_borrow,
    borrow,
    sat32,
    bits,
    addr,
    addr_eq,
    max = 0x10d,
    mod_wide,
    mul_high,
    reciprocal,
    funnel,
};

const unary = [_]Op{ .iszero, .not, .clz, .sat32, .bits, .addr, .max, .reciprocal };
const binary = [_]Op{
    .add, .mul, .sub,       .div,   .sdiv,       .mod,    .smod,    .signextend, .lt,
    .gt,  .slt, .sgt,       .eq,    .@"and",     .@"or",  .xor,     .byte,       .shl,
    .shr, .sar, .add_carry, .carry, .sub_borrow, .borrow, .addr_eq, .mul_high,   .funnel,
};
const ternary = [_]Op{ .addmod, .mulmod };

fn signed(x: u256) i256 {
    return @bitCast(x);
}
fn flag(x: bool) u256 {
    return @intFromBool(x);
}
fn power(base: u256, exponent: u256) u256 {
    var r: u256 = 1;
    var b = base;
    var e = exponent;
    while (e != 0) : (e >>= 1) {
        if (e & 1 == 1) r *%= b;
        b *%= b;
    }
    return r;
}
fn shift(op: Op, n: u256, x: u256) u256 {
    const fill: u256 = if (op == .sar and signed(x) < 0) std.math.maxInt(u256) else 0;
    if (n > 255) return fill;
    const s: u8 = @intCast(n);
    return switch (op) {
        .shl => x << s,
        .shr => x >> s,
        else => @bitCast(signed(x) >> s),
    };
}
fn signextend(index: u256, x: u256) u256 {
    if (index > 30) return x;
    const pad: u8 = @intCast(248 - 8 * index);
    return @bitCast(signed(x << pad) >> pad);
}
fn sdiv(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    if (signed(b) == -1) return 0 -% a;
    return @bitCast(@divTrunc(signed(a), signed(b)));
}
fn smod(a: u256, b: u256) u256 {
    if (b == 0 or signed(b) == -1) return 0;
    const m = @abs(signed(a)) % @abs(signed(b));
    return if (signed(a) < 0) 0 -% m else m;
}
fn wide(high: u256, low: u256) u512 {
    return @as(u512, high) << 256 | low;
}

/// The oracle. Operands are in EVM stack order, first popped first.
fn expected(op: Op, a: u256, b: u256, c: u256) u256 {
    const low160 = std.math.maxInt(u160);
    return switch (op) {
        .add, .add_carry => a +% b,
        .mul => a *% b,
        .sub, .sub_borrow => a -% b,
        .div => if (b == 0) 0 else a / b,
        .sdiv => sdiv(a, b),
        .mod => if (b == 0) 0 else a % b,
        .smod => smod(a, b),
        .addmod => if (c == 0) 0 else @intCast((@as(u512, a) + b) % c),
        .mulmod => if (c == 0) 0 else @intCast((@as(u512, a) * b) % c),
        .exp => power(a, b),
        .signextend => signextend(a, b),
        .lt, .borrow => flag(a < b),
        .gt => flag(a > b),
        .slt => flag(signed(a) < signed(b)),
        .sgt => flag(signed(a) > signed(b)),
        .eq => flag(a == b),
        .iszero => flag(a == 0),
        .@"and" => a & b,
        .@"or" => a | b,
        .xor => a ^ b,
        .not => ~a,
        .byte => if (a > 31) 0 else (b >> @intCast(248 - 8 * a)) & 0xff,
        .shl, .shr, .sar => shift(op, a, b),
        .clz => @clz(a),
        .carry => flag(@addWithOverflow(a, b)[1] == 1),
        .sat32 => @min(a, 0xffff_ffff),
        .bits => 256 - @as(u256, @clz(a)),
        .addr => a & low160,
        .addr_eq => flag(a & low160 == b & low160),
        .max => std.math.maxInt(u256),
        .mod_wide => @intCast(wide(a, b) % c),
        .mul_high => @intCast((@as(u512, a) * b) >> 256),
        // floor((2^96 - 1) / d) - 2^32 for d = a mod 2^64 with bit 63 set.
        .reciprocal => std.math.maxInt(u96) / (@as(u96, @as(u64, @truncate(a))) | 1 << 63) - (1 << 32),
        .funnel => @as(u32, @truncate(@as(u64, @truncate(a)) >> @truncate(b))),
    };
}

const Table = extern struct { a: u64, b: u64, c: u64, out: u64 };
/// Case i uses a[i % na], b[i / na % nb], c[i / na / nb % nc]; with na = 0 entry i of each array.
const Params = extern struct { base: u32 = 0, na: u32 = 0, nb: u32 = 0, nc: u32 = 0 };

const Harness = struct {
    const capacity = 1 << 20;

    dev: gpu.device.Device,
    lib: gpu.device.Library,
    a: Buffer,
    b: Buffer,
    c: Buffer,
    out: Buffer,
    table: Buffer,

    fn init() !Harness {
        var dev = try gpu.device.Device.init(std.testing.allocator);
        errdefer dev.deinit();
        var lib = try dev.library(@embedFile("metallib"));
        errdefer lib.deinit();
        var buffers: [4]Buffer = undefined;
        var made: usize = 0;
        errdefer for (buffers[0..made]) |*buffer| buffer.deinit();
        while (made < buffers.len) : (made += 1) buffers[made] = try dev.buffer(capacity * @sizeOf(U256));
        const table = try dev.buffer(@sizeOf(Table));
        const a, const b, const c, const out = buffers;
        table.slice(Table)[0] = .{ .a = a.address, .b = b.address, .c = c.address, .out = out.address };
        return .{ .dev = dev, .lib = lib, .a = a, .b = b, .c = c, .out = out, .table = table };
    }

    fn deinit(self: *Harness) void {
        for ([_]*Buffer{ &self.a, &self.b, &self.c, &self.out, &self.table }) |buffer| buffer.deinit();
        self.lib.deinit();
        self.dev.deinit();
    }

    /// Runs `count` cases on the device, in dispatches of at most 2^18 threads.
    fn run(self: *Harness, op: Op, params: Params, count: u32) !void {
        var pipeline = try self.dev.pipeline(self.lib, "unit_arith", &.{ 0, 0, @backingInt(op) });
        defer pipeline.deinit();
        @memset(self.out.slice(u8)[0 .. count * @sizeOf(U256)], 0xa5);
        var commands = try self.dev.begin();
        var p = params;
        while (p.base < count) : (p.base += 1 << 18) {
            commands.dispatch(pipeline, self.table, std.mem.asBytes(&p), @min(count - p.base, 1 << 18));
        }
        commands.commit();
        _ = try commands.wait();
    }

    /// Runs `count` cases and compares every result with the oracle.
    fn check(self: *Harness, op: Op, params: Params, count: u32, seed: u64) !void {
        try self.run(op, params, count);
        const a = self.a.slice(U256);
        const b = self.b.slice(U256);
        const c = self.c.slice(U256);
        for (self.out.slice(U256)[0..count], 0..) |got, i| {
            const all = params.na != 0;
            const x = a[if (all) i % params.na else i].int();
            const y = b[if (all) i / params.na % params.nb else i].int();
            const z = c[if (all) i / params.na / params.nb % params.nc else i].int();
            const want = expected(op, x, y, z);
            if (got.int() == want) continue;
            std.debug.print("{t} seed={x} case={d}\n a={x}\n b={x}\n c={x}\n got={x}\nwant={x}\n", .{
                op, seed, i, x, y, z, got.int(), want,
            });
            return error.TestUnexpectedResult;
        }
    }

    fn fill(buffer: Buffer, values: []const u256) u32 {
        for (buffer.slice(U256)[0..values.len], values) |*to, value| to.* = .from(value);
        return @intCast(values.len);
    }
};

/// 2^k - 1, 2^k, 2^k + 1 and -2^k for the given exponents.
fn boundaries(exponents: []const u8, out: []u256) []u256 {
    for (exponents, 0..) |k, i| {
        const bit = @as(u256, 1) << k;
        out[4 * i ..][0..4].* = .{ bit - 1, bit, bit + 1, 0 -% bit };
    }
    return out[0 .. 4 * exponents.len];
}
fn everyExponent() [256]u8 {
    var out: [256]u8 = undefined;
    for (&out, 0..) |*k, i| k.* = @intCast(i);
    return out;
}

test "all pairs of boundary values" {
    var h = try Harness.init();
    defer h.deinit();
    var space: [1024]u256 = undefined;
    const values = boundaries(&everyExponent(), &space);
    const n = Harness.fill(h.a, values);
    _ = Harness.fill(h.b, values);
    for (unary) |op| try h.check(op, .{ .na = n, .nb = 1, .nc = 1 }, n, 0);
    for (binary) |op| try h.check(op, .{ .na = n, .nb = n, .nc = 1 }, n * n, 0);
}

test "powers of boundary values" {
    var h = try Harness.init();
    defer h.deinit();
    var space: [1024]u256 = undefined;
    const n = Harness.fill(h.a, boundaries(&everyExponent(), &space));
    var small: [256]u256 = undefined;
    const exponents = boundaries(&.{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 31, 32, 33, 63, 64, 128, 224, 255 }, &small);
    const m = Harness.fill(h.b, exponents);
    try h.check(.exp, .{ .na = n, .nb = m, .nc = 1 }, n * m, 0);
}

test "triples of boundary values" {
    var h = try Harness.init();
    defer h.deinit();
    const exponents = [_]u8{
        0, 1, 2, 31, 32, 33, 63, 64, 65, 95, 96, 97, 127, 128, 129, 159, 160, 191, 192, 223, 224, 225, 253, 254, 255,
    };
    var space: [100]u256 = undefined;
    const values = boundaries(&exponents, &space);
    const n = Harness.fill(h.a, values);
    _ = Harness.fill(h.b, values);
    _ = Harness.fill(h.c, values);
    for (ternary) |op| try h.check(op, .{ .na = n, .nb = n, .nc = n }, n * n * n, 0);
}

test "every shift amount and byte index" {
    var h = try Harness.init();
    defer h.deinit();
    var amounts: [512]u256 = undefined;
    for (&amounts, 0..) |*x, i| x.* = i;
    const n = Harness.fill(h.a, &amounts);
    var space: [1024]u256 = undefined;
    const m = Harness.fill(h.b, boundaries(&everyExponent(), &space));
    for ([_]Op{ .shl, .shr, .sar, .byte, .signextend }) |op| {
        try h.check(op, .{ .na = n, .nb = m, .nc = 1 }, n * m, 0);
    }
}

/// A number with many extreme limbs and a random length.
fn sparse(r: std.Random) u256 {
    var limbs: [8]u32 = undefined;
    const kinds = r.int(u32);
    for (&limbs, 0..) |*limb, i| {
        limb.* = switch (@as(u3, @truncate(kinds >> @intCast(3 * i)))) {
            0, 1 => 0,
            2, 3 => 0xffff_ffff,
            4 => r.int(u32) & 0x8000_0001,
            5 => r.int(u32) | 0x7fff_fffe,
            else => r.int(u32),
        };
    }
    const value: u256 = @bitCast(limbs);
    return switch (@as(u3, @truncate(kinds >> 24))) {
        0, 1 => value,
        2, 3 => value >> r.int(u8),
        4, 5 => r.int(u256) >> r.int(u8),
        6 => r.int(u256),
        7 => (@as(u256, 1) << r.int(u8)) +% (r.int(u2) -% @as(u256, 1)),
    };
}

const seeds = [_]u64{ 0x6172697468303031, 0x6172697468303032 };

test "random operands" {
    var h = try Harness.init();
    defer h.deinit();
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        for (h.a.slice(U256), h.b.slice(U256), h.c.slice(U256)) |*a, *b, *c| {
            a.* = .from(sparse(r));
            b.* = .from(sparse(r));
            c.* = .from(sparse(r));
        }
        for (unary ++ binary ++ ternary) |op| try h.check(op, .{}, Harness.capacity, seed);
        try h.check(.exp, .{}, Harness.capacity / 8, seed);
    }
}

test "random shifts and byte indices" {
    var h = try Harness.init();
    defer h.deinit();
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        for (h.a.slice(U256), h.b.slice(U256)) |*a, *b| {
            const n = r.int(u16) & 0x1ff;
            a.* = .from(if (r.int(u4) == 0) sparse(r) else n >> r.int(u3));
            b.* = .from(sparse(r));
        }
        for ([_]Op{ .shl, .shr, .sar, .byte, .signextend }) |op| try h.check(op, .{}, Harness.capacity, seed);
    }
}

/// A dividend q * b + r below 2^256 whose quotient digits and remainder are extreme.
fn dividend(r: std.Random, b: u256) u256 {
    const ones: u256 = std.math.maxInt(u256);
    const q = sparse(r) & (ones >> @intCast(255 - @clz(b)));
    const rest = switch (r.int(u2)) {
        0 => 0,
        1 => b - 1,
        2 => 1 % b,
        3 => sparse(r) % b,
    };
    const x = @as(u512, q) * b + rest;
    // Clears the top quotient bit when the product does not fit.
    return if (x >> 256 == 0) @intCast(x) else @intCast(x - (b << @intCast(@clz(b))));
}

test "division with chosen quotient digits" {
    var h = try Harness.init();
    defer h.deinit();
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        for (h.a.slice(U256), h.b.slice(U256)) |*a, *b| {
            const n = @max(sparse(r), 1);
            a.* = .from(dividend(r, n));
            b.* = .from(n);
        }
        for ([_]Op{ .div, .mod, .sdiv, .smod }) |op| try h.check(op, .{}, Harness.capacity, seed);
    }
}

test "512-bit reduction with chosen quotient digits" {
    var h = try Harness.init();
    defer h.deinit();
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        for (h.a.slice(U256), h.b.slice(U256), h.c.slice(U256)) |*a, *b, *c| {
            const n = @max(sparse(r), 1);
            const rest = if (r.boolean()) n - 1 else sparse(r) % n;
            const x = @as(u512, sparse(r)) * n + rest;
            a.* = .from(@intCast(x >> 256));
            b.* = .from(@truncate(x));
            c.* = .from(n);
        }
        try h.check(.mod_wide, .{}, Harness.capacity, seed);
    }
}

test "modular operations near the modulus" {
    var h = try Harness.init();
    defer h.deinit();
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        for (h.a.slice(U256), h.b.slice(U256), h.c.slice(U256)) |*a, *b, *c| {
            const n = @max(sparse(r), 1);
            a.* = .from(n -% (r.int(u2) % n));
            b.* = .from(n +% r.int(u2) -% @as(u256, r.int(u2)));
            c.* = .from(n);
        }
        for (ternary) |op| try h.check(op, .{}, Harness.capacity, seed);
    }
}

test "every 32-bit reciprocal" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var lib = try dev.library(@embedFile("metallib"));
    defer lib.deinit();
    var kernel = try dev.pipeline(lib, "unit_reciprocal", &.{ 0, 0, 0 });
    defer kernel.deinit();
    var wrong = try dev.buffer(8);
    defer wrong.deinit();
    var table = try dev.buffer(16);
    defer table.deinit();
    table.slice(u64)[0..2].* = .{ wrong.address, wrong.address + 4 };
    var base: u32 = 0;
    while (base < 1 << 31) : (base += 1 << 28) {
        var commands = try dev.begin();
        commands.dispatch(kernel, table, std.mem.asBytes(&base), 1 << 28);
        commands.commit();
        _ = try commands.wait();
    }
    // Number of wrong divisors and one of them.
    try std.testing.expectEqualSlices(u32, &.{ 0, 0 }, wrong.slice(u32)[0..2]);
}
