//! AArch64 lowering of straight-line 256-bit arithmetic on register limbs.
//!
//! Every function here takes its operands as `Limbs` the caller owns, emits
//! code, and returns result limbs the caller owns. A limb that is statically
//! zero is `zr`: it costs no register and no instruction, so the same code
//! lowers a 64-bit value in one or two instructions and a full word in a
//! four-limb chain. Result limbs may share a register with an operand limb
//! (retained) when the operation leaves that limb unchanged, and ADD, SUB
//! and the bitwise operations write a result limb over an operand limb that
//! nothing else references (`VStack.allocOver`).
//!
//! Constants fold in `fold`; `codegen.zig` picks between folding, these
//! lowerings and a runtime helper.

const std = @import("std");
const root = @import("root.zig");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const vstack = @import("vstack.zig");

const Kind = analysis.Kind;
const VStack = vstack.VStack;
const Limbs = vstack.Limbs;
const Reg = vstack.Reg;
const zr = vstack.zr;
const T = vstack.T;

pub const R = vstack.R;
pub const Error = vstack.Error || error{UnsupportedOpcode};

pub fn ctxOffset(comptime name: []const u8) u32 {
    return @offsetOf(root.JitContext, name);
}

/// a + b.
pub fn add(vs: *VStack, a: Limbs, b: Limbs) Error!Limbs {
    return addWith(vs, a, b, 0);
}

/// Largest constant `addSmall` and `subSmall` take: one 12-bit immediate.
pub const max_small = 4095;

/// a + small, with the constant as an immediate. `a[0]` is a register.
pub fn addSmall(vs: *VStack, a: Limbs, small: u32) Error!Limbs {
    return addWith(vs, a, vstack.zero_limbs, small);
}

/// a - small, with the constant as an immediate. `a[0]` is a register.
pub fn subSmall(vs: *VStack, a: Limbs, small: u32) Error!Limbs {
    return subWith(vs, a, vstack.zero_limbs, small);
}

/// a + b + small. A nonzero `small` needs `a[0]` in a register and `b` zero.
fn addWith(vs: *VStack, a: Limbs, b: Limbs, small: u32) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    var carry = false;
    for (0..4) |k| {
        const x = a[k];
        const y = b[k];
        if (k == 0 and small != 0) {
            out[0] = try vs.allocOver(x, zr);
            try vs.e.addsImm(out[0], x, small);
            carry = true;
            continue;
        }
        if (!carry) {
            if (x == zr or y == zr) {
                // Adding zero without a carry in: the limb passes through.
                out[k] = vs.retain(if (x == zr) y else x);
                continue;
            }
            out[k] = try vs.allocOver(x, y);
            try vs.e.adds(out[k], x, y);
            carry = true;
            continue;
        }
        out[k] = try vs.allocOver(x, y);
        if (x == zr and y == zr) {
            // 0 + 0 + carry cannot carry out.
            try vs.e.adc(out[k], zr, zr);
            carry = false;
            continue;
        }
        try vs.e.adcs(out[k], x, y);
    }
    return out;
}

/// a - b.
pub fn sub(vs: *VStack, a: Limbs, b: Limbs) Error!Limbs {
    return subWith(vs, a, b, 0);
}

/// a - b - small. A nonzero `small` needs `a[0]` in a register and `b` zero.
fn subWith(vs: *VStack, a: Limbs, b: Limbs, small: u32) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    var borrow = false;
    // Register holding 0 - 0 - borrow; every following 0 - 0 limb equals it.
    var fill: Reg = zr;
    for (0..4) |k| {
        const x = a[k];
        const y = b[k];
        if (k == 0 and small != 0) {
            out[0] = try vs.allocOver(x, zr);
            try vs.e.subsImm(out[0], x, small);
            borrow = true;
            continue;
        }
        if (!borrow) {
            if (y == zr) {
                out[k] = vs.retain(x);
                continue;
            }
            out[k] = try vs.allocOver(x, y);
            try vs.e.subs(out[k], x, y);
            borrow = true;
            continue;
        }
        if (x == zr and y == zr) {
            if (fill == zr) {
                fill = try vs.alloc();
                try vs.e.sbcs(fill, zr, zr);
                out[k] = fill;
                continue;
            }
            out[k] = vs.retain(fill);
            continue;
        }
        fill = zr;
        out[k] = try vs.allocOver(x, y);
        try vs.e.sbcs(out[k], x, y);
    }
    return out;
}

/// Low 256 bits of a * b into pre-allocated `out` (all 4 limbs non-zr, distinct from `a` and `b`).
pub fn mulInto(vs: *VStack, out: Limbs, a: Limbs, b: Limbs) Error!void {
    const e = vs.e;
    var initialized = [4]bool{ false, false, false, false };
    for (0..4) |column| {
        for (0..2) |high| {
            if (high == 1 and column == 0) continue;
            const sum = column - high;
            for (0..sum + 1) |i| {
                const x = a[i];
                const y = b[sum - i];
                if (x == zr or y == zr) continue;
                if (!initialized[column]) {
                    initialized[column] = true;
                    if (high == 1) try e.umulh(out[column], x, y) else try e.mul(out[column], x, y);
                    continue;
                }
                if (column == 3) {
                    if (high == 0) {
                        try e.madd(out[3], x, y, out[3]);
                        continue;
                    }
                    try e.umulh(T.a, x, y);
                    try e.add(out[3], out[3], T.a);
                    continue;
                }
                if (high == 1) try e.umulh(T.a, x, y) else try e.mul(T.a, x, y);
                try e.adds(out[column], out[column], T.a);
                if (!initialized[column + 1]) {
                    initialized[column + 1] = true;
                    try e.adc(out[column + 1], zr, zr);
                    continue;
                }
                try e.adc(out[column + 1], out[column + 1], zr);
            }
        }
    }
    for (0..4) |column| {
        if (!initialized[column]) try e.movz(out[column], 0, 0);
    }
}

