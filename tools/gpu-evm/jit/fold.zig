//! Construction of pure values with simplification. The rules target what Solidity emits: pointer
//! arithmetic, overflow checks, address masks, packed storage words and ABI size checks.
const std = @import("std");
const eval = @import("eval.zig");
const ir = @import("ir.zig");
const ranges = @import("range.zig");
const logic = @import("fold_logic.zig");
const Op = @import("op.zig").Op;

const Id = ir.Id;
const no = ir.no;
const Values = ir.Values;
const Range = ranges.Range;
const mask = ranges.mask;
pub const Error = std.mem.Allocator.Error;

/// The value of a pure opcode. Operands are in stack order, unused ones are `no`.
pub fn make(v: *Values, op: Op, a: Id, b: Id, c: Id) Error!Id {
    switch (op) {
        .gt => return make(v, .lt, b, a, no),
        .sgt => return make(v, .slt, b, a, no),
        else => {},
    }
    const ka = known(v, a);
    const kb = known(v, b);
    const kc = known(v, c);
    if ((a == no or ka != null) and (b == no or kb != null) and (c == no or kc != null)) {
        if (eval.apply(op, ka orelse 0, kb orelse 0, kc orelse 0)) |value| return v.int(value);
    }
    return switch (op) {
        .add => add(v, a, b),
        .sub => sub(v, a, b),
        .mul => if (ka != null) mul(v, b, a) else mul(v, a, b),
        .div => div(v, a, b),
        .mod => mod(v, a, b),
        .sdiv, .smod => signed(v, op, a, b),
        .addmod, .mulmod => modular(v, op, a, b, c),
        .exp => exp(v, a, b),
        .signextend => extend(v, a, b),
        else => logic.make(v, op, a, b),
    };
}

fn known(v: *const Values, id: Id) ?u256 {
    return if (id == no) null else v.constant(id);
}

/// A node without further rules. Operands of commutative operations get a fixed order, with a
/// constant in second place.
pub fn plain(v: *Values, op: Op, a: Id, b: Id, c: Id) Error!Id {
    const whole: Range = .{};
    const ra = if (a == no) whole else v.range(a);
    const rb = if (b == no) whole else v.range(b);
    const rc = if (c == no) whole else v.range(c);
    const range = ranges.of(op, ra, rb, rc);
    if (range.single()) |value| return v.int(value);
    const tag: ir.Tag = switch (op) {
        inline else => |name| if (@hasField(ir.Tag, @tagName(name))) @field(ir.Tag, @tagName(name)) else .constant,
        _ => .constant,
    };
    var x = a;
    var y = b;
    switch (op) {
        .add, .mul, .@"and", .@"or", .xor, .eq => {
            const swap = if (v.constant(x) != null) true else if (v.constant(y) != null) false else x > y;
            if (swap) std.mem.swap(Id, &x, &y);
        },
        else => {},
    }
    const id = try v.share(.{ .tag = tag, .block = 0, .a = x, .b = y, .c = c, .range = range }, &.{});
    // The node may be older than the facts that hold here.
    try v.learn(id, range);
    return id;
}

/// A value as base + offset; `base` is `no` for a constant.
pub const Sum = struct { base: Id, offset: u256 };

pub fn split(v: *const Values, id: Id) Sum {
    if (v.constant(id)) |value| return .{ .base = no, .offset = value };
    const n = v.node(id);
    if (n.tag == .add) if (v.constant(n.b)) |value| return .{ .base = n.a, .offset = value };
    return .{ .base = id, .offset = 0 };
}

pub fn plus(v: *Values, id: Id, offset: u256) Error!Id {
    const sum = split(v, id);
    const total = sum.offset +% offset;
    if (sum.base == no) return v.int(total);
    if (total == 0) return sum.base;
    return plain(v, .add, sum.base, try v.int(total), no);
}

fn add(v: *Values, a: Id, b: Id) Error!Id {
    const x = split(v, a);
    const y = split(v, b);
    const offset = x.offset +% y.offset;
    if (x.base == no) return plus(v, y.base, offset);
    if (y.base == no) return plus(v, x.base, offset);
    const nx = v.node(x.base);
    const ny = v.node(y.base);
    if (nx.tag == .sub and nx.b == y.base) return plus(v, nx.a, offset);
    if (ny.tag == .sub and ny.b == x.base) return plus(v, ny.a, offset);
    return plus(v, try plain(v, .add, x.base, y.base, no), offset);
}

fn sub(v: *Values, a: Id, b: Id) Error!Id {
    const x = split(v, a);
    const y = split(v, b);
    const offset = x.offset -% y.offset;
    if (y.base == no) return plus(v, x.base, offset);
    if (x.base == no) return plain(v, .sub, try v.int(offset), y.base, no);
    if (x.base == y.base) return v.int(offset);
    const nx = v.node(x.base);
    if (nx.tag == .add and nx.a == y.base) return plus(v, nx.b, offset);
    if (nx.tag == .add and nx.b == y.base) return plus(v, nx.a, offset);
    return plus(v, try plain(v, .sub, x.base, y.base, no), offset);
}

