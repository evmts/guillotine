//! Emission of the opcodes that work on the virtual stack without leaving
//! the block: arithmetic, bitwise logic, comparisons (fused with a following
//! JUMPI when possible), constant shifts, CLZ, context pushes, and the pure
//! helper calls that take over when an operation has no inline form.
//!
//! Each function pops its operands from the virtual stack, folds constants,
//! picks the cheapest lowering in `lower.zig`, and pushes the result.

const std = @import("std");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const lower = @import("lower.zig");
const vstack = @import("vstack.zig");
const codegen = @import("codegen.zig");
const fast_paths = @import("fast_paths.zig");

const Codegen = codegen.Codegen;
const Error = codegen.Error;
const Instr = analysis.Instr;
const VVal = vstack.VVal;
const Limbs = vstack.Limbs;
const R = vstack.R;

/// Pushes a 64-bit context field.
pub fn pushField(cg: *Codegen, offset: u32) Error!void {
    const reg = try cg.vs.alloc();
    try cg.e.ldr(reg, R.ctx, offset);
    try cg.vs.push(.{ .reg64 = reg });
}

/// Pushes a frame constant from the context. An address is 160 bits, so
/// its top limb is statically zero.
pub fn pushEnv(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const at: i32 = instr.shape().helper;
    var limbs: Limbs = vstack.zero_limbs;
    const count: usize = if (instr.kind == .env_address) 3 else 4;
    for (limbs[0..count]) |*reg| reg.* = try vs.alloc();
    try cg.e.ldp(limbs[0], limbs[1], R.ctx, at, .offset);
    if (count == 3) {
        try cg.e.ldr(limbs[2], R.ctx, @intCast(at + 16));
    } else {
        try cg.e.ldp(limbs[2], limbs[3], R.ctx, at + 16, .offset);
    }
    try vs.pushLimbs(limbs);
}

pub fn powerOfTwo(value: u256) ?u8 {
    if (value == 0 or value & (value - 1) != 0) return null;
    return @intCast(@ctz(value));
}

pub fn emitBinary(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const a = try cg.popVal();
    const b_val = try cg.popVal();
    if (a == .const_u256 and b_val == .const_u256) {
        const folded = lower.fold(instr.op, a.const_u256, b_val.const_u256) orelse return error.UnsupportedOpcode;
        return vs.pushConst(folded);
    }
    // One constant operand: AND masks limbs, MUL by 2^n shifts.
    if (a == .const_u256 or b_val == .const_u256) {
        const constant = if (a == .const_u256) a.const_u256 else b_val.const_u256;
        const other = if (a == .const_u256) b_val else a;
        if (instr.kind == .and_) {
            const limbs = try vs.toRegs(other);
            const out = try lower.andConst(vs, limbs, constant);
            vs.release(limbs);
            return vs.pushLimbs(out);
        }
        if (instr.kind == .mul) {
            if (powerOfTwo(constant)) |shift| {
                const limbs = try vs.toRegs(other);
                const out = try lower.shlConst(vs, limbs, shift);
                vs.release(limbs);
                return vs.pushLimbs(out);
            }
        }
        // x + c, c + x and x - c for a small c: one immediate, no register.
        const subtrahend = instr.kind == .sub and b_val == .const_u256;
        if ((instr.kind == .add or subtrahend) and constant != 0 and constant <= lower.max_small) {
            const limbs = try vs.toRegs(other);
            if (limbs[0] != vstack.zr) {
                const small: u32 = @intCast(constant);
                const out = try if (subtrahend) lower.subSmall(vs, limbs, small) else lower.addSmall(vs, limbs, small);
                vs.release(limbs);
                return vs.pushLimbs(out);
            }
            // A zero low limb leaves nothing for the immediate to add to.
            const la = try vs.toRegs(.{ .const_u256 = constant });
            const out = if (subtrahend) try lower.sub(vs, limbs, la) else try lower.add(vs, limbs, la);
            vs.release(limbs);
            vs.release(la);
            return vs.pushLimbs(out);
        }
    }
    const la = try vs.toRegs(a);
    const lb = try vs.toRegs(b_val);
    if (instr.kind == .mul and la[1] != vstack.zr and la[2] != vstack.zr and la[3] != vstack.zr and
        lb[1] != vstack.zr and lb[2] != vstack.zr and lb[3] != vstack.zr)
    {
        const out = try vs.alloc4();
        const slow = try cg.newLabel();
        const done = try cg.newLabel();
        try cg.e.orr(vstack.T.a, la[1], la[2]);
        try cg.e.orr(vstack.T.a, vstack.T.a, la[3]);
        try cg.cbnz(vstack.T.a, slow);
        try lower.mul1x4Into(vs, out, la[0], lb);
        try cg.b(done);
        cg.bind(slow);
        try lower.mulInto(vs, out, la, lb);
        cg.bind(done);
        vs.release(la);
        vs.release(lb);
        return vs.pushLimbs(out);
    }
    const out = switch (instr.kind) {
        .add => try lower.add(vs, la, lb),
        .sub => try lower.sub(vs, la, lb),
        .mul => try lower.mul(vs, la, lb),
        else => try lower.logic(vs, instr.kind, la, lb),
    };
    vs.release(la);
    vs.release(lb);
    try vs.pushLimbs(out);
}

