//! AArch64 fast-path specializations for dynamic shifts, modular arithmetic,
//! power-of-two EXP, bitwise-constant ops, fused AND+JUMPI branches, and
//! bottom-64 masked MLOAD/CALLDATALOAD projections.

const std = @import("std");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const vstack = @import("vstack.zig");
const lower = @import("lower.zig");
const codegen = @import("codegen.zig");
const fast_paths = @import("fast_paths.zig");
const ops = @import("ops.zig");

const Codegen = codegen.Codegen;
const Error = codegen.Error;
const Instr = analysis.Instr;
const Kind = analysis.Kind;
const VStack = vstack.VStack;
const VVal = vstack.VVal;
const Limbs = vstack.Limbs;
const Reg = vstack.Reg;
const zr = vstack.zr;
const T = vstack.T;
const R = vstack.R;

pub fn foldAddMod(a: u256, b: u256, m: u256) u256 {
    if (m <= 1) return 0;
    const sum: u257 = @as(u257, a) + b;
    return @intCast(sum % m);
}

pub fn foldMulMod(a: u256, b: u256, m: u256) u256 {
    if (m <= 1) return 0;
    const prod: u512 = @as(u512, a) * b;
    return @intCast(prod % m);
}

/// a OR constant or a XOR constant without materializing the 4-limb constant in GPRs.
pub fn orXorConst(vs: *VStack, kind: Kind, a: Limbs, mask: u256) Error!Limbs {
    var out: Limbs = vstack.zero_limbs;
    errdefer vs.release(out);
    for (0..4) |k| {
        const bits = vstack.limbOf(mask, k);
        if (bits == 0) {
            out[k] = vs.retain(a[k]);
            continue;
        }
        if (a[k] == zr) {
            out[k] = try vs.alloc();
            try vs.e.movImm64(out[k], bits);
            continue;
        }
        out[k] = try vs.allocOver(a[k], zr);
        if (bits == std.math.maxInt(u64)) {
            if (kind == .or_) try vs.e.movn(out[k], 0, 0) else try vs.e.orn(out[k], zr, a[k]);
            continue;
        }
        try vs.e.movImm64(T.a, bits);
        if (kind == .or_) try vs.e.orr(out[k], a[k], T.a) else try vs.e.eor(out[k], a[k], T.a);
    }
    return out;
}

/// Applies `mask` (1..maxInt(u64)) in-place to 64-bit register `reg`. Clobbers `T.a`.
pub fn applyMask64(e: *a64.Emitter, reg: Reg, mask: u64) Error!void {
    if (mask == std.math.maxInt(u64)) return;
    if ((mask & (mask + 1)) == 0) {
        try e.ubfx(reg, reg, 0, @intCast(@ctz(~mask)));
        return;
    }
    try e.movImm64(T.a, mask);
    try e.andReg(reg, reg, T.a);
}

/// Emits flags for `(lo & mask) == 0`; returns false when statically zero.
fn emitMaskedTest(e: *a64.Emitter, lo: Limbs, mask: u256) Error!bool {
    var active: usize = 0;
    var last_k: usize = 0;
    for (0..4) |k| {
        if (lo[k] != zr and vstack.limbOf(mask, k) != 0) {
            active += 1;
            last_k = k;
        }
    }
    if (active == 0) return false;
    if (active == 1) {
        const bits = vstack.limbOf(mask, last_k);
        if (bits == std.math.maxInt(u64)) {
            try e.cmp(lo[last_k], zr);
        } else {
            try e.movImm64(T.a, bits);
            try e.tst(lo[last_k], T.a);
        }
        return true;
    }
    var acc: Reg = zr;
    for (0..4) |k| {
        const bits = vstack.limbOf(mask, k);
        if (lo[k] == zr or bits == 0) continue;
        var term = lo[k];
        if (bits != std.math.maxInt(u64)) {
            try e.movImm64(T.b, bits);
            try e.andReg(T.b, lo[k], T.b);
            term = T.b;
        }
        if (acc == zr) {
            if (term != T.a) try e.mov(T.a, term);
            acc = T.a;
        } else {
            try e.orr(T.a, acc, term);
        }
    }
    try e.cmp(acc, zr);
    return true;
}

