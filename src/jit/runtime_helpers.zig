//! Default runtime helpers called by native code through `RuntimeHelpers`.
//!
//! The memory helpers grow memory through `ctx.helpers.memory_grow`; the
//! default grower uses `std.heap.page_allocator`. Helpers that take the
//! context return 0 or the `ExitCode` that ends the run.

const std = @import("std");
const root = @import("root.zig");

const JitContext = root.JitContext;
const ExitCode = root.ExitCode;

const ok: u32 = 0;
const oog: u32 = @backingInt(ExitCode.out_of_gas);
const bounds: u32 = @backingInt(ExitCode.out_of_bounds);
const sign_bit: u256 = 1 << 255;
const minus_one: u256 = std.math.maxInt(u256);

pub fn div(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const x = a.*;
    const y = b.*;
    out.* = if (y == 0) 0 else x / y;
}

pub fn sdiv(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const x = a.*;
    const y = b.*;
    if (y == 0) {
        out.* = 0;
        return;
    }
    if (x == sign_bit and y == minus_one) {
        out.* = sign_bit;
        return;
    }
    const q = @divTrunc(@as(i256, @bitCast(x)), @as(i256, @bitCast(y)));
    out.* = @bitCast(q);
}

pub fn mod(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const x = a.*;
    const y = b.*;
    out.* = if (y == 0) 0 else x % y;
}

pub fn smod(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const x = a.*;
    const y = b.*;
    if (y == 0 or y == minus_one) {
        out.* = 0;
        return;
    }
    const r = @rem(@as(i256, @bitCast(x)), @as(i256, @bitCast(y)));
    out.* = @bitCast(r);
}

pub fn addmod(a: *const u256, b: *const u256, n: *const u256, out: *u256) callconv(.c) void {
    const x = a.*;
    const y = b.*;
    const m = n.*;
    if (m == 0) {
        out.* = 0;
        return;
    }
    if ((x | y | m) <= std.math.maxInt(u64)) {
        const xm: u128 = @as(u64, @truncate(x));
        const ym: u128 = @as(u64, @truncate(y));
        const mm: u128 = @as(u64, @truncate(m));
        out.* = @intCast((xm + ym) % mm);
        return;
    }
    const sum = @addWithOverflow(x, y);
    if (sum[1] == 0) {
        out.* = if (sum[0] < m) sum[0] else sum[0] % m;
        return;
    }
    out.* = @intCast((@as(u257, x) + y) % m);
}

pub fn mulmod(a: *const u256, b: *const u256, n: *const u256, out: *u256) callconv(.c) void {
    const x = a.*;
    const y = b.*;
    const m = n.*;
    if (m == 0) {
        out.* = 0;
        return;
    }
    if ((x | y | m) <= std.math.maxInt(u64)) {
        const xm: u128 = @as(u64, @truncate(x));
        const ym: u128 = @as(u64, @truncate(y));
        const mm: u128 = @as(u64, @truncate(m));
        out.* = @intCast((xm * ym) % mm);
        return;
    }
    const prod: u512 = @as(u512, x) * y;
    // Uniswap FullMath fast path: (x * y) mod (2^256 - 1) via 2^256 == 1 (mod 2^256 - 1).
    if (m == minus_one) {
        const lo: u256 = @truncate(prod);
        const hi: u256 = @truncate(prod >> 256);
        const s = @addWithOverflow(lo, hi);
        const folded = s[0] +% @as(u256, s[1]);
        out.* = if (folded == minus_one) 0 else folded;
        return;
    }
    if (prod <= minus_one) {
        const lo: u256 = @truncate(prod);
        out.* = if (lo < m) lo else lo % m;
        return;
    }
    out.* = @intCast(prod % m);
}

pub fn signextend(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const index = a.*;
    const x = b.*;
    if (index >= 31) {
        out.* = x;
        return;
    }
    const bit: u8 = @intCast(index * 8 + 7);
    const mask: u256 = (@as(u256, 1) << bit) - 1;
    if ((x >> bit) & 1 == 1) {
        out.* = x | ~mask;
        return;
    }
    out.* = x & mask;
}

pub fn byte(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const index = a.*;
    const x = b.*;
    if (index >= 32) {
        out.* = 0;
        return;
    }
    const shift: u8 = @intCast((31 - index) * 8);
    out.* = (x >> shift) & 0xFF;
}