pub fn emitNot(cg: *Codegen) Error!void {
    const vs = &cg.vs;
    const a = try cg.popVal();
    if (a == .const_u256) return vs.pushConst(~a.const_u256);
    const limbs = try vs.toRegs(a);
    const out = try lower.not(vs, limbs);
    vs.release(limbs);
    try vs.pushLimbs(out);
}

pub fn emitClz(cg: *Codegen) Error!void {
    const vs = &cg.vs;
    const a = try cg.popVal();
    if (a == .const_u256) return vs.pushConst(@clz(a.const_u256));
    const limbs = try vs.toRegs(a);
    const out = try lower.clz(vs, limbs);
    vs.release(limbs);
    try vs.pushLimbs(out);
}

/// BYTE(index, value) inline: constant index is 1 `ubfx`, dynamic index is branchless.
pub fn emitByte(cg: *Codegen) Error!void {
    const vs = &cg.vs;
    const index = try cg.popVal();
    const value = try cg.popVal();
    if (index == .const_u256 and value == .const_u256) {
        const folded = lower.fold(0x1A, index.const_u256, value.const_u256) orelse return error.UnsupportedOpcode;
        return vs.pushConst(folded);
    }
    if (index == .const_u256) {
        if (index.const_u256 >= 32) {
            vs.releaseVal(value);
            return vs.pushConst(0);
        }
        const limbs = try vs.toRegs(value);
        const out = try lower.byteConst(vs, limbs, @intCast(index.const_u256));
        vs.release(limbs);
        return vs.pushLimbs(out);
    }
    const li = try vs.toRegs(index);
    const lv = try vs.toRegs(value);
    const out = try lower.byte(vs, li, lv);
    vs.release(li);
    vs.release(lv);
    try vs.pushLimbs(out);
}

/// SHL and SHR by a constant are inline; a variable shift calls the helper.
pub fn emitShift(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const shift = vs.peek(0) orelse return error.UnsupportedOpcode;
    if (shift != .const_u256) return pureHelper(cg, instr);
    _ = try cg.popVal();
    const value = try cg.popVal();
    if (value == .const_u256) {
        const folded = lower.fold(instr.op, shift.const_u256, value.const_u256) orelse return error.UnsupportedOpcode;
        return vs.pushConst(folded);
    }
    if (shift.const_u256 >= 256) {
        vs.releaseVal(value);
        return vs.pushConst(0);
    }
    const amount: u8 = @intCast(shift.const_u256);
    const limbs = try vs.toRegs(value);
    const out = if (instr.op == 0x1B) try lower.shlConst(vs, limbs, amount) else try lower.shrConst(vs, limbs, amount);
    vs.release(limbs);
    try vs.pushLimbs(out);
}

const Fused = struct { inverted: bool, target: u256, next_pc: u32 };