/// Fuses `AND(x, const_mask); ISZERO*; PUSH target; JUMPI` without allocating result registers.
pub fn tryFusedAndBranch(cg: *Codegen, instr: Instr, end_pc: u32) Error!?u32 {
    const vs = &cg.vs;
    const a_peek = vs.peek(0) orelse return null;
    const b_peek = vs.peek(1) orelse return null;
    if (a_peek != .const_u256 and b_peek != .const_u256) return null;
    const fused = ops.fusedBranch(cg, instr.next(), end_pc) orelse return null;
    const a = try cg.popVal();
    const b_val = try cg.popVal();
    const mask = if (a == .const_u256) a.const_u256 else b_val.const_u256;
    const other = if (a == .const_u256) b_val else a;
    if (other == .const_u256 or mask == 0) {
        const nz = (if (other == .const_u256) other.const_u256 & mask else 0) != 0;
        vs.releaseVal(other);
        if (nz != fused.inverted) try cg.emitJump(.{ .const_u256 = fused.target });
        return fused.next_pc;
    }
    const lo = try vs.toRegs(other);
    const has_bits = try emitMaskedTest(&cg.e, lo, mask);
    vs.release(lo);
    if (!has_bits) {
        if (fused.inverted) try cg.emitJump(.{ .const_u256 = fused.target });
        return fused.next_pc;
    }
    try cg.branchTo(if (fused.inverted) .eq else .ne, fused.target);
    return fused.next_pc;
}

/// Branchless dynamic narrow `SHR`/`SAR` (`value` proven to fit in 64 bits).
fn emitNarrowDynShr(cg: *Codegen, shift: VVal, value: VVal) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    if (value == .const_u256 and value.const_u256 == 0) {
        vs.releaseVal(shift);
        return vs.pushConst(0);
    }
    const ls = try vs.toRegs(shift);
    const lv = try vs.toRegs(value);
    if (lv[0] == zr) {
        vs.release(ls);
        vs.release(lv);
        return vs.pushConst(0);
    }
    const high = try fast_paths.orLimbs(cg, &.{ ls[1], ls[2], ls[3] });
    const out = try vs.allocOver(lv[0], zr);
    if (ls[0] == zr) {
        if (high == zr) {
            if (out != lv[0]) try e.mov(out, lv[0]);
        } else {
            try e.cmp(high, zr);
            try e.csel(out, lv[0], zr, .eq);
        }
    } else {
        try e.lsrv(out, lv[0], ls[0]);
        try e.cmpImm(ls[0], 64);
        if (high != zr) {
            try e.ccmp(high, zr, 0, .lo);
            try e.csel(out, out, zr, .eq);
        } else {
            try e.csel(out, out, zr, .lo);
        }
    }
    vs.release(ls);
    vs.release(lv);
    return vs.push(.{ .reg64 = out });
}

fn emitShiftBody64(e: *a64.Emitter, op: u8, s: Reg, inv: Reg, a: Limbs, out: Limbs) Error!void {
    if (op == 0x1B) {
        for (0..4) |k| {
            const hi = a[k];
            const lo = if (k > 0) a[k - 1] else zr;
            if (hi == zr and lo == zr) {
                try e.movz(out[k], 0, 0);
            } else if (lo == zr) {
                try e.lslv(out[k], hi, s);
            } else {
                try e.lsrImm(T.b, lo, 1);
                if (hi == zr) {
                    try e.lsrv(out[k], T.b, inv);
                } else {
                    try e.lsrv(T.b, T.b, inv);
                    try e.lslv(out[k], hi, s);
                    try e.orr(out[k], out[k], T.b);
                }
            }
        }
        return;
    }
    for (0..3) |k| {
        const lo = a[k];
        const hi = a[k + 1];
        if (lo == zr and hi == zr) {
            try e.movz(out[k], 0, 0);
        } else if (hi == zr) {
            try e.lsrv(out[k], lo, s);
        } else {
            try e.lslImm(T.b, hi, 1);
            if (lo == zr) {
                try e.lslv(out[k], T.b, inv);
            } else {
                try e.lslv(T.b, T.b, inv);
                try e.lsrv(out[k], lo, s);
                try e.orr(out[k], out[k], T.b);
            }
        }
    }
    if (a[3] == zr) {
        try e.movz(out[3], 0, 0);
    } else if (op == 0x1D) {
        try e.asrv(out[3], a[3], s);
    } else {
        try e.lsrv(out[3], a[3], s);
    }
}