pub fn shl(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const shift = a.*;
    const value = b.*;
    out.* = if (shift >= 256) 0 else value << @intCast(shift);
}

pub fn shr(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const shift = a.*;
    const value = b.*;
    out.* = if (shift >= 256) 0 else value >> @intCast(shift);
}

pub fn sar(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
    const shift = a.*;
    const value: i256 = @bitCast(b.*);
    if (shift >= 256) {
        out.* = if (value < 0) minus_one else 0;
        return;
    }
    out.* = @bitCast(value >> @intCast(shift));
}

pub fn clz(a: *const u256, out: *u256) callconv(.c) void {
    out.* = @clz(a.*);
}

fn chargeGas(ctx: *JitContext, cost: u128) bool {
    if (ctx.gas_remaining < 0) return false;
    if (cost > @as(u128, @intCast(ctx.gas_remaining))) return false;
    ctx.gas_remaining -= @intCast(cost);
    return true;
}

fn words(size: u128) u128 {
    return (size + 31) / 32;
}

pub fn memoryCost(word_count: usize) u128 {
    const count: u128 = word_count;
    return 3 * count + count * count / 512;
}

/// Charges expansion gas and grows memory to cover `[offset, offset+size)`.
/// A zero `size` never expands, whatever the offset.
pub fn expand(ctx: *JitContext, offset: u256, size: u256) u32 {
    if (size == 0) return ok;
    if (offset > ctx.memory_limit or size > ctx.memory_limit) return bounds;
    const end = @as(u128, @intCast(offset)) + @as(u128, @intCast(size));
    const new_len = std.math.cast(usize, words(end) * 32) orelse return bounds;
    if (new_len > ctx.memory_limit) return bounds;
    if (new_len <= ctx.memory_len) return ok;
    const cost = std.math.cast(u64, memoryCost(new_len / 32)) orelse return oog;
    if (!chargeGas(ctx, cost - ctx.memory_cost)) return oog;
    if (ctx.helpers.memory_resize) |resize| {
        const rc = resize(ctx, new_len);
        if (rc != ok) return rc;
        // A host hook that reports success without the memory it promised
        // must not be trusted with native reads and writes.
        const resized = ctx.memory_ptr != null and ctx.memory_len >= new_len and ctx.memory_cap >= ctx.memory_len;
        if (!resized) return @backingInt(ExitCode.fallback);
    } else {
        if (new_len > ctx.memory_cap) {
            const rc = ctx.helpers.memory_grow(ctx, new_len);
            if (rc != ok) return rc;
        }
        const ptr = ctx.memory_ptr orelse return @backingInt(ExitCode.fallback);
        if (ctx.memory_cap < new_len or ctx.memory_len > new_len) return @backingInt(ExitCode.fallback);
        @memset(ptr[ctx.memory_len..new_len], 0);
        ctx.memory_len = new_len;
    }
    ctx.memory_cost = cost;
    return ok;
}

/// Active memory. Callers reach this only after `expand` succeeded with a
/// nonzero size, which leaves `memory_ptr` non-null.
fn mem(ctx: *JitContext) [*]u8 {
    return ctx.memory_ptr.?;
}

/// Number of bytes needed to represent `exponent`; 0 for zero.
pub fn exponentBytes(exponent: u256) u32 {
    return (256 - @as(u32, @clz(exponent)) + 7) / 8;
}

/// O(1) exact `base ^ exponent mod 2^256` for high-frequency special cases
/// (`exponent == 0`, `base == 1`, `base == 2^256 - 1`, even `base` with
/// `exponent >= 256` or `base == 0`, and power-of-two `base = 2^k`).
inline fn expSpecialFast(base: u256, exponent: u256) ?u256 {
    if (exponent == 0) return 1;
    if (base == 1) return 1;
    if (base == std.math.maxInt(u256)) {
        return if ((exponent & 1) == 0) 1 else std.math.maxInt(u256);
    }
    if ((base & 1) == 0) {
        if (exponent >= 256 or base == 0) return 0;
        if ((base & (base - 1)) == 0) {
            const bit_shift: u16 = @as(u16, @ctz(base)) * @as(u16, @truncate(exponent));
            return if (bit_shift >= 256) 0 else @as(u256, 1) << @as(u8, @intCast(bit_shift));
        }
    }
    return null;
}