fn mul(v: *Values, a: Id, b: Id) Error!Id {
    const k = v.constant(b) orelse return plain(v, .mul, a, b, no);
    if (k == 0) return v.int(0);
    if (k == 1) return a;
    if (eval.log2(k)) |n| return logic.make(v, .shl, try v.int(n), a);
    const n = v.node(a);
    if (n.tag == .mul) if (v.constant(n.b)) |inner| return mul(v, n.a, try v.int(inner *% k));
    if (n.tag == .shl) if (v.constant(n.a)) |s| {
        return mul(v, n.b, try v.int(eval.apply(.shl, s, k, 0).?));
    };
    return plain(v, .mul, a, b, no);
}

fn div(v: *Values, a: Id, b: Id) Error!Id {
    const ra = v.range(a);
    const rb = v.range(b);
    if (ra.max < rb.min) return v.int(0);
    if (v.constant(b)) |k| {
        if (k == 0) return v.int(0);
        if (eval.log2(k)) |n| return logic.make(v, .shr, try v.int(n), a);
    }
    if (rb.min > 0) {
        if (a == b) return v.int(1);
        const n = v.node(a);
        if (n.tag == .mul and exact(v, n.a, n.b)) {
            if (n.a == b) return n.b;
            if (n.b == b) return n.a;
        }
    }
    return plain(v, .div, a, b, no);
}

/// True when the product cannot overflow.
fn exact(v: *const Values, a: Id, b: Id) bool {
    return @mulWithOverflow(v.range(a).max, v.range(b).max)[1] == 0;
}

fn mod(v: *Values, a: Id, b: Id) Error!Id {
    if (v.range(a).max < v.range(b).min) return a;
    if (v.constant(b)) |k| {
        if (k == 0) return v.int(0);
        if (eval.log2(k) != null) return logic.make(v, .@"and", a, try v.int(k - 1));
    }
    return plain(v, .mod, a, b, no);
}

fn signed(v: *Values, op: Op, a: Id, b: Id) Error!Id {
    if (v.range(a).positive() and v.range(b).positive()) return if (op == .sdiv) div(v, a, b) else mod(v, a, b);
    if (v.constant(b)) |k| {
        if (k == 0) return v.int(0);
        if (k == 1) return if (op == .sdiv) a else v.int(0);
    }
    return plain(v, op, a, b, no);
}

fn modular(v: *Values, op: Op, a: Id, b: Id, n: Id) Error!Id {
    if (v.range(n).max <= 1) return v.int(0);
    const ra = v.range(a);
    const rb = v.range(b);
    if (op == .addmod and @addWithOverflow(ra.max, rb.max)[1] == 0) return make(v, .mod, try make(v, .add, a, b, no), n, no);
    if (op == .mulmod and exact(v, a, b)) return make(v, .mod, try make(v, .mul, a, b, no), n, no);
    const first = if (v.constant(a) != null or a > b) b else a;
    return plain(v, op, first, if (first == a) b else a, n);
}

fn exp(v: *Values, a: Id, b: Id) Error!Id {
    if (v.constant(b)) |k| {
        if (k == 0) return v.int(1);
        if (k == 1) return a;
        if (k == 2) return make(v, .mul, a, a, no);
    }
    if (v.constant(a)) |k| if (eval.log2(k)) |n| if (n > 0) {
        // (2^n)^b = 1 << n * b. The product stays exact, so large exponents give zero.
        if (v.range(b).bits() <= 240) {
            return make(v, .shl, try make(v, .mul, b, try v.int(n), no), try v.int(1), no);
        }
    };
    return plain(v, .exp, a, b, no);
}

fn extend(v: *Values, a: Id, b: Id) Error!Id {
    const k = v.constant(a) orelse return plain(v, .signextend, a, b, no);
    if (k > 30) return b;
    const width = 8 * (@as(u16, @intCast(k)) + 1);
    if (v.range(b).bits() < width) return b;
    const n = v.node(b);
    if (n.tag == .@"and") if (v.constant(n.b)) |m| {
        if (m & mask(width) == mask(width)) return extend(v, a, n.a);
    };
    return plain(v, .signextend, a, b, no);
}

/// 1 when a + b does not fit in 256 bits.
pub fn carry(v: *Values, a: Id, b: Id) Error!Id {
    if (@addWithOverflow(v.range(a).max, v.range(b).max)[1] == 0) return v.int(0);
    if (v.constant(a) != null) return carryConst(v, b, v.constant(a).?);
    if (v.constant(b)) |k| return carryConst(v, a, k);
    return v.share(.{ .tag = .carry, .block = 0, .a = @min(a, b), .b = @max(a, b), .range = .{ .max = 1 } }, &.{});
}

fn carryConst(v: *Values, a: Id, k: u256) Error!Id {
    if (k == 0) return v.int(0);
    return make(v, .iszero, try make(v, .lt, a, try v.int(0 -% k), no), no, no);
}