fn finishBinarySlow(
    cg: *Codegen,
    instr: Instr,
    slow: codegen.Label,
    done: codegen.Label,
    op0: Limbs,
    op1: Limbs,
    out: Limbs,
) Error!void {
    cg.vs.release(op0);
    cg.vs.release(op1);
    try cg.slows.append(cg.allocator, .{
        .kind = .binary,
        .helper = instr.shape().helper,
        .entry = slow,
        .done = done,
        .count = 2,
        .operands = .{ .{ .limbs = op0 }, .{ .limbs = op1 }, .{ .constant = 0 } },
        .dest = out,
        .top_home = cg.vs.home(cg.vs.len() + 1),
    });
    cg.bind(done);
    return cg.vs.pushLimbs(out);
}

/// Inline dynamic `SHL`/`SHR`/`SAR`: narrow right shifts are branchless 64-bit;
/// wide shifts handle `shift < 64` inline and use the shared binary slow stub for `>= 64`.
pub fn emitDynamicShift(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const value_peek = vs.peek(1) orelse return error.UnsupportedOpcode;
    if ((instr.op == 0x1C or instr.op == 0x1D) and value_peek.isNarrow()) {
        return emitNarrowDynShr(cg, try cg.popVal(), try cg.popVal());
    }
    const ls = try vs.toRegs(try cg.popVal());
    const la = try vs.toRegs(try cg.popVal());
    const out = try vs.alloc4();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    if (ls[0] == zr) {
        try cg.b(slow);
    } else {
        const high = try fast_paths.orLimbs(cg, &.{ ls[1], ls[2], ls[3] });
        if (high != zr) try cg.cbnz(high, slow);
        try cg.e.cmpImm(ls[0], 64);
        try cg.bcond(.hs, slow);
        try cg.e.movz(T.a, 63, 0);
        try cg.e.sub(T.a, T.a, ls[0]);
        try emitShiftBody64(&cg.e, instr.op, ls[0], T.a, la, out);
    }
    return finishBinarySlow(cg, instr, slow, done, ls, la, out);
}

/// Inline dynamic `SIGNEXTEND`: handles `b < 8` (int8..int64 -> i256) and `b >= 31`
/// (no-op) inline, falling back to the binary slow stub for `8 <= b <= 30`.
pub fn emitDynamicSignExtend(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const lb = try vs.toRegs(try cg.popVal());
    const la = try vs.toRegs(try cg.popVal());
    const out = try vs.alloc4();
    const slow = try cg.newLabel();
    const noop = try cg.newLabel();
    const done = try cg.newLabel();
    const high = try fast_paths.orLimbs(cg, &.{ lb[1], lb[2], lb[3] });
    if (high != zr) try cg.cbnz(high, noop);
    if (lb[0] != zr) {
        try e.cmpImm(lb[0], 31);
        try cg.bcond(.hs, noop);
        try e.cmpImm(lb[0], 8);
        try cg.bcond(.hs, slow);
    }
    if (la[0] == zr) {
        for (out) |r| try e.movz(r, 0, 0);
    } else {
        if (lb[0] == zr) {
            try e.sbfx(out[0], la[0], 0, 8);
        } else {
            try e.movz(T.a, 7, 0);
            try e.sub(T.a, T.a, lb[0]);
            try e.lslImm(T.a, T.a, 3);
            try e.lslv(out[0], la[0], T.a);
            try e.asrv(out[0], out[0], T.a);
        }
        try e.asrImm(out[1], out[0], 63);
        try e.mov(out[2], out[1]);
        try e.mov(out[3], out[1]);
    }
    try cg.b(done);
    cg.bind(noop);
    for (0..4) |k| {
        if (la[k] == zr) try e.movz(out[k], 0, 0) else try e.mov(out[k], la[k]);
    }
    return finishBinarySlow(cg, instr, slow, done, lb, la, out);
}