/// Low 256 bits of 1-limb `s` times 4-limb `b` into pre-allocated `out`.
pub fn mul1x4Into(vs: *VStack, out: Limbs, s: Reg, b: Limbs) Error!void {
    const e = vs.e;
    try e.mul(out[0], s, b[0]);
    try e.umulh(T.a, s, b[0]);
    try e.mul(T.b, s, b[1]);
    try e.adds(out[1], T.b, T.a);
    try e.umulh(T.a, s, b[1]);
    try e.mul(T.b, s, b[2]);
    try e.adcs(out[2], T.b, T.a);
    try e.umulh(T.a, s, b[2]);
    try e.mul(T.b, s, b[3]);
    try e.adc(out[3], T.b, T.a);
}

/// Exact 128x128 -> 256-bit product of `a[0..2]` and `b[0..2]` into pre-allocated
/// `out` (disjoint from `a` and `b`) in 15 instructions (4 mul, 4 umulh, 7 add/adc).
pub fn mul2x2Into(vs: *VStack, out: Limbs, a: Limbs, b: Limbs) Error!void {
    const e = vs.e;
    try e.mul(out[0], a[0], b[0]);
    try e.umulh(out[1], a[0], b[0]);
    try e.mul(T.a, a[0], b[1]);
    try e.umulh(T.b, a[0], b[1]);
    try e.adds(out[1], out[1], T.a);
    try e.adc(out[2], T.b, zr);
    try e.mul(T.a, a[1], b[0]);
    try e.umulh(T.b, a[1], b[0]);
    try e.adds(out[1], out[1], T.a);
    try e.adcs(out[2], out[2], T.b);
    try e.adc(out[3], zr, zr);
    try e.mul(T.a, a[1], b[1]);
    try e.umulh(T.b, a[1], b[1]);
    try e.adds(out[2], out[2], T.a);
    try e.adc(out[3], out[3], T.b);
}

/// Low 256 bits of a * b. Products with a zero limb are skipped, so two
/// 64-bit operands cost one `mul` and one `umulh`.
pub fn mul(vs: *VStack, a: Limbs, b: Limbs) Error!Limbs {
    // Dedicated 1x4 linear carry chain (10 instructions) when one operand fits 64 bits
    // and the other uses all 4 limbs (common for constant u64 scaling in fixed-point math).
    if (a[0] != zr and a[1] == zr and a[2] == zr and a[3] == zr and
        b[0] != zr and b[1] != zr and b[2] != zr and b[3] != zr)
    {
        const out = try vs.alloc4();
        try mul1x4Into(vs, out, a[0], b);
        return out;
    }
    if (b[0] != zr and b[1] == zr and b[2] == zr and b[3] == zr and
        a[0] != zr and a[1] != zr and a[2] != zr and a[3] != zr)
    {
        const out = try vs.alloc4();
        try mul1x4Into(vs, out, b[0], a);
        return out;
    }
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    const e = vs.e;
    for (0..4) |column| {
        // Terms of this column: the low halves of a[i] * b[column - i] and
        // the high halves of the previous column's products.
        for (0..2) |high| {
            if (high == 1 and column == 0) continue;
            const sum = column - high;
            for (0..sum + 1) |i| {
                const x = a[i];
                const y = b[sum - i];
                if (x == zr or y == zr) continue;
                if (out[column] == zr) {
                    out[column] = try vs.alloc();
                    if (high == 1) try e.umulh(out[column], x, y) else try e.mul(out[column], x, y);
                    continue;
                }
                if (column == 3) {
                    // The top column wraps: no carry is kept.
                    if (high == 0) {
                        try e.madd(out[3], x, y, out[3]);
                        continue;
                    }
                    try e.umulh(T.a, x, y);
                    try e.add(out[3], out[3], T.a);
                    continue;
                }
                if (high == 1) try e.umulh(T.a, x, y) else try e.mul(T.a, x, y);
                try e.adds(out[column], out[column], T.a);
                // Count the carry in the next column's accumulator.
                if (out[column + 1] == zr) {
                    out[column + 1] = try vs.alloc();
                    try e.adc(out[column + 1], zr, zr);
                    continue;
                }
                try e.adc(out[column + 1], out[column + 1], zr);
            }
        }
    }
    return out;
}

/// a AND b, a OR b or a XOR b.
pub fn logic(vs: *VStack, kind: Kind, a: Limbs, b: Limbs) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    for (0..4) |k| {
        const x = a[k];
        const y = b[k];
        switch (kind) {
            .and_ => {
                if (x == zr or y == zr) continue;
                if (x == y) {
                    out[k] = vs.retain(x);
                    continue;
                }
                out[k] = try vs.allocOver(x, y);
                try vs.e.andReg(out[k], x, y);
            },
            .or_, .xor => {
                if (x == zr or y == zr) {
                    out[k] = vs.retain(if (x == zr) y else x);
                    continue;
                }
                if (x == y) {
                    if (kind == .or_) out[k] = vs.retain(x);
                    continue;
                }
                out[k] = try vs.allocOver(x, y);
                if (kind == .or_) try vs.e.orr(out[k], x, y) else try vs.e.eor(out[k], x, y);
            },
            else => return error.UnsupportedOpcode,
        }
    }
    return out;
}