/// 1 when a * b fits in 256 bits.
pub fn fits(v: *Values, a: Id, b: Id) Error!Id {
    if (exact(v, a, b)) return v.int(1);
    if (v.constant(a)) |k| return fitsConst(v, b, k);
    if (v.constant(b)) |k| return fitsConst(v, a, k);
    return v.share(.{ .tag = .fits, .block = 0, .a = @min(a, b), .b = @max(a, b), .range = .{ .max = 1 } }, &.{});
}

fn fitsConst(v: *Values, a: Id, k: u256) Error!Id {
    if (k <= 1) return v.int(1);
    return make(v, .iszero, try make(v, .lt, try v.int(ranges.max256 / k), a, no), no, no);
}

const testing = std.testing;

/// Computes nodes on concrete leaves.
const Machine = struct {
    v: *const Values,
    leaves: *const std.AutoHashMapUnmanaged(Id, u256),

    fn run(self: Machine, id: Id) u256 {
        if (id == no) return 0;
        if (self.leaves.get(id)) |value| return value;
        const n = self.v.node(id);
        if (n.tag == .constant) return self.v.consts.items[n.imm];
        const a = self.run(n.a);
        const b = self.run(n.b);
        const c = self.run(n.c);
        const result = switch (n.tag) {
            .carry => @addWithOverflow(a, b)[1],
            .fits => @intFromBool(@mulWithOverflow(a, b)[1] == 0),
            .back => @intFromBool((if (a == 0) 0 else (a *% b) / a) == b),
            else => eval.apply(std.meta.stringToEnum(Op, @tagName(n.tag)).?, a, b, c).?,
        };
        if (result < n.range.min or result > n.range.max) @panic("range");
        return result;
    }
};

fn sample(random: std.Random) u256 {
    const special = [_]u256{ 0, 1, 2, 31, 32, 255, 256, mask(160), mask(64), ranges.max256, 1 << 255, 1 << 224 };
    return switch (random.uintLessThan(u8, 4)) {
        0 => special[random.uintLessThan(usize, special.len)],
        1 => random.int(u256) & mask(random.uintLessThan(u16, 257)),
        2 => random.uintLessThan(u256, 300),
        else => ~(random.int(u256) & mask(random.uintLessThan(u16, 257))),
    };
}

test "simplified expressions keep their value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const ops = [_]Op{
        .add, .add, .sub, .sub, .mul,  .mul, .div,    .sdiv,   .mod,    .smod,   .addmod, .mulmod, .exp, .signextend, .lt,
        .lt,  .gt,  .slt, .sgt, .eq,   .eq,  .iszero, .iszero, .@"and", .@"and", .@"or",  .@"or",  .xor, .not,        .shl,
        .shl, .shr, .shr, .sar, .byte, .clz,
    };
    for (0..60_000) |seed| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const order = try @import("order.zig").analyze(arena, &.{ &.{1}, &.{} }, 0);
        var body: std.ArrayList(Id) = .empty;
        var facts: std.ArrayList(ir.Fact) = .empty;
        var v: Values = .{
            .arena = arena,
            .order = &order,
            .body = &body,
            .effects = &body,
            .block = 1,
            .facts = &facts,
        };
        var leaves: std.AutoHashMapUnmanaged(Id, u256) = .empty;
        var ids: std.ArrayList(Id) = .empty;
        var values: std.ArrayList(u256) = .empty;
        for (0..3) |i| {
            const id = try v.append(.{ .tag = .param, .block = 0, .imm = @intCast(i) }, &.{});
            const value = sample(random);
            try leaves.put(arena, id, value);
            if (random.boolean()) {
                const near = Range.one(value).join(.one(value ^ (random.int(u256) & mask(random.uintLessThan(u16, 257)))));
                try v.learn(id, near);
            }
            try ids.append(arena, id);
            try values.append(arena, value);
        }
        for (0..2) |_| {
            const value = sample(random);
            try ids.append(arena, try v.int(value));
            try values.append(arena, value);
        }
        const machine: Machine = .{ .v = &v, .leaves = &leaves };
        for (0..12) |_| {
            const op = ops[random.uintLessThan(usize, ops.len)];
            const in = @import("op.zig").info(.osaka, @backingInt(op)).?.in;
            var arg: [3]Id = @splat(no);
            var value: [3]u256 = @splat(0);
            for (0..in) |i| {
                const recent = random.boolean() and ids.items.len > 6;
                const at = if (recent) ids.items.len - 1 - random.uintLessThan(usize, 4) else random.uintLessThan(usize, ids.items.len);
                arg[i] = ids.items[at];
                value[i] = values.items[at];
            }
            const id = try make(&v, op, arg[0], arg[1], arg[2]);
            const want = eval.apply(op, value[0], value[1], value[2]).?;
            const got = machine.run(id);
            if (got != want) {
                std.debug.print("seed {d} {t} {any} -> {x}, want {x}\n", .{ seed, op, value, got, want });
                return error.TestUnexpectedResult;
            }
            try ids.append(arena, id);
            try values.append(arena, want);
        }
    }
}