/// Inline narrow 64-bit `ADDMOD(a, b, m)` for arbitrary u64 operands, exact
/// across 65-bit sums and `m == 0` / `m == 1` / `m == 2^64 - 1`.
fn emitNarrowAddMod(cg: *Codegen, a: VVal, b: VVal, m: VVal) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const la = try vs.toRegs(a);
    const lb = try vs.toRegs(b);
    const lm = try vs.toRegs(m);
    if (lm[0] == zr) {
        vs.release(la);
        vs.release(lb);
        vs.release(lm);
        return vs.pushConst(0);
    }
    const out = try vs.alloc();
    const carry_lbl = try cg.newLabel();
    const done = try cg.newLabel();
    try e.adds(T.a, la[0], lb[0]);
    try cg.bcond(.hs, carry_lbl);
    try e.udiv(T.b, T.a, lm[0]);
    try e.msub(out, T.b, lm[0], T.a);
    try cg.b(done);
    cg.bind(carry_lbl);
    try e.sub(T.c, zr, lm[0]);
    try e.udiv(T.b, T.c, lm[0]);
    try e.msub(T.c, T.b, lm[0], T.c);
    try e.udiv(T.b, T.a, lm[0]);
    try e.msub(T.a, T.b, lm[0], T.a);
    try e.adds(out, T.a, T.c);
    try e.ccmp(out, lm[0], 0b0010, .lo);
    try e.sub(T.b, out, lm[0]);
    try e.csel(out, T.b, out, .hs);
    cg.bind(done);
    if (m != .const_u256) {
        try e.cmp(lm[0], zr);
        try e.csel(out, zr, out, .eq);
    }
    vs.release(la);
    vs.release(lb);
    vs.release(lm);
    return vs.push(.{ .reg64 = out });
}

fn popRelease3(cg: *Codegen) Error!void {
    for (0..3) |_| cg.vs.releaseVal(try cg.popVal());
}

/// `ADDMOD` (0x08) and `MULMOD` (0x09): folds constants, `m <= 1`, `m == 2^k`,
/// and narrow 64-bit `ADDMOD` before falling back to the ternary helper.
pub fn emitTernaryMod(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const is_mul = instr.op == 0x09;
    const a_peek = vs.peek(0) orelse return error.UnsupportedOpcode;
    const b_peek = vs.peek(1) orelse return error.UnsupportedOpcode;
    const m_peek = vs.peek(2) orelse return error.UnsupportedOpcode;
    if (m_peek == .const_u256) {
        const m = m_peek.const_u256;
        if (m <= 1) {
            try popRelease3(cg);
            return vs.pushConst(0);
        }
        if (a_peek == .const_u256 and b_peek == .const_u256) {
            try popRelease3(cg);
            const res = if (is_mul)
                foldMulMod(a_peek.const_u256, b_peek.const_u256, m)
            else
                foldAddMod(a_peek.const_u256, b_peek.const_u256, m);
            return vs.pushConst(res);
        }
        if (ops.powerOfTwo(m)) |_| {
            const la = try vs.toRegs(try cg.popVal());
            const lb = try vs.toRegs(try cg.popVal());
            _ = try cg.popVal();
            const combined = if (is_mul) try lower.mul(vs, la, lb) else try lower.add(vs, la, lb);
            vs.release(la);
            vs.release(lb);
            const masked = try lower.andConst(vs, combined, m - 1);
            vs.release(combined);
            return vs.pushLimbs(masked);
        }
    }
    if (is_mul and ((a_peek == .const_u256 and a_peek.const_u256 == 0) or
        (b_peek == .const_u256 and b_peek.const_u256 == 0)))
    {
        try popRelease3(cg);
        return vs.pushConst(0);
    }
    if (!is_mul and a_peek.isNarrow() and b_peek.isNarrow() and m_peek.isNarrow()) {
        return emitNarrowAddMod(cg, try cg.popVal(), try cg.popVal(), try cg.popVal());
    }
    return ops.pureHelper(cg, instr);
}