/// Matches `ISZERO* PUSH target JUMPI` at `start`: the boolean just
/// computed only decides that jump.
pub fn fusedBranch(cg: *const Codegen, start: u32, end_pc: u32) ?Fused {
    var inverted = false;
    var pc = start;
    while (pc < end_pc) {
        const instr = Instr.decode(cg.code, cg.kinds, pc);
        if (instr.kind == .iszero) {
            inverted = !inverted;
            pc = instr.next();
            continue;
        }
        if (instr.kind != .push or instr.next() >= end_pc) return null;
        const jumpi = Instr.decode(cg.code, cg.kinds, instr.next());
        if (jumpi.kind != .jumpi) return null;
        return .{ .inverted = inverted, .target = instr.immediate(cg.code), .next_pc = jumpi.next() };
    }
    return null;
}

/// LT, GT, SLT, SGT, EQ and ISZERO. Returns the next pc to emit.
pub fn emitCompare(cg: *Codegen, instr: Instr, end_pc: u32) Error!u32 {
    const vs = &cg.vs;
    const unary = instr.kind == .iszero;
    const a = try cg.popVal();
    const b_val: VVal = if (unary) .{ .const_u256 = 0 } else try cg.popVal();
    if (a == .const_u256 and b_val == .const_u256) {
        const folded = lower.fold(instr.op, a.const_u256, b_val.const_u256) orelse return error.UnsupportedOpcode;
        try vs.pushConst(folded);
        return instr.next();
    }
    const la = try vs.toRegs(a);
    if (unary) {
        if (fusedBranch(cg, instr.next(), end_pc)) |fused| {
            if (vs.len() <= codegen.max_edge_window) {
                const combined = try fast_paths.orLimbs(cg, &la);
                vs.release(la);
                try cg.branchZero(combined, !fused.inverted, fused.target);
                return fused.next_pc;
            }
        }
    }
    const lb = try vs.toRegs(b_val);
    var cond: a64.Cond = .eq;
    if (unary) try lower.testZero(vs, la) else cond = try lower.compare(vs, instr.kind, la, lb);
    vs.release(la);
    vs.release(lb);
    if (fusedBranch(cg, instr.next(), end_pc)) |fused| {
        // The edge changes no flag, so the branch still sees the compare.
        try cg.branchTo(if (fused.inverted) cond.invert() else cond, fused.target);
        return fused.next_pc;
    }
    try vs.pushLimbs(try lower.boolean(vs, cond));
    return instr.next();
}

/// Helpers that read and write the flushed stack slots in place and
/// cannot fail.
pub fn pureHelper(cg: *Codegen, instr: Instr) Error!void {
    const e = &cg.e;
    const shape = instr.shape();
    try cg.vs.flush();
    cg.checked_growth = 0;
    switch (instr.kind) {
        .binary_helper => {
            try e.mov(0, R.sp);
            try e.addImm(1, R.sp, 32);
            try e.mov(2, 1);
            try cg.callHelper(shape.helper);
            try e.addImm(R.sp, R.sp, 32);
        },
        .ternary_helper => {
            try e.mov(0, R.sp);
            try e.addImm(1, R.sp, 32);
            try e.addImm(2, R.sp, 64);
            try e.mov(3, 2);
            try cg.callHelper(shape.helper);
            try e.addImm(R.sp, R.sp, 64);
        },
        else => return error.UnsupportedOpcode,
    }
    if (!try cg.vs.afterCall(shape.pops, shape.pushes)) return error.UnsupportedOpcode;
}

test "powerOfTwo recognizes all 256 powers of two and rejects zero and non-powers" {
    try std.testing.expectEqual(@as(?u8, null), powerOfTwo(0));
    try std.testing.expectEqual(@as(?u8, null), powerOfTwo(3));
    try std.testing.expectEqual(@as(?u8, null), powerOfTwo(6));
    try std.testing.expectEqual(@as(?u8, null), powerOfTwo(std.math.maxInt(u256)));
    try std.testing.expectEqual(@as(?u8, null), powerOfTwo((@as(u256, 1) << 128) | 1));
    for (0..256) |bit| {
        const val = @as(u256, 1) << @intCast(bit);
        try std.testing.expectEqual(@as(?u8, @intCast(bit)), powerOfTwo(val));
        if (bit >= 2) {
            try std.testing.expectEqual(@as(?u8, null), powerOfTwo(val | 1));
        }
    }
}