/// Right-to-left square-and-multiply over the exponent's 64-bit limbs, skipping the
/// unused final squaring after the highest set bit.
fn expBySquaring(base: u256, exponent: u256) u256 {
    const limbs = [4]u64{
        @truncate(exponent),
        @truncate(exponent >> 64),
        @truncate(exponent >> 128),
        @truncate(exponent >> 192),
    };
    var count: usize = limbs.len;
    while (count > 0 and limbs[count - 1] == 0) count -= 1;
    if (count == 0) return 1;

    var result: u256 = 1;
    var power = base;
    for (limbs[0 .. count - 1]) |limb| {
        var bits = limb;
        for (0..64) |_| {
            if (bits & 1 == 1) result *%= power;
            power *%= power;
            bits >>= 1;
        }
    }
    var bits = limbs[count - 1];
    for (0..64) |_| {
        if (bits & 1 == 1) result *%= power;
        bits >>= 1;
        if (bits == 0) break;
        power *%= power;
    }
    return result;
}

/// EXP. `byte_gas` is the fork's gas per exponent byte: 10 before Spurious
/// Dragon, 50 from it (EIP-160). The static 10 gas is charged by the caller.
pub fn exp(ctx: *JitContext, byte_gas: u32) callconv(.c) u32 {
    const base = ctx.stack_ptr[0];
    const exponent = ctx.stack_ptr[1];
    if (!chargeGas(ctx, @as(u128, byte_gas) * exponentBytes(exponent))) return oog;
    const result = expSpecialFast(base, exponent) orelse expBySquaring(base, exponent);
    ctx.stack_ptr += 1;
    ctx.stack_ptr[0] = result;
    return ok;
}

pub fn calldataload(ctx: *JitContext) callconv(.c) void {
    const offset = ctx.stack_ptr[0];
    var buf = @as([32]u8, @splat(0));
    if (offset < ctx.calldata_len) {
        const start: usize = @intCast(offset);
        const n = @min(32, ctx.calldata_len - start);
        @memcpy(buf[0..n], ctx.calldata_ptr[start .. start + n]);
    }
    ctx.stack_ptr[0] = std.mem.readInt(u256, &buf, .big);
}

pub fn mload(ctx: *JitContext) callconv(.c) u32 {
    const offset = ctx.stack_ptr[0];
    const rc = expand(ctx, offset, 32);
    if (rc != ok) return rc;
    const start: usize = @intCast(offset);
    ctx.stack_ptr[0] = std.mem.readInt(u256, mem(ctx)[start..][0..32], .big);
    return ok;
}

pub fn mstore(ctx: *JitContext) callconv(.c) u32 {
    const offset = ctx.stack_ptr[0];
    const value = ctx.stack_ptr[1];
    ctx.stack_ptr += 2;
    const rc = expand(ctx, offset, 32);
    if (rc != ok) return rc;
    const start: usize = @intCast(offset);
    std.mem.writeInt(u256, mem(ctx)[start..][0..32], value, .big);
    return ok;
}

pub fn mstore8(ctx: *JitContext) callconv(.c) u32 {
    const offset = ctx.stack_ptr[0];
    const value = ctx.stack_ptr[1];
    ctx.stack_ptr += 2;
    const rc = expand(ctx, offset, 1);
    if (rc != ok) return rc;
    const start: usize = @intCast(offset);
    mem(ctx)[start] = @truncate(value);
    return ok;
}

pub fn mcopy(ctx: *JitContext) callconv(.c) u32 {
    const dest = ctx.stack_ptr[0];
    const src = ctx.stack_ptr[1];
    const size = ctx.stack_ptr[2];
    ctx.stack_ptr += 3;
    if (size == 0) return ok;
    if (size > std.math.maxInt(u64)) return oog;
    if (!chargeGas(ctx, 3 * words(@intCast(size)))) return oog;
    const rc = expand(ctx, @max(dest, src), size);
    if (rc != ok) return rc;
    const d: usize = @intCast(dest);
    const s: usize = @intCast(src);
    const n: usize = @intCast(size);
    const m = mem(ctx);
    @memmove(m[d .. d + n], m[s .. s + n]);
    return ok;
}

pub fn ret(ctx: *JitContext, is_revert: u32) callconv(.c) u32 {
    _ = is_revert;
    const offset = ctx.stack_ptr[0];
    const size = ctx.stack_ptr[1];
    ctx.stack_ptr += 2;
    const rc = expand(ctx, offset, size);
    if (rc != ok) return rc;
    if (size == 0) {
        ctx.output_offset = 0;
        ctx.output_len = 0;
        return ok;
    }
    ctx.output_offset = @intCast(offset);
    ctx.output_len = @intCast(size);
    return ok;
}