/// a AND constant. Limbs the mask keeps whole or clears cost nothing, and
/// low-bit masks `(1 << w) - 1` (`1 <= w <= 63`, e.g. `address` 2^160 - 1,
/// `uint8..uint224`) lower to one `ubfx` instruction with zero constant materialization.
pub fn andConst(vs: *VStack, a: Limbs, mask: u256) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    for (0..4) |k| {
        const bits = vstack.limbOf(mask, k);
        if (bits == 0 or a[k] == zr) continue;
        if (bits == std.math.maxInt(u64)) {
            out[k] = vs.retain(a[k]);
            continue;
        }
        out[k] = try vs.allocOver(a[k], zr);
        if ((bits & (bits + 1)) == 0) {
            try vs.e.ubfx(out[k], a[k], 0, @intCast(@ctz(~bits)));
            continue;
        }
        try vs.e.movImm64(T.a, bits);
        try vs.e.andReg(out[k], a[k], T.a);
    }
    return out;
}

/// NOT a.
pub fn not(vs: *VStack, a: Limbs) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    for (0..4) |k| {
        out[k] = try vs.allocOver(a[k], zr);
        try vs.e.orn(out[k], zr, a[k]);
    }
    return out;
}

/// Sets the Z flag when `a` is zero. Clobbers `T.a`.
pub fn testZero(vs: *VStack, a: Limbs) Error!void {
    const e = vs.e;
    var acc: Reg = zr;
    for (a) |reg| {
        if (reg == zr) continue;
        if (acc == zr) {
            acc = reg;
            continue;
        }
        try e.orr(T.a, acc, reg);
        acc = T.a;
    }
    // CMP with the zero register as the second operand: `acc` may be `zr`.
    try e.cmp(acc, zr);
}

/// Emits the flags of a comparison and returns the condition under which it
/// is true. `kind` is one of lt, gt, slt, sgt, eq with `a` the top operand.
pub fn compare(vs: *VStack, kind: Kind, a: Limbs, b: Limbs) Error!a64.Cond {
    return switch (kind) {
        .lt => less(vs, a, b, false),
        .gt => less(vs, b, a, false),
        .slt => less(vs, a, b, true),
        .sgt => less(vs, b, a, true),
        .eq => equal(vs, a, b),
        else => error.UnsupportedOpcode,
    };
}

/// Flags of x - y. Limbs above the highest one either operand has are equal
/// zeros and keep the borrow, so an unsigned chain stops there.
fn less(vs: *VStack, x: Limbs, y: Limbs, signed: bool) Error!a64.Cond {
    // With both top limbs zero the operands are non-negative.
    const full = signed and (x[3] != zr or y[3] != zr);
    var last: usize = 0;
    for (0..4) |k| {
        if (x[k] != zr or y[k] != zr) last = k;
    }
    if (full) last = 3;
    try vs.e.cmp(x[0], y[0]);
    for (1..last + 1) |k| try vs.e.sbcs(zr, x[k], y[k]);
    return if (full) .lt else .lo;
}

fn equal(vs: *VStack, x: Limbs, y: Limbs) Error!a64.Cond {
    var started = false;
    for (0..4) |k| {
        if (x[k] == y[k]) continue;
        if (!started) {
            try vs.e.cmp(x[k], y[k]);
            started = true;
            continue;
        }
        try vs.e.ccmp(x[k], y[k], 0, .eq);
    }
    if (!started) try vs.e.cmp(zr, zr);
    return .eq;
}

/// The boolean of `cond` as a 64-bit value.
pub fn boolean(vs: *VStack, cond: a64.Cond) Error!Limbs {
    const reg = try vs.alloc();
    try vs.e.cset(reg, cond);
    return .{ reg, zr, zr, zr };
}

/// a >> shift for a constant shift below 256.
pub fn shrConst(vs: *VStack, a: Limbs, shift: u8) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    const words: usize = shift / 64;
    const bits: u6 = @intCast(shift % 64);
    for (0..4) |k| {
        const low: Reg = if (k + words < 4) a[k + words] else zr;
        const high: Reg = if (k + words + 1 < 4) a[k + words + 1] else zr;
        if (bits == 0) {
            out[k] = vs.retain(low);
            continue;
        }
        if (low == zr and high == zr) continue;
        out[k] = try vs.alloc();
        if (high == zr) {
            try vs.e.lsrImm(out[k], low, bits);
        } else if (low == zr) {
            try vs.e.lslImm(out[k], high, @intCast(64 - @as(u7, bits)));
        } else {
            try vs.e.extr(out[k], high, low, bits);
        }
    }
    return out;
}

