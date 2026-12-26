//! Simplification of comparisons, masks and shifts.
const std = @import("std");
const eval = @import("eval.zig");
const ir = @import("ir.zig");
const ranges = @import("range.zig");
const fold = @import("fold.zig");
const Op = @import("op.zig").Op;

const Id = ir.Id;
const no = ir.no;
const Values = ir.Values;
const mask = ranges.mask;
const max256 = ranges.max256;
const Error = fold.Error;

/// The value of a comparison, a bitwise operation or a shift that is not constant.
pub fn make(v: *Values, op: Op, a: Id, b: Id) Error!Id {
    return switch (op) {
        .lt => lt(v, a, b),
        .slt => slt(v, a, b),
        .eq => if (v.constant(a) != null) eq(v, b, a) else eq(v, a, b),
        .iszero => iszero(v, a),
        .@"and" => if (v.constant(a) != null) both(v, b, a) else both(v, a, b),
        .@"or" => if (v.constant(a) != null) either(v, b, a) else either(v, a, b),
        .xor => if (v.constant(a) != null) xor(v, b, a) else xor(v, a, b),
        .not => not(v, a),
        .shl => shl(v, a, b),
        .shr => shr(v, a, b),
        .sar => if (v.range(b).positive()) fold.make(v, .shr, a, b, no) else fold.plain(v, .sar, a, b, no),
        .byte => byte(v, a, b),
        else => fold.plain(v, op, a, b, no),
    };
}

fn flag(v: *Values, value: bool) Error!Id {
    return v.int(@intFromBool(value));
}

fn lt(v: *Values, a: Id, b: Id) Error!Id {
    const ra = v.range(a);
    const rb = v.range(b);
    if (ra.max < rb.min) return v.int(1);
    if (a == b or ra.min >= rb.max) return v.int(0);
    if (rb.max == 1) return iszeroAnd(v, a, b);
    if (ra.max == 0) return fold.make(v, .iszero, try fold.make(v, .iszero, b, no, no), no, no);
    // x + y < x: the addition overflowed.
    const x = fold.split(v, a);
    const y = fold.split(v, b);
    if (x.base != no and x.base == y.base and y.offset == 0) return fold.carry(v, b, try v.int(x.offset));
    const na = v.node(a);
    if (na.tag == .add and na.a == b) return fold.carry(v, na.a, na.b);
    if (na.tag == .add and na.b == b) return fold.carry(v, na.a, na.b);
    // x < x - y: the subtraction wrapped.
    const nb = v.node(b);
    if (nb.tag == .sub and nb.a == a) return fold.make(v, .lt, a, nb.b, no);
    if (x.base != no and x.base == y.base and x.offset == 0) {
        return fold.make(v, .iszero, try fold.carry(v, a, try v.int(y.offset)), no, no);
    }
    return fold.plain(v, .lt, a, b, no);
}

/// a < b for b in 0 .. 1.
fn iszeroAnd(v: *Values, a: Id, b: Id) Error!Id {
    const zero = try fold.make(v, .iszero, a, no, no);
    return fold.make(v, .@"and", zero, b, no);
}

/// The distance below 2^256 when `value` is a small negative number.
fn negative(value: u256) ?u256 {
    const n = 0 -% value;
    return if (n != 0 and n <= mask(64)) n else null;
}

fn slt(v: *Values, a: Id, b: Id) Error!Id {
    if (a == b) return v.int(0);
    const ra = v.range(a);
    const rb = v.range(b);
    if (ra.positive() and rb.positive()) return fold.make(v, .lt, a, b, no);
    // x - c < y for small numbers: x < y + c. Solidity checks calldata sizes this way.
    const x = fold.split(v, a);
    if (x.base != no and v.range(x.base).max <= mask(64) and rb.max <= mask(64)) {
        if (negative(x.offset)) |c| return fold.make(v, .lt, x.base, try fold.plus(v, b, c), no);
    }
    const y = fold.split(v, b);
    if (y.base != no and v.range(y.base).max <= mask(64) and ra.max <= mask(64)) {
        if (negative(y.offset)) |c| return fold.make(v, .lt, try fold.plus(v, a, c), y.base, no);
    }
    return fold.plain(v, .slt, a, b, no);
}