pub fn keccak256(ctx: *JitContext) callconv(.c) u32 {
    const offset = ctx.stack_ptr[0];
    const size = ctx.stack_ptr[1];
    ctx.stack_ptr += 1;
    if (size > std.math.maxInt(u64)) return oog;
    if (!chargeGas(ctx, 6 * words(@intCast(size)))) return oog;
    const rc = expand(ctx, offset, size);
    if (rc != ok) return rc;
    var digest: [32]u8 = undefined;
    if (size == 0) {
        std.crypto.hash.sha3.Keccak256.hash(&.{}, &digest, .{});
    } else {
        const start: usize = @intCast(offset);
        const n: usize = @intCast(size);
        std.crypto.hash.sha3.Keccak256.hash(mem(ctx)[start .. start + n], &digest, .{});
    }
    ctx.stack_ptr[0] = std.mem.readInt(u256, &digest, .big);
    return ok;
}

pub fn memoryGrow(ctx: *JitContext, new_len: usize) callconv(.c) u32 {
    const allocator = std.heap.page_allocator;
    const cap = @max(new_len, ctx.memory_cap *| 2, 4096);
    const fresh = allocator.alloc(u8, cap) catch return @backingInt(ExitCode.fallback);
    if (ctx.memory_ptr) |old| {
        @memcpy(fresh[0..ctx.memory_len], old[0..ctx.memory_len]);
        allocator.free(old[0..ctx.memory_cap]);
    }
    ctx.memory_ptr = fresh.ptr;
    ctx.memory_cap = cap;
    return ok;
}

pub fn memoryFree(ctx: *JitContext) callconv(.c) void {
    if (ctx.memory_ptr) |old| std.heap.page_allocator.free(old[0..ctx.memory_cap]);
    ctx.memory_ptr = null;
    ctx.memory_cap = 0;
    ctx.memory_len = 0;
    ctx.memory_cost = 0;
}

const testing = std.testing;

test "exponentBytes counts significant bytes" {
    try testing.expectEqual(@as(u32, 0), exponentBytes(0));
    try testing.expectEqual(@as(u32, 1), exponentBytes(1));
    try testing.expectEqual(@as(u32, 1), exponentBytes(0xFF));
    try testing.expectEqual(@as(u32, 2), exponentBytes(0x100));
    try testing.expectEqual(@as(u32, 31), exponentBytes((1 << 248) - 1));
    try testing.expectEqual(@as(u32, 32), exponentBytes(1 << 248));
    try testing.expectEqual(@as(u32, 32), exponentBytes(std.math.maxInt(u256)));
}

test "exp charges the given byte gas and runs out exactly one gas short" {
    const Case = struct { exponent: u256, byte_gas: u32, cost: i64 };
    const cases = [_]Case{
        .{ .exponent = 0, .byte_gas = 10, .cost = 0 },
        .{ .exponent = 0, .byte_gas = 50, .cost = 0 },
        .{ .exponent = 0xFF, .byte_gas = 10, .cost = 10 },
        .{ .exponent = 0xFF, .byte_gas = 50, .cost = 50 },
        .{ .exponent = 0x100, .byte_gas = 10, .cost = 20 },
        .{ .exponent = 0x100, .byte_gas = 50, .cost = 100 },
        .{ .exponent = std.math.maxInt(u256), .byte_gas = 10, .cost = 320 },
        .{ .exponent = std.math.maxInt(u256), .byte_gas = 50, .cost = 1600 },
    };
    for (cases) |case| {
        var frame: root.Frame = undefined;
        frame.init(case.cost, &.{}, &root.default_helpers);
        defer frame.deinit();
        try frame.push(case.exponent);
        try frame.push(3);
        try testing.expectEqual(ok, exp(&frame.ctx, case.byte_gas));
        try testing.expectEqual(@as(i64, 0), frame.ctx.gas_remaining);
        try testing.expectEqual(@as(usize, 1), frame.stackItems().len);
        var want: u256 = 1;
        var base: u256 = 3;
        var e = case.exponent;
        while (e != 0) : (e >>= 1) {
            if (e & 1 == 1) want *%= base;
            base *%= base;
        }
        try testing.expectEqual(want, frame.stackItems()[0]);

        if (case.cost == 0) continue;
        var short: root.Frame = undefined;
        short.init(case.cost - 1, &.{}, &root.default_helpers);
        defer short.deinit();
        try short.push(case.exponent);
        try short.push(3);
        try testing.expectEqual(oog, exp(&short.ctx, case.byte_gas));
        try testing.expectEqual(@as(usize, 2), short.stackItems().len);
    }
}