/// a << shift for a constant shift below 256.
pub fn shlConst(vs: *VStack, a: Limbs, shift: u8) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    const words: usize = shift / 64;
    const bits: u6 = @intCast(shift % 64);
    for (0..4) |k| {
        const high: Reg = if (k >= words) a[k - words] else zr;
        const low: Reg = if (k >= words + 1) a[k - words - 1] else zr;
        if (bits == 0) {
            out[k] = vs.retain(high);
            continue;
        }
        if (low == zr and high == zr) continue;
        out[k] = try vs.alloc();
        if (low == zr) {
            try vs.e.lslImm(out[k], high, bits);
        } else if (high == zr) {
            try vs.e.lsrImm(out[k], low, @intCast(64 - @as(u7, bits)));
        } else {
            try vs.e.extr(out[k], high, low, @intCast(64 - @as(u7, bits)));
        }
    }
    return out;
}

/// Arithmetic right shift `a >> shift` (sign-extending) for a constant shift.
pub fn sarConst(vs: *VStack, a: Limbs, shift: u256) Error!Limbs {
    if (a[3] == zr) {
        if (shift >= 256) return vstack.zero_limbs;
        return shrConst(vs, a, @intCast(shift));
    }
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    if (shift >= 256) {
        const sign_reg = try vs.alloc();
        try vs.e.asrImm(sign_reg, a[3], 63);
        _ = vs.retain(sign_reg);
        _ = vs.retain(sign_reg);
        _ = vs.retain(sign_reg);
        return .{ sign_reg, sign_reg, sign_reg, sign_reg };
    }
    const sh: u8 = @intCast(shift);
    if (sh == 0) {
        for (0..4) |k| out[k] = vs.retain(a[k]);
        return out;
    }
    const words: usize = sh / 64;
    const bits: u6 = @intCast(sh % 64);
    var sign_reg: Reg = zr;
    for (0..4) |k| {
        const src_idx = k + words;
        if (src_idx >= 4) {
            if (sign_reg == zr) {
                sign_reg = try vs.alloc();
                try vs.e.asrImm(sign_reg, a[3], 63);
                out[k] = sign_reg;
            } else {
                out[k] = vs.retain(sign_reg);
            }
            continue;
        }
        const low: Reg = a[src_idx];
        if (bits == 0) {
            out[k] = vs.retain(low);
            continue;
        }
        if (src_idx == 3) {
            out[k] = try vs.alloc();
            try vs.e.asrImm(out[k], a[3], bits);
            continue;
        }
        const high: Reg = a[src_idx + 1];
        if (low == zr and high == zr) continue;
        out[k] = try vs.alloc();
        if (high == zr) {
            try vs.e.lsrImm(out[k], low, bits);
        } else if (low == zr) {
            try vs.e.lslImm(out[k], high, @intCast(64 - @as(u7, bits)));
        } else {
            try vs.e.extr(out[k], high, low, bits);
        }
    }
    return out;
}

/// SIGNEXTEND(byte_index, value) for a compile-time constant byte index (`0..30`).
pub fn signExtendConst(vs: *VStack, a: Limbs, byte_index: u8) Error!Limbs {
    if (byte_index >= 31) {
        var out: Limbs = vstack.zero_limbs;
        for (0..4) |k| out[k] = vs.retain(a[k]);
        return out;
    }
    const w: usize = byte_index / 8;
    const bit_in_limb: u7 = @intCast(((byte_index % 8) + 1) * 8);
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    for (0..w) |k| out[k] = vs.retain(a[k]);
    if (a[w] == zr) {
        // Sign bit is 0, so limb `w` and all higher limbs are statically zero.
        return out;
    }
    if (bit_in_limb < 64) {
        out[w] = try vs.allocOver(a[w], zr);
        try vs.e.sbfx(out[w], a[w], 0, @intCast(bit_in_limb));
    } else {
        out[w] = vs.retain(a[w]);
    }
    if (w < 3) {
        const sign_reg = try vs.alloc();
        try vs.e.asrImm(sign_reg, out[w], 63);
        out[w + 1] = sign_reg;
        for (w + 2..4) |k| out[k] = vs.retain(sign_reg);
    }
    return out;
}

pub const SignedMagic64 = struct {
    magic: u64,
    shift: u6,
    add_dividend: bool,
};

/// Hacker's Delight Chapter 10-4 signed 64-bit division magic for positive `d >= 3`
/// (not a power of two). Guarantees exact `@divTrunc(a, d)` for every `i64` `a`.
pub fn signedMagic64(d: u64) SignedMagic64 {
    const two63: u64 = @as(u64, 1) << 63;
    const anc: u64 = two63 - 1 - (two63 % d);
    var p: u32 = 63;
    var q1: u64 = two63 / anc;
    var r1: u64 = two63 - q1 * anc;
    var q2: u64 = two63 / d;
    var r2: u64 = two63 - q2 * d;
    while (true) {
        p += 1;
        q1 <<= 1;
        r1 <<= 1;
        if (r1 >= anc) {
            q1 += 1;
            r1 -= anc;
        }
        q2 <<= 1;
        r2 <<= 1;
        if (r2 >= d) {
            q2 += 1;
            r2 -= d;
        }
        const delta = d - r2;
        if (!(q1 < delta or (q1 == delta and r1 == 0))) break;
    }
    const magic: u64 = q2 + 1;
    return .{
        .magic = magic,
        .shift = @intCast(p - 64),
        .add_dividend = (magic >> 63) != 0,
    };
}