fn eq(v: *Values, a: Id, b: Id) Error!Id {
    if (a == b) return v.int(1);
    const ra = v.range(a);
    const rb = v.range(b);
    if (ra.max < rb.min or rb.max < ra.min) return v.int(0);
    if (v.constant(b)) |k| {
        if (k == 0) return iszero(v, a);
        if (k == 1 and ra.max == 1) return a;
        const x = fold.split(v, a);
        if (x.base != no and x.offset != 0) return fold.make(v, .eq, x.base, try v.int(k -% x.offset), no);
        const n = v.node(a);
        if (n.tag == .xor) if (v.constant(n.b)) |m| return fold.make(v, .eq, n.a, try v.int(k ^ m), no);
    }
    if (try productCheck(v, a, b)) |id| return id;
    if (try productCheck(v, b, a)) |id| return id;
    return fold.plain(v, .eq, a, b, no);
}

/// x * y / x == y tests whether the product overflowed.
fn productCheck(v: *Values, quotient: Id, y: Id) Error!?Id {
    const q = v.node(quotient);
    if (q.tag != .div) return null;
    const p = v.node(q.a);
    if (p.tag != .mul) return null;
    if (!(p.a == q.b and p.b == y) and !(p.b == q.b and p.a == y)) return null;
    if (v.range(q.b).min > 0) return try fold.fits(v, q.b, y);
    return try v.share(.{ .tag = .back, .block = 0, .a = q.b, .b = y, .range = .{ .max = 1 } }, &.{});
}

fn iszero(v: *Values, a: Id) Error!Id {
    const ra = v.range(a);
    if (ra.min > 0) return v.int(0);
    if (ra.max == 0) return v.int(1);
    const n = v.node(a);
    switch (n.tag) {
        .iszero => if (v.range(n.a).max <= 1) return n.a,
        .sub, .xor => return fold.make(v, .eq, n.a, n.b, no),
        .shl => if (v.constant(n.a)) |s| {
            if (v.range(n.b).bits() + s <= 256) return fold.make(v, .iszero, n.b, no, no);
        },
        .add => if (v.constant(n.b)) |k| return fold.make(v, .eq, n.a, try v.int(0 -% k), no),
        .not => return fold.make(v, .eq, n.a, try v.int(max256), no),
        else => {},
    }
    return fold.plain(v, .iszero, a, no, no);
}

/// True when id & m = 0 for every value of id.
fn clear(v: *const Values, id: Id, m: u256, depth: u8) bool {
    if (m & mask(v.range(id).bits()) == 0) return true;
    if (v.constant(id)) |k| return k & m == 0;
    if (depth == 0) return false;
    const n = v.node(id);
    switch (n.tag) {
        .@"and" => {
            const k = v.constant(n.b) orelse return clear(v, n.a, m, depth - 1) or clear(v, n.b, m, depth - 1);
            return clear(v, n.a, m & k, depth - 1);
        },
        .@"or", .xor => return clear(v, n.a, m, depth - 1) and clear(v, n.b, m, depth - 1),
        .shl => {
            const s = v.constant(n.a) orelse return false;
            return s > 255 or clear(v, n.b, m >> @intCast(s), depth - 1);
        },
        .shr => {
            const s = v.constant(n.a) orelse return false;
            return s > 255 or clear(v, n.b, m << @intCast(s), depth - 1);
        },
        else => return false,
    }
}

fn both(v: *Values, a: Id, b: Id) Error!Id {
    if (a == b) return a;
    const m = v.constant(b) orelse {
        if (v.range(a).max <= 1 and v.range(b).min == 1 and v.range(b).max == 1) return a;
        return fold.plain(v, .@"and", a, b, no);
    };
    if (~m & mask(v.range(a).bits()) == 0) return a;
    if (clear(v, a, m, 4)) return v.int(0);
    const n = v.node(a);
    if (n.tag == .@"and") if (v.constant(n.b)) |k| return fold.make(v, .@"and", n.a, try v.int(k & m), no);
    if (n.tag == .@"or") {
        if (clear(v, n.a, m, 4)) return fold.make(v, .@"and", n.b, b, no);
        if (clear(v, n.b, m, 4)) return fold.make(v, .@"and", n.a, b, no);
    }
    return fold.plain(v, .@"and", a, b, no);
}