/// Inline `EXP(2^k, dynamic_e)` (`1 <= k <= 255`, narrow `e`) with exact EIP-160 dynamic gas.
pub fn tryEmitExpPow2(cg: *Codegen, base_val: u256, exp_peek: VVal) Error!bool {
    const k = ops.powerOfTwo(base_val) orelse return false;
    if (k == 0 or !exp_peek.isNarrow()) return false;
    const vs = &cg.vs;
    const e = &cg.e;
    _ = try cg.popVal();
    const le = try vs.toRegs(try cg.popVal());
    if (le[0] == zr) {
        vs.release(le);
        try vs.pushConst(1);
        return true;
    }
    const zero_exp = try cg.newLabel();
    const overflow_zero = try cg.newLabel();
    const done = try cg.newLabel();
    const out = try vs.alloc4();
    try cg.cbz(le[0], zero_exp);
    try e.clz(T.a, le[0]);
    try e.movz(T.b, 71, 0);
    try e.sub(T.a, T.b, T.a);
    try e.lsrImm(T.a, T.a, 3);
    try e.movz(T.b, cg.exp_byte_gas, 0);
    try e.mul(T.a, T.a, T.b);
    try e.subs(R.gas, R.gas, T.a);
    try cg.bcond(.lt, Codegen.exit_oog);

    try e.cmpImm(le[0], 255 / @as(u32, k));
    try cg.bcond(.hi, overflow_zero);
    var bit_reg = le[0];
    if (k != 1) {
        if ((k & (k - 1)) == 0) {
            try e.lslImm(T.a, le[0], @intCast(@ctz(k)));
        } else {
            try e.movz(T.b, k, 0);
            try e.mul(T.a, le[0], T.b);
        }
        bit_reg = T.a;
    }
    try e.movz(T.b, 1, 0);
    try e.lslv(T.b, T.b, bit_reg);
    try e.lsrImm(T.c, bit_reg, 6);
    for (0..4) |limb| {
        try e.cmpImm(T.c, @intCast(limb));
        try e.csel(out[limb], T.b, zr, .eq);
    }
    try cg.b(done);
    cg.bind(overflow_zero);
    for (out) |r| try e.movz(r, 0, 0);
    try cg.b(done);
    cg.bind(zero_exp);
    try e.movz(out[0], 1, 0);
    for (out[1..]) |r| try e.movz(r, 0, 0);
    cg.bind(done);
    vs.release(le);
    try vs.pushLimbs(out);
    return true;
}

test "foldAddMod and foldMulMod match 257-bit and 512-bit modular arithmetic" {
    const max = std.math.maxInt(u256);
    try std.testing.expectEqual(@as(u256, 0), foldAddMod(max, max, 0));
    try std.testing.expectEqual(@as(u256, 0), foldAddMod(max, max, 1));
    try std.testing.expectEqual(@as(u256, 0), foldMulMod(max, max, 0));
    try std.testing.expectEqual(@as(u256, 0), foldMulMod(max, max, 1));
    try std.testing.expectEqual(@as(u256, 2), foldAddMod(max, max, max - 1));
    try std.testing.expectEqual(@as(u256, 1), foldMulMod(max, max, max - 1));
    try std.testing.expectEqual(@as(u256, 0), foldMulMod(max, max, max));
}