/// Emits signed 64-bit division `dst = @divTrunc(src, d)` for positive constant
/// `2 <= d <= maxInt(i64)` without hardware `sdiv`. Clobbers `T.a` and `T.b`.
pub fn sdivConst64Into(vs: *VStack, dst: Reg, src: Reg, d: u64) Error!void {
    const e = vs.e;
    if ((d & (d - 1)) == 0) {
        const shift: u6 = @intCast(@ctz(d));
        if (shift == 1) {
            try e.lsrImm(T.a, src, 63);
            try e.add(T.a, src, T.a);
            try e.asrImm(dst, T.a, 1);
            return;
        }
        try e.asrImm(T.a, src, 63);
        try e.lsrImm(T.a, T.a, @intCast(64 - @as(u7, shift)));
        try e.add(T.a, src, T.a);
        try e.asrImm(dst, T.a, shift);
        return;
    }
    const m = signedMagic64(d);
    try e.movImm64(T.b, m.magic);
    try e.smulh(T.a, src, T.b);
    if (m.add_dividend) try e.add(T.a, T.a, src);
    if (m.shift != 0) try e.asrImm(T.a, T.a, m.shift);
    try e.lsrImm(T.b, src, 63);
    try e.add(dst, T.a, T.b);
}

/// Emits unsigned 64-bit `a / d` or `a % d` for non-power-of-two constant `d >= 3`
/// into `out` using Granlund-Montgomery reciprocal multiplication. Clobbers `T.a` and `T.b`.
pub fn divModConst64Into(vs: *VStack, out: Reg, a: Reg, d: u64, modulo: bool) Error!void {
    const e = vs.e;
    if (a == zr) return e.movz(out, 0, 0);
    const l: u7 = @intCast(64 - @clz(d - 1)); // 2^(l-1) < d < 2^l
    const s_simple: u8 = @as(u8, 64) + @as(u8, l) - 1;
    const pow_s: u128 = @as(u128, 1) << @intCast(s_simple);
    const rem_s: u128 = pow_s % d;
    const err_s: u128 = @as(u128, d) - rem_s;
    const m_simple: u128 = (pow_s + err_s) / d;
    const max_n: u128 = std.math.maxInt(u64);
    const fits_simple = m_simple <= max_n and err_s * max_n < pow_s;
    const shift: u6 = @intCast(l - 1);

    if (fits_simple) {
        try e.movImm64(T.a, @intCast(m_simple));
        try e.umulh(T.b, a, T.a);
    } else {
        const hi_val: u128 = @as(u128, 1) << @intCast(l);
        const q_hi = hi_val / d;
        const r_hi = hi_val % d;
        const q_lo = (r_hi << 64) / d;
        const m_prime: u64 = @truncate(((q_hi << 64) + q_lo + 1) -% (@as(u128, 1) << 64));
        try e.movImm64(T.a, m_prime);
        try e.umulh(T.b, a, T.a);
        try e.sub(T.a, a, T.b);
        try e.lsrImm(T.a, T.a, 1);
        try e.add(T.b, T.b, T.a);
    }
    if (modulo) {
        if (shift != 0) try e.lsrImm(T.b, T.b, shift);
        try e.movImm64(T.a, d);
        return e.msub(out, T.b, T.a, a);
    }
    if (shift != 0) return e.lsrImm(out, T.b, shift);
    return e.mov(out, T.b);
}

/// Unsigned 64-bit division or remainder by a non-power-of-two constant `d >= 3`
/// using Granlund-Montgomery reciprocal multiplication (`umulh` + shifts, ~3-5 cycles
/// instead of a 12-cycle `udiv`).
pub fn divModConst64(vs: *VStack, a: Reg, d: u64, modulo: bool) Error!Limbs {
    if (a == zr) return vstack.zero_limbs;
    const out = try vs.alloc();
    try divModConst64Into(vs, out, a, d, modulo);
    return .{ out, zr, zr, zr };
}

/// BYTE(index, value) for a compile-time constant byte index `0..31` (big-endian).
pub fn byteConst(vs: *VStack, value: Limbs, index: u8) Error!Limbs {
    if (index >= 32) return vstack.zero_limbs;
    const limb = value[3 - (index >> 3)];
    if (limb == zr) return vstack.zero_limbs;
    const lsb: u6 = @intCast(56 - 8 * (index & 7));
    const out = try vs.allocOver(limb, zr);
    try vs.e.ubfx(out, limb, lsb, 8);
    return .{ out, zr, zr, zr };
}

/// BYTE(index, value) for a runtime index: branchless limb select, shift, and bounds mask.
pub fn byte(vs: *VStack, index: Limbs, value: Limbs) Error!Limbs {
    if (value[0] == zr and value[1] == zr and value[2] == zr and value[3] == zr) return vstack.zero_limbs;
    const e = vs.e;
    var hi: Reg = zr;
    for (index[1..4]) |r| {
        if (r == zr) continue;
        if (hi == zr) {
            hi = r;
        } else {
            try e.orr(T.a, hi, r);
            hi = T.a;
        }
    }
    if (index[0] == zr) {
        if (hi == zr) return byteConst(vs, value, 0);
        if (value[3] == zr) return vstack.zero_limbs;
        const out = try vs.alloc();
        try e.ubfx(out, value[3], 56, 8);
        try e.cmp(hi, zr);
        try e.csel(out, out, zr, .eq);
        return .{ out, zr, zr, zr };
    }
    const out = try vs.alloc();
    try e.lsrImm(T.c, index[0], 3);
    try e.cmpImm(T.c, 0);
    try e.csel(out, value[3], value[2], .eq);
    try e.cmpImm(T.c, 2);
    try e.csel(T.b, value[1], value[0], .eq);
    try e.csel(out, out, T.b, .lo);
    try e.orn(T.b, zr, index[0]);
    try e.lslImm(T.b, T.b, 3);
    try e.lsrv(out, out, T.b);
    try e.ubfx(out, out, 0, 8);
    try e.cmpImm(index[0], 32);
    if (hi != zr) {
        try e.ccmp(hi, zr, 0, .lo);
        try e.csel(out, out, zr, .eq);
    } else {
        try e.csel(out, out, zr, .lo);
    }
    return .{ out, zr, zr, zr };
}