fn either(v: *Values, a: Id, b: Id) Error!Id {
    if (a == b) return a;
    if (v.constant(b)) |k| {
        if (k == 0) return a;
        if (k & mask(v.range(a).bits()) == mask(v.range(a).bits())) return b;
        const n = v.node(a);
        if (n.tag == .@"or") if (v.constant(n.b)) |m| return fold.make(v, .@"or", n.a, try v.int(k | m), no);
    }
    if (try checkedProduct(v, a, b)) |id| return id;
    if (try checkedProduct(v, b, a)) |id| return id;
    return fold.plain(v, .@"or", a, b, no);
}

/// x == 0 or x * y / x == y: the product fits.
fn checkedProduct(v: *Values, a: Id, b: Id) Error!?Id {
    const zero = v.node(a);
    const check = v.node(b);
    if (zero.tag != .iszero or check.tag != .back or check.a != zero.a) return null;
    return try fold.fits(v, check.a, check.b);
}

fn xor(v: *Values, a: Id, b: Id) Error!Id {
    if (a == b) return v.int(0);
    if (v.constant(b)) |k| {
        if (k == 0) return a;
        if (k == max256) return fold.make(v, .not, a, no, no);
        if (k == 1 and v.range(a).max <= 1) return fold.make(v, .iszero, a, no, no);
        const n = v.node(a);
        if (n.tag == .xor) if (v.constant(n.b)) |m| return fold.make(v, .xor, n.a, try v.int(k ^ m), no);
    }
    return fold.plain(v, .xor, a, b, no);
}

fn not(v: *Values, a: Id) Error!Id {
    const n = v.node(a);
    return if (n.tag == .not) n.a else fold.plain(v, .not, a, no, no);
}

fn shl(v: *Values, a: Id, b: Id) Error!Id {
    if (v.range(b).max == 0 or v.range(a).min > 255) return v.int(0);
    const s: u8 = @intCast(v.constant(a) orelse return fold.plain(v, .shl, a, b, no));
    if (s == 0) return b;
    const n = v.node(b);
    if (n.tag == .shl) if (v.constant(n.a)) |t| return fold.make(v, .shl, try v.int(t + s), n.b, no);
    if (n.tag == .shr) if (v.constant(n.a)) |t| if (t == s) {
        return fold.make(v, .@"and", n.b, try v.int(max256 << s), no);
    };
    if (n.tag == .@"and") if (v.constant(n.b)) |m| if (~m << s == 0) return fold.make(v, .shl, a, n.a, no);
    return fold.plain(v, .shl, a, b, no);
}

fn shr(v: *Values, a: Id, b: Id) Error!Id {
    if (v.range(a).min > 255) return v.int(0);
    const s: u8 = @intCast(v.constant(a) orelse return fold.plain(v, .shr, a, b, no));
    if (s == 0) return b;
    if (v.range(b).max >> s == 0) return v.int(0);
    const n = v.node(b);
    switch (n.tag) {
        .shr => if (v.constant(n.a)) |t| return fold.make(v, .shr, try v.int(t + s), n.b, no),
        .shl => if (v.constant(n.a)) |t| {
            const low = try fold.make(v, .@"and", n.b, try v.int(max256 >> @intCast(t)), no);
            if (t >= s) return fold.make(v, .shl, try v.int(t - s), low, no);
            return fold.make(v, .shr, try v.int(s - t), low, no);
        },
        .@"and" => if (v.constant(n.b)) |m| if (~m >> s == 0) return fold.make(v, .shr, a, n.a, no),
        .@"or" => {
            if (v.range(n.a).max >> s == 0) return fold.make(v, .shr, a, n.b, no);
            if (v.range(n.b).max >> s == 0) return fold.make(v, .shr, a, n.a, no);
        },
        else => {},
    }
    return fold.plain(v, .shr, a, b, no);
}

fn byte(v: *Values, a: Id, b: Id) Error!Id {
    if (v.range(a).min > 31) return v.int(0);
    const k = v.constant(a) orelse return fold.plain(v, .byte, a, b, no);
    const word = try fold.make(v, .shr, try v.int(8 * (31 - k)), b, no);
    return fold.make(v, .@"and", word, try v.int(255), no);
}