test "exp fast paths and limb squaring match reference across edges and seeded fuzz" {
    const refExp = struct {
        fn run(base: u256, exponent: u256) u256 {
            var res: u256 = 1;
            var b = base;
            var e = exponent;
            while (e != 0) : (e >>= 1) {
                if (e & 1 == 1) res *%= b;
                b *%= b;
            }
            return res;
        }
    }.run;

    const max256 = std.math.maxInt(u256);
    const bases = [_]u256{ 0, 1, 2, 3, 4, 8, 10, 16, 256, 1 << 64, 1 << 128, 1 << 255, max256 - 1, max256 };
    const exps = [_]u256{ 0, 1, 2, 3, 7, 18, 63, 64, 65, 127, 128, 255, 256, 257, 1 << 64, max256 - 1, max256 };
    for (bases) |b| {
        for (exps) |e| {
            const want = refExp(b, e);
            const got = expSpecialFast(b, e) orelse expBySquaring(b, e);
            try testing.expectEqual(want, got);
            try testing.expectEqual(want, expBySquaring(b, e));
        }
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_e490_0001);
    const rng = prng.random();
    for (0..512) |_| {
        const b = rng.int(u256);
        const e = rng.int(u256);
        const want = refExp(b, e);
        const got = expSpecialFast(b, e) orelse expBySquaring(b, e);
        try testing.expectEqual(want, got);
    }
}

test "expand charges the memory cost difference and zeroes new bytes" {
    var frame: root.Frame = undefined;
    frame.init(1000, &.{}, &root.default_helpers);
    defer frame.deinit();
    try testing.expectEqual(ok, expand(&frame.ctx, 0, 0));
    try testing.expectEqual(ok, expand(&frame.ctx, std.math.maxInt(u256), 0));
    try testing.expectEqual(@as(usize, 0), frame.ctx.memory_len);
    try testing.expectEqual(ok, expand(&frame.ctx, 31, 2));
    try testing.expectEqual(@as(usize, 64), frame.ctx.memory_len);
    try testing.expectEqual(@as(i64, 1000 - 6), frame.ctx.gas_remaining);
    try testing.expectEqual(@as(u64, 6), frame.ctx.memory_cost);
    frame.ctx.memory_ptr.?[10] = 0xAA;
    frame.ctx.memory_ptr.?[100] = 0xBB;
    try testing.expectEqual(ok, expand(&frame.ctx, 0, 64));
    try testing.expectEqual(@as(i64, 1000 - 6), frame.ctx.gas_remaining);
    try testing.expectEqual(ok, expand(&frame.ctx, 96, 32));
    try testing.expectEqual(@as(i64, 1000 - 12), frame.ctx.gas_remaining);
    try testing.expectEqual(@as(u8, 0xAA), frame.memory()[10]);
    try testing.expectEqual(@as(u8, 0), frame.memory()[100]);
    try testing.expectEqual(oog, expand(&frame.ctx, 1 << 40, 1));
    try testing.expectEqual(bounds, expand(&frame.ctx, 1 << 200, 1));
    try testing.expectEqual(bounds, expand(&frame.ctx, 0, 1 << 200));
    try testing.expectEqual(@as(usize, 128), frame.ctx.memory_len);
    frame.ctx.memory_limit = 128;
    try testing.expectEqual(bounds, expand(&frame.ctx, 128, 1));
}

test "expand turns a resize hook that did not resize into a fallback" {
    const Lying = struct {
        fn resize(ctx: *JitContext, new_len: usize) callconv(.c) u32 {
            _ = ctx;
            _ = new_len;
            return 0;
        }
    };
    var table = root.default_helpers;
    table.memory_resize = &Lying.resize;
    var frame: root.Frame = undefined;
    frame.init(1000, &.{}, &table);
    defer frame.deinit();
    try frame.push(0);
    try testing.expectEqual(@as(u32, @backingInt(ExitCode.fallback)), mload(&frame.ctx));
    try testing.expectEqual(@as(usize, 0), frame.ctx.memory_len);
}