/// CLZ a (EIP-7939): 256 for zero.
pub fn clz(vs: *VStack, a: Limbs) Error!Limbs {
    const e = vs.e;
    const out = try vs.alloc();
    // Start from the lowest limb, then let each higher non-zero limb win.
    if (a[0] == zr) {
        try e.movz(out, 256, 0);
    } else {
        try e.clz(out, a[0]);
        try e.addImm(out, out, 192);
    }
    for (1..4) |k| {
        if (a[k] == zr) continue;
        try e.clz(T.a, a[k]);
        if (k < 3) try e.addImm(T.a, T.a, @intCast(64 * (3 - k)));
        try e.cmp(a[k], zr);
        try e.csel(out, T.a, out, .ne);
    }
    return .{ out, zr, zr, zr };
}

/// `out = a / b` or `a % b` on 64-bit registers. `nonzero` states that `b`
/// is known not to be zero. `out` must differ from `a` and `b`.
pub fn divMod64Into(vs: *VStack, out: Reg, a: Reg, b: Reg, modulo: bool, nonzero: bool) Error!void {
    const e = vs.e;
    if (!modulo) {
        // UDIV by zero is 0, as DIV requires.
        return e.udiv(out, a, b);
    }
    try e.udiv(T.a, a, b);
    try e.msub(out, T.a, b, a);
    if (nonzero) return;
    // a % 0 is 0; the multiply-subtract above left a.
    try e.cmp(b, zr);
    try e.csel(out, zr, out, .eq);
}

/// a / b or a % b for operands whose upper limbs are zero.
pub fn divMod64(vs: *VStack, a: Reg, b: Reg, modulo: bool, nonzero: bool) Error!Limbs {
    if (a == zr or b == zr) return vstack.zero_limbs;
    const out = try vs.alloc();
    try divMod64Into(vs, out, a, b, modulo, nonzero);
    return .{ out, zr, zr, zr };
}

const max_u256: u256 = std.math.maxInt(u256);

/// The value of a pure opcode on constant operands, `a` being the top of the
/// stack. Null when the opcode is not folded.
pub fn fold(op: u8, a: u256, b: u256) ?u256 {
    const sa: i256 = @bitCast(a);
    const sb: i256 = @bitCast(b);
    return switch (op) {
        0x01 => a +% b,
        0x02 => a *% b,
        0x03 => a -% b,
        0x04 => if (b == 0) 0 else a / b,
        0x05 => blk: {
            if (sb == 0) break :blk 0;
            if (sa == std.math.minInt(i256) and sb == -1) break :blk @bitCast(sa);
            break :blk @bitCast(@divTrunc(sa, sb));
        },
        0x06 => if (b == 0) 0 else a % b,
        0x07 => blk: {
            if (sb == 0) break :blk 0;
            if (sa == std.math.minInt(i256) and sb == -1) break :blk 0;
            const q = @divTrunc(sa, sb);
            break :blk @bitCast(sa -% q *% sb);
        },
        0x0B => blk: {
            if (a >= 31) break :blk b;
            const bit: u8 = @intCast(8 * a + 7);
            const sign_bit = (b >> bit) & 1;
            const mask = (@as(u256, 1) << @intCast(bit + 1)) - 1;
            break :blk if (sign_bit != 0) (b | ~mask) else (b & mask);
        },
        0x10 => @intFromBool(a < b),
        0x11 => @intFromBool(a > b),
        0x12 => @intFromBool(sa < sb),
        0x13 => @intFromBool(sa > sb),
        0x14 => @intFromBool(a == b),
        0x15 => @intFromBool(a == 0),
        0x16 => a & b,
        0x17 => a | b,
        0x18 => a ^ b,
        0x19 => ~a,
        0x1A => if (a >= 32) 0 else (b >> @intCast(248 - 8 * a)) & 0xFF,
        0x1B => if (a >= 256) 0 else b << @intCast(a),
        0x1C => if (a >= 256) 0 else b >> @intCast(a),
        0x1D => if (a >= 256) (if (sb < 0) max_u256 else 0) else @bitCast(sb >> @intCast(a)),
        else => null,
    };
}

const Emitter = a64.Emitter;
const testing = std.testing;

const Fixture = struct {
    e: Emitter,
    vs: VStack,

    fn init(self: *Fixture) !void {
        self.e = Emitter.init(testing.allocator);
        self.vs = VStack.init(testing.allocator, &self.e);
        try self.vs.begin(0);
    }

    fn deinit(self: *Fixture) void {
        self.vs.deinit();
        self.e.deinit();
    }

    /// Takes fresh registers for the limbs marked true.
    fn operand(self: *Fixture, used: [4]bool) !Limbs {
        var limbs: Limbs = vstack.zero_limbs;
        for (&limbs, used) |*reg, wanted| {
            if (wanted) reg.* = try self.vs.alloc();
        }
        return limbs;
    }
};

