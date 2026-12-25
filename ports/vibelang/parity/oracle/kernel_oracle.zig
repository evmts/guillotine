//! Kernel oracle: `chain.<op> <n> a b c` with the baseline's own 256-bit arithmetic.
//!
//!     x = a; n times: x = op(x, b, c) ^ a
//!
//! Every step needs the previous one, so neither side can skip, reorder or vectorize the chain.
//! DIV, MOD, ADDMOD and MULMOD call src/core/wide_arith.zig, as the opcode handlers do.
const std = @import("std");
const wide = @import("core/wide_arith.zig");

extern "c" fn printf(format: [*:0]const u8, ...) c_int;
extern "c" fn fflush(stream: ?*anyopaque) c_int;
extern "c" fn exit(code: c_int) noreturn;
extern "c" fn read(fd: c_int, buffer: [*]u8, count: usize) isize;
extern "c" fn clock_gettime(clock: c_int, time: *[2]i64) c_int;
extern "c" fn malloc(size: usize) ?[*]u8;

const Op = enum { add, mul, sub, div, mod, addmod, mulmod };

inline fn step(comptime op: Op, x: u256, b: u256, c: u256) u256 {
    return switch (op) {
        .add => x +% b,
        .mul => x *% b,
        .sub => x -% b,
        .div => wide.div(x, b),
        .mod => wide.rem(x, b),
        .addmod => wide.addmod(x, b, c),
        .mulmod => wide.mulmod(x, b, c),
    };
}

noinline fn chain(comptime op: Op, n: u64, a: u256, b: u256, c: u256) u256 {
    var x = a;
    var i: u64 = 0;
    while (i < n) : (i += 1) x = step(op, x, b, c) ^ a;
    return x;
}

fn now() u64 {
    var t: [2]i64 = undefined;
    if (clock_gettime(1, &t) != 0) bad("clock");
    return @as(u64, @intCast(t[0])) * std.time.ns_per_s + @as(u64, @intCast(t[1]));
}

fn bad(why: [*:0]const u8) noreturn {
    _ = printf("kernel oracle: %s\n", why);
    _ = fflush(null);
    exit(3);
}

fn hex(word: []const u8) u256 {
    return std.fmt.parseInt(u256, word, 16) catch bad("bad word");
}

pub export fn main() c_int {
    const cap = 1 << 26;
    const buffer = (malloc(cap) orelse bad("out of memory"))[0..cap];
    var len: usize = 0;
    while (len < cap) {
        const n = read(0, buffer.ptr + len, cap - len);
        if (n < 0) bad("read");
        if (n == 0) break;
        len += @intCast(n);
    }
    if (len == cap) bad("input too long");
    _ = printf("vibelang-parity 1 guillotine-zig-kernel chain.add,chain.mul,chain.sub,chain.div,chain.mod,chain.addmod,chain.mulmod,bench\n");
    var count: u64 = 0;
    var lines = std.mem.tokenizeScalar(u8, buffer[0..len], '\n');
    while (lines.next()) |line| : (count += 1) {
        var words = std.mem.splitScalar(u8, line, ' ');
        const id = words.next().?;
        var name = words.next() orelse bad("no operation");
        var repeat: u64 = 1;
        const timed = std.mem.eql(u8, name, "bench");
        if (timed) {
            repeat = @intCast(hex(words.next() orelse bad("no iterations")));
            name = words.next() orelse bad("no operation");
        }
        if (repeat == 0 or !std.mem.startsWith(u8, name, "chain.")) bad("bad request");
        const op = std.meta.stringToEnum(Op, name[6..]) orelse bad("unknown operation");
        const n: u64 = @intCast(hex(words.next() orelse bad("short request")));
        const a = hex(words.next() orelse bad("short request"));
        const b = hex(words.next() orelse bad("short request"));
        const c = hex(words.next() orelse bad("short request"));
        if (words.next() != null) bad("trailing words");
        var x: u256 = 0;
        // Volatile, so the compiler cannot prove that every repetition computes the same value and
        // move the chain out of the timed loop.
        var operands = [3]u256{ a, b, c };
        const live: *volatile [3]u256 = &operands;
        const start = now();
        switch (op) {
            inline else => |o| for (0..repeat) |_| {
                x = chain(o, n, live[0], live[1], live[2]);
                std.mem.doNotOptimizeAway(x);
            },
        }
        const ns = now() - start;
        _ = printf("%.*s ok ", @as(c_int, @intCast(id.len)), id.ptr);
        if (timed) _ = printf("%llx ", ns);
        _ = printf("%016llx%016llx%016llx%016llx\n", @as(u64, @truncate(x >> 192)), @as(u64, @truncate(x >> 128)), @as(u64, @truncate(x >> 64)), @as(u64, @truncate(x)));
    }
    _ = printf("end %llu\n", count);
    _ = fflush(null);
    return 0;
}