const narrow = [4]bool{ true, false, false, false };
const wide = [4]bool{ true, true, true, true };

test "64-bit ADD is adds plus one carry limb; a zero operand costs nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(narrow);
    const b = try f.operand(narrow);
    const sum = try add(&f.vs, a, b);
    // adds x0,x0,x1 ; adc x2,xzr,xzr: the sum replaces the operand nothing
    // else holds, and the carry becomes limb 1, never lost.
    try testing.expectEqualSlices(u32, &.{ 0xAB010000, 0x9A1F03E2 }, f.e.words.items);
    try testing.expectEqual(Limbs{ 0, 2, zr, zr }, sum);
    const same = try add(&f.vs, a, vstack.zero_limbs);
    try testing.expectEqual(a, same);
    try testing.expectEqual(@as(usize, 2), f.e.words.items.len);
}

test "64-bit SUB propagates the borrow into three shared upper limbs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(narrow);
    const b = try f.operand(narrow);
    const diff = try sub(&f.vs, a, b);
    // subs x0,x0,x1 ; sbcs x2,xzr,xzr: limbs 1..3 are all ones exactly on a borrow.
    try testing.expectEqualSlices(u32, &.{ 0xEB010000, 0xFA1F03E2 }, f.e.words.items);
    try testing.expectEqual(Limbs{ 0, 2, 2, 2 }, diff);
    try testing.expectEqual(@as(u32, 3), f.vs.refs[2]);
}

test "64-bit MUL is mul plus umulh; full MUL is the four-column schoolbook" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(narrow);
    const b = try f.operand(narrow);
    const product = try mul(&f.vs, a, b);
    // mul x2,x0,x1 ; umulh x3,x0,x1
    try testing.expectEqualSlices(u32, &.{ 0x9B017C02, 0x9BC17C03 }, f.e.words.items);
    try testing.expectEqual(Limbs{ 2, 3, zr, zr }, product);

    var g: Fixture = undefined;
    try g.init();
    defer g.deinit();
    const x = try g.operand(wide);
    const y = try g.operand(wide);
    const full = try mul(&g.vs, x, y);
    for (full) |reg| try testing.expect(reg != zr);
    try testing.expectEqual(@as(usize, 33), g.e.words.items.len);
}

test "AND with the 160-bit address mask touches only limb 2" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(wide);
    const masked = try andConst(&f.vs, a, (1 << 160) - 1);
    // ubfx x2, x2, #0, #32
    try testing.expectEqual(@as(usize, 1), f.e.words.items.len);
    try testing.expectEqual(Limbs{ a[0], a[1], a[2], zr }, masked);
}

test "constant shifts move whole limbs for free and split limbs with extr" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(wide);
    const by_words = try shrConst(&f.vs, a, 192);
    try testing.expectEqual(@as(usize, 0), f.e.words.items.len);
    try testing.expectEqual(Limbs{ a[3], zr, zr, zr }, by_words);
    const left = try shlConst(&f.vs, a, 64);
    try testing.expectEqual(Limbs{ zr, a[0], a[1], a[2] }, left);
    try testing.expectEqual(@as(usize, 0), f.e.words.items.len);
    const mixed = try shrConst(&f.vs, a, 4);
    // Three extr and one lsr for the top limb.
    try testing.expectEqual(@as(usize, 4), f.e.words.items.len);
    for (mixed) |reg| try testing.expect(reg != zr);
}

test "64-bit DIV is one udiv; MOD by an unknown divisor guards zero" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(narrow);
    const b = try f.operand(narrow);
    _ = try divMod64(&f.vs, a[0], b[0], false, false);
    // udiv x2,x0,x1
    try testing.expectEqualSlices(u32, &.{0x9AC10802}, f.e.words.items);
    _ = try divMod64(&f.vs, a[0], b[0], true, true);
    try testing.expectEqual(@as(usize, 3), f.e.words.items.len);
    _ = try divMod64(&f.vs, a[0], b[0], true, false);
    try testing.expectEqual(@as(usize, 7), f.e.words.items.len);
    try testing.expectEqual(vstack.zero_limbs, try divMod64(&f.vs, a[0], zr, true, false));
}

test "comparisons of 64-bit values are one cmp; EQ of words is a ccmp chain" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(narrow);
    const b = try f.operand(narrow);
    try testing.expectEqual(a64.Cond.lo, try compare(&f.vs, .lt, a, b));
    try testing.expectEqual(a64.Cond.lo, try compare(&f.vs, .sgt, a, b));
    try testing.expectEqual(a64.Cond.eq, try compare(&f.vs, .eq, a, b));
    // cmp x0,x1 ; cmp x1,x0 ; cmp x0,x1
    try testing.expectEqualSlices(u32, &.{ 0xEB01001F, 0xEB00003F, 0xEB01001F }, f.e.words.items);
    const x = try f.operand(wide);
    const y = try f.operand(wide);
    try testing.expectEqual(a64.Cond.eq, try compare(&f.vs, .eq, x, y));
    try testing.expectEqual(@as(usize, 7), f.e.words.items.len);
    try testing.expectEqual(a64.Cond.lt, try compare(&f.vs, .slt, x, y));
    try testing.expectEqual(@as(usize, 11), f.e.words.items.len);
}

test "ADD and SUB of a small constant use an immediate and keep the chain" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(wide);
    const lowered = try subSmall(&f.vs, a, 1);
    // subs x0,x0,#1 ; sbcs x1,x1,xzr ; sbcs x2,x2,xzr ; sbcs x3,x3,xzr
    try testing.expectEqualSlices(u32, &.{ 0xF1000400, 0xFA1F0021, 0xFA1F0042, 0xFA1F0063 }, f.e.words.items);
    try testing.expectEqual(a, lowered);
    var g: Fixture = undefined;
    try g.init();
    defer g.deinit();
    const b = try g.operand(narrow);
    const more = try addSmall(&g.vs, b, max_small);
    // adds x0,x0,#4095 ; adc x1,xzr,xzr: the carry out of 64 bits is kept.
    try testing.expectEqualSlices(u32, &.{ 0xB13FFC00, 0x9A1F03E1 }, g.e.words.items);
    try testing.expectEqual(Limbs{ 0, 1, zr, zr }, more);
}

test "a shared operand register is never overwritten by a result" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.operand(narrow);
    const b = try f.operand(narrow);
    // A second reference, as DUP leaves: the sum must go to a new register.
    _ = f.vs.retain(a[0]);
    _ = f.vs.retain(b[0]);
    const sum = try add(&f.vs, a, b);
    // adds x2,x0,x1 ; adc x3,xzr,xzr
    try testing.expectEqualSlices(u32, &.{ 0xAB010002, 0x9A1F03E3 }, f.e.words.items);
    try testing.expectEqual(Limbs{ 2, 3, zr, zr }, sum);
    // One operand shared, the other not: the unshared one takes the result.
    const c = try f.operand(narrow);
    const diff = try sub(&f.vs, a, c);
    try testing.expectEqual(c[0], diff[0]);
    try testing.expectEqual(@as(u32, 2), f.vs.refs[a[0]]);
}

test "fold matches u256 semantics at the edges" {
    try testing.expectEqual(@as(?u256, 0), fold(0x01, max_u256, 1));
    try testing.expectEqual(@as(?u256, max_u256), fold(0x03, 0, 1));
    try testing.expectEqual(@as(?u256, 0), fold(0x04, 5, 0));
    try testing.expectEqual(@as(?u256, 0), fold(0x06, 5, 0));
    try testing.expectEqual(@as(?u256, 1), fold(0x12, max_u256, 0));
    try testing.expectEqual(@as(?u256, 0), fold(0x10, max_u256, 0));
    try testing.expectEqual(@as(?u256, 0), fold(0x1B, 256, 1));
    try testing.expectEqual(@as(?u256, 1 << 255), fold(0x1B, 255, 1));
    try testing.expectEqual(@as(?u256, 1), fold(0x1C, 255, 1 << 255));
    try testing.expectEqual(@as(?u256, 1), fold(0x05, 1, 1));
    const min_i256: u256 = @as(u256, 1) << 255;
    try testing.expectEqual(@as(?u256, min_i256), fold(0x05, min_i256, max_u256));
    try testing.expectEqual(@as(?u256, 0), fold(0x07, min_i256, max_u256));
    try testing.expectEqual(@as(?u256, max_u256 - 0x7f), fold(0x0B, 0, 0x80));
    try testing.expectEqual(@as(?u256, max_u256), fold(0x1D, 4, max_u256));
    try testing.expectEqual(@as(?u256, null), fold(0x08, 1, 1));
}

test "signedMagic64 matches @divTrunc across edge values and random i64s" {
    const divisors = [_]u64{
        3,                         5,                       6,                    7, 9, 10, 100, 1000, 0xea600, 1_000_000, 0x5fdfb0,
        1_000_000_000_000_000_000, (@as(u64, 1) << 62) + 1, std.math.maxInt(i64),
    };
    var prng = std.Random.DefaultPrng.init(0x5A17_BEEF);
    const rng = prng.random();
    const edges = [_]i64{
        std.math.minInt(i64), std.math.minInt(i64) + 1, -1_000_000_000,       -1_000_001, -1_000_000,
        -999_999,             -10,                      -7,                   -3,         -2,
        -1,                   0,                        1,                    2,          3,
        7,                    10,                       999_999,              1_000_000,  1_000_001,
        1_000_000_000,        std.math.maxInt(i64) - 1, std.math.maxInt(i64),
    };
    for (divisors) |d| {
        const m = signedMagic64(d);
        const d_i64: i64 = @intCast(d);
        const m_i64: i64 = @bitCast(m.magic);
        for (edges) |a| {
            var q: i64 = @intCast((@as(i128, a) * @as(i128, m_i64)) >> 64);
            if (m.add_dividend) q +%= a;
            if (m.shift != 0) q >>= m.shift;
            const sign: i64 = @intCast(@as(u64, @bitCast(a)) >> 63);
            q +%= sign;
            try testing.expectEqual(@divTrunc(a, d_i64), q);
        }
        for (0..500) |_| {
            const a = rng.int(i64);
            var q: i64 = @intCast((@as(i128, a) * @as(i128, m_i64)) >> 64);
            if (m.add_dividend) q +%= a;
            if (m.shift != 0) q >>= m.shift;
            const sign: i64 = @intCast(@as(u64, @bitCast(a)) >> 63);
            q +%= sign;
            try testing.expectEqual(@divTrunc(a, d_i64), q);
        }
    }
}
