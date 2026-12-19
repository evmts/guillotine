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
const arm64_fast = @import("arm64_fast.zig");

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

/// Loads a parameterized 32-byte big-endian `PUSH32` immediate directly from
/// `[ctx.code_ptr + pc + 1]` and byte-reverses each 64-bit limb into `vs`.
pub fn pushTemplatePush32(cg: *Codegen, pc: u32) Error!void {
    const vs = &cg.vs;
    var limbs: Limbs = vstack.zero_limbs;
    for (&limbs) |*reg| reg.* = try vs.alloc();
    try cg.e.ldr(vstack.T.c, R.ctx, lower.ctxOffset("code_ptr"));
    try vs.addOffset(vstack.T.c, vstack.T.c, @intCast(pc + 1));
    try cg.e.ldp(limbs[3], limbs[2], vstack.T.c, 0, .offset);
    try cg.e.ldp(limbs[1], limbs[0], vstack.T.c, 16, .offset);
    inline for (0..4) |i| try cg.e.rev(limbs[i], limbs[i]);
    try vs.pushLimbs(limbs);
}

pub fn powerOfTwo(value: u256) ?u8 {
    if (value == 0 or value & (value - 1) != 0) return null;
    return @intCast(@ctz(value));
}

fn sameVal(a: VVal, b: VVal) bool {
    return switch (a) {
        .reg64 => |ra| b == .reg64 and b.reg64 == ra,
        .reg256 => |la| b == .reg256 and std.mem.eql(vstack.Reg, &la, &b.reg256),
        .mem_slot => |ma| b == .mem_slot and b.mem_slot == ma,
        .const_u256 => |ca| b == .const_u256 and b.const_u256 == ca,
    };
}

fn emitMulByBit(cg: *Codegen, bit_val: VVal, other_val: VVal) Error!void {
    const vs = &cg.vs;
    const lb = try vs.toRegs(bit_val);
    const lo = try vs.toRegs(other_val);
    if (lb[0] == vstack.zr) {
        vs.release(lb);
        vs.release(lo);
        return vs.pushConst(0);
    }
    // bit is proven 0 or 1 -> mask = 0 - bit is 0 or all-ones.
    try cg.e.sub(vstack.T.a, vstack.zr, lb[0]);
    var out = vstack.zero_limbs;
    errdefer vs.release(out);
    for (lo, 0..) |reg, i| {
        if (reg == vstack.zr) continue;
        if (i > 1 and reg == lo[1]) {
            out[i] = vs.retain(out[1]);
            continue;
        }
        out[i] = try vs.allocOver(reg, vstack.zr);
        try cg.e.andReg(out[i], reg, vstack.T.a);
    }
    vs.release(lb);
    vs.release(lo);
    try vs.pushLimbs(out);
}

pub fn emitBinary(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const ae = vs.popEntry() orelse return error.UnsupportedOpcode;
    const be = vs.popEntry() orelse return error.UnsupportedOpcode;
    const a = ae.val;
    const b_val = be.val;
    if (a == .const_u256 and b_val == .const_u256) {
        const folded = lower.fold(instr.op, a.const_u256, b_val.const_u256) orelse return error.UnsupportedOpcode;
        return vs.pushConst(folded);
    }
    // One constant operand: algebraic identities, AND masks, MUL by 2^n, small ADD/SUB.
    if (a == .const_u256 or b_val == .const_u256) {
        const constant = if (a == .const_u256) a.const_u256 else b_val.const_u256;
        const other = if (a == .const_u256) b_val else a;
        const other_bit = if (a == .const_u256) be.is_bit else ae.is_bit;
        const subtrahend = instr.kind == .sub and b_val == .const_u256;
        if (constant == 0) switch (instr.kind) {
            .add, .or_, .xor => {
                try vs.push(other);
                if (other_bit) vs.markTopBit();
                return;
            },
            .sub => if (subtrahend) {
                try vs.push(other);
                if (other_bit) vs.markTopBit();
                return;
            },
            .mul, .and_ => {
                vs.releaseVal(other);
                return vs.pushConst(0);
            },
            else => {},
        };
        if (constant == std.math.maxInt(u256)) switch (instr.kind) {
            .and_ => {
                try vs.push(other);
                if (other_bit) vs.markTopBit();
                return;
            },
            .or_ => {
                vs.releaseVal(other);
                return vs.pushConst(std.math.maxInt(u256));
            },
            else => {},
        };
        if (instr.kind == .and_) {
            const limbs = try vs.toRegs(other);
            const out = try lower.andConst(vs, limbs, constant);
            vs.release(limbs);
            try vs.pushLimbs(out);
            if (constant == 1) vs.markTopBit();
            return;
        }
        if (instr.kind == .or_ or instr.kind == .xor) {
            const limbs = try vs.toRegs(other);
            const out = try arm64_fast.orXorConst(vs, instr.kind, limbs, constant);
            vs.release(limbs);
            return vs.pushLimbs(out);
        }
        if (instr.kind == .mul) {
            if (constant == 1) {
                try vs.push(other);
                if (other_bit) vs.markTopBit();
                return;
            }
            if (powerOfTwo(constant)) |shift| {
                const limbs = try vs.toRegs(other);
                const out = try lower.shlConst(vs, limbs, shift);
                vs.release(limbs);
                return vs.pushLimbs(out);
            }
        }
        // x + c, c + x and x - c for any AArch64 add/sub immediate (12-bit or shifted 12-bit).
        const is_add_sub_imm = constant != 0 and
            (constant <= lower.max_small or (constant <= 0xFFF000 and (constant & 0xFFF) == 0));
        if ((instr.kind == .add or subtrahend) and is_add_sub_imm) {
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
    if (sameVal(a, b_val)) switch (instr.kind) {
        .sub, .xor => {
            vs.releaseVal(a);
            vs.releaseVal(b_val);
            return vs.pushConst(0);
        },
        .and_, .or_ => {
            vs.releaseVal(b_val);
            try vs.push(a);
            if (ae.is_bit) vs.markTopBit();
            return;
        },
        else => {},
    };
    if (instr.kind == .mul and (ae.is_bit or be.is_bit)) {
        try emitMulByBit(cg, if (ae.is_bit) a else b_val, if (ae.is_bit) b_val else a);
        if (ae.is_bit and be.is_bit) vs.markTopBit();
        return;
    }
    const la = try vs.toRegs(a);
    const lb = try vs.toRegs(b_val);
    if (instr.kind == .mul and la[1] != vstack.zr and la[2] != vstack.zr and la[3] != vstack.zr and
        lb[1] != vstack.zr and lb[2] != vstack.zr and lb[3] != vstack.zr)
    {
        const out = try vs.alloc4();
        const slow = try cg.newLabel();
        const done = try cg.newLabel();
        // Signed 64x64 -> 128 sign-extended fast path: exact for every
        // (a, b) in [INT64_MIN, INT64_MAX]^2 (covers both signed fixed-point
        // weights and unsigned values < 2^63 in one 4-instruction path).
        // Chaining both operands through `ccmp` collapses two conditional
        // branches into one BTB/predictor entry (`asrImm` preserves NZCV).
        try cg.e.asrImm(vstack.T.a, la[0], 63);
        try cg.e.cmp(la[1], vstack.T.a);
        if (la[2] != la[1]) try cg.e.ccmp(la[2], vstack.T.a, 0, .eq);
        if (la[3] != la[1]) try cg.e.ccmp(la[3], vstack.T.a, 0, .eq);
        try cg.e.asrImm(vstack.T.b, lb[0], 63);
        try cg.e.ccmp(lb[1], vstack.T.b, 0, .eq);
        if (lb[2] != lb[1]) try cg.e.ccmp(lb[2], vstack.T.b, 0, .eq);
        if (lb[3] != lb[1]) try cg.e.ccmp(lb[3], vstack.T.b, 0, .eq);
        try cg.bcond(.ne, slow);
        try cg.e.mul(out[0], la[0], lb[0]);
        try cg.e.smulh(out[1], la[0], lb[0]);
        try cg.e.asrImm(out[2], out[1], 63);
        try cg.e.mov(out[3], out[2]);
        cg.bind(done);
        try cg.mul_slows.append(cg.allocator, .{ .entry = slow, .done = done, .a = la, .b = lb, .out = out });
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

/// Out-of-line cold stub for wide MUL(reg256, reg256): handles 1x4, 4x1,
/// 2x2 (u128 x u128), and full 4x4 without bloating hot loop bodies.
pub fn emitMulSlow(cg: *Codegen, m: codegen.MulSlow) Error!void {
    const e = &cg.e;
    cg.bind(m.entry);
    const try_b_narrow = try cg.newLabel();
    const try_2x2 = try cg.newLabel();
    const full = try cg.newLabel();
    // 1x4 when a fits in u64.
    try e.orr(vstack.T.a, m.a[1], m.a[2]);
    try e.orr(vstack.T.a, vstack.T.a, m.a[3]);
    try cg.cbnz(vstack.T.a, try_b_narrow);
    try lower.mul1x4Into(&cg.vs, m.out, m.a[0], m.b);
    try cg.b(m.done);
    // 4x1 when b fits in u64.
    cg.bind(try_b_narrow);
    try e.orr(vstack.T.b, m.b[1], m.b[2]);
    try e.orr(vstack.T.b, vstack.T.b, m.b[3]);
    try cg.cbnz(vstack.T.b, try_2x2);
    try lower.mul1x4Into(&cg.vs, m.out, m.b[0], m.a);
    try cg.b(m.done);
    // 2x2 when both operands fit in u128 (DeFi Q96/Q128 & 18-decimal amounts).
    cg.bind(try_2x2);
    try e.orr(vstack.T.a, m.a[2], m.a[3]);
    try e.orr(vstack.T.b, m.b[2], m.b[3]);
    try e.orr(vstack.T.a, vstack.T.a, vstack.T.b);
    try cg.cbnz(vstack.T.a, full);
    try lower.mul2x2Into(&cg.vs, m.out, m.a, m.b);
    try cg.b(m.done);
    // Full 4x4 fallback.
    cg.bind(full);
    try lower.mulInto(&cg.vs, m.out, m.a, m.b);
    try cg.b(m.done);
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

/// SHL, SHR and SAR: constant shifts are inline; dynamic shifts use inline
/// 64-bit / <64 fast paths with the binary slow stub for wide shifts >= 64.
pub fn emitShift(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const shift = vs.peek(0) orelse return error.UnsupportedOpcode;
    if (shift != .const_u256) return arm64_fast.emitDynamicShift(cg, instr);
    _ = try cg.popVal();
    const value = try cg.popVal();
    if (value == .const_u256) {
        const folded = lower.fold(instr.op, shift.const_u256, value.const_u256) orelse return error.UnsupportedOpcode;
        return vs.pushConst(folded);
    }
    if (instr.op == 0x1D) {
        const limbs = try vs.toRegs(value);
        const out = try lower.sarConst(vs, limbs, shift.const_u256);
        vs.release(limbs);
        return vs.pushLimbs(out);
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
    if (instr.op == 0x1C and amount == 255) vs.markTopBit();
}

/// SIGNEXTEND(byte_index, value): constant byte index is inline (0..30), dynamic
/// byte index uses inline `< 8` / `>= 31` fast paths with binary slow stub.
pub fn emitSignExtend(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const idx = vs.peek(0) orelse return error.UnsupportedOpcode;
    if (idx != .const_u256) return arm64_fast.emitDynamicSignExtend(cg, instr);
    _ = try cg.popVal();
    const value = try cg.popVal();
    if (value == .const_u256) {
        const folded = lower.fold(0x0B, idx.const_u256, value.const_u256) orelse return error.UnsupportedOpcode;
        return vs.pushConst(folded);
    }
    if (idx.const_u256 >= 31) {
        return vs.push(value);
    }
    const limbs = try vs.toRegs(value);
    const out = try lower.signExtendConst(vs, limbs, @intCast(idx.const_u256));
    vs.release(limbs);
    try vs.pushLimbs(out);
}

fn expByteLen(e: u256) u64 {
    if (e == 0) return 0;
    return (@as(u64, 256 - @clz(e)) + 7) >> 3;
}

fn powMod256(base_in: u256, exp_in: u256) u256 {
    var result: u256 = 1;
    var base: u256 = base_in;
    var exp: u256 = exp_in;
    while (exp != 0) : (exp >>= 1) {
        if ((exp & 1) != 0) result *%= base;
        base *%= base;
    }
    return result;
}

/// EXP(base, exponent): folds constant exponents (const^const, x^0, x^1, x^2)
/// with exact EIP-160 dynamic byte gas; falls back to the helper otherwise.
pub fn emitExp(cg: *Codegen, instr: Instr) Error!void {
    const vs = &cg.vs;
    const base_peek = vs.peek(0) orelse return error.UnsupportedOpcode;
    const exp_peek = vs.peek(1) orelse return error.UnsupportedOpcode;
    if (exp_peek == .const_u256) {
        const exp = exp_peek.const_u256;
        const dyn_gas: u64 = expByteLen(exp) * @as(u64, cg.exp_byte_gas);
        if (base_peek == .const_u256) {
            _ = try cg.popVal();
            _ = try cg.popVal();
            try cg.chargeGas(dyn_gas);
            return vs.pushConst(powMod256(base_peek.const_u256, exp));
        }
        if (exp == 0) {
            const base = try cg.popVal();
            _ = try cg.popVal();
            vs.releaseVal(base);
            return vs.pushConst(1);
        }
        if (exp == 1) {
            const base = try cg.popVal();
            _ = try cg.popVal();
            try cg.chargeGas(dyn_gas);
            return vs.push(base);
        }
        if (exp == 2) {
            const base = try cg.popVal();
            _ = try cg.popVal();
            try cg.chargeGas(dyn_gas);
            const la = try vs.toRegs(base);
            const out = try lower.mul(vs, la, la);
            vs.release(la);
            return vs.pushLimbs(out);
        }
    } else if (base_peek == .const_u256) {
        if (try arm64_fast.tryEmitExpPow2(cg, base_peek.const_u256, exp_peek)) return;
    }
    return cg.ctxCall(instr.shape().helper, cg.exp_byte_gas, 2, 1);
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
        if (instr.kind != .push or cg.isParamPush(instr.pc) or instr.next() >= end_pc) return null;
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
    // Fast paths for comparing against a small constant (< 4096) without allocating a register.
    if (!unary and (a == .const_u256 or b_val == .const_u256)) {
        const a_const = a == .const_u256;
        const c = if (a_const) a.const_u256 else b_val.const_u256;
        const other = if (a_const) b_val else a;
        // Unsigned comparisons with 0: LT(x, 0) / GT(0, x) are always 0;
        // GT(x, 0) / LT(0, x) are x != 0.
        if (c == 0 and ((instr.kind == .lt and !a_const) or (instr.kind == .gt and a_const))) {
            vs.releaseVal(other);
            try vs.pushConst(0);
            vs.markTopBit();
            return instr.next();
        }
        if (c == 0 and ((instr.kind == .gt and !a_const) or (instr.kind == .lt and a_const))) {
            const lo = try vs.toRegs(other);
            const fused_opt = fusedBranch(cg, instr.next(), end_pc);
            if (fused_opt) |fused| {
                if (vs.len() <= codegen.max_edge_window) {
                    const combined = try fast_paths.orLimbs(cg, &lo);
                    vs.release(lo);
                    try cg.branchZero(combined, fused.inverted, fused.target);
                    return fused.next_pc;
                }
            }
            try lower.testZero(vs, lo);
            vs.release(lo);
            if (fused_opt) |fused| {
                try cg.branchTo(if (fused.inverted) .eq else .ne, fused.target);
                return fused.next_pc;
            }
            try vs.pushLimbs(try lower.boolean(vs, .ne));
            vs.markTopBit();
            return instr.next();
        }
        // Signed sign-bit checks: SLT(x, 0) / SGT(0, x) -> x < 0 (top bit set);
        // SGT(x, -1) / SLT(-1, x) -> x >= 0 (top bit clear).
        const is_neg_check = (c == 0 and ((instr.kind == .slt and !a_const) or (instr.kind == .sgt and a_const)));
        const is_nonneg_check = (c == std.math.maxInt(u256) and
            ((instr.kind == .sgt and !a_const) or (instr.kind == .slt and a_const)));
        if (is_neg_check or is_nonneg_check) {
            if (other.isNarrow()) {
                vs.releaseVal(other);
                try vs.pushConst(if (is_nonneg_check) 1 else 0);
                vs.markTopBit();
                return instr.next();
            }
            const lo = try vs.toRegs(other);
            const cond: a64.Cond = if (is_neg_check) .lt else .ge;
            try cg.e.cmp(lo[3], vstack.zr);
            vs.release(lo);
            if (fusedBranch(cg, instr.next(), end_pc)) |fused| {
                try cg.branchTo(if (fused.inverted) cond.invert() else cond, fused.target);
                return fused.next_pc;
            }
            try vs.pushLimbs(try lower.boolean(vs, cond));
            vs.markTopBit();
            return instr.next();
        }
        if (instr.kind == .eq and c == 0) {
            const lo = try vs.toRegs(other);
            const fused_opt = fusedBranch(cg, instr.next(), end_pc);
            if (fused_opt) |fused| {
                if (vs.len() <= codegen.max_edge_window) {
                    const combined = try fast_paths.orLimbs(cg, &lo);
                    vs.release(lo);
                    try cg.branchZero(combined, !fused.inverted, fused.target);
                    return fused.next_pc;
                }
            }
            try lower.testZero(vs, lo);
            vs.release(lo);
            if (fused_opt) |fused| {
                try cg.branchTo(if (fused.inverted) .ne else .eq, fused.target);
                return fused.next_pc;
            }
            try vs.pushLimbs(try lower.boolean(vs, .eq));
            vs.markTopBit();
            return instr.next();
        }
        // Wide EQ(x, small_const < 4096) without materializing the constant into a register.
        if (instr.kind == .eq and c < 4096 and !other.isNarrow()) {
            const lo = try vs.toRegs(other);
            if (lo[0] == vstack.zr) {
                // c > 0 (c == 0 handled above), while low 64 bits of `other` are statically 0.
                vs.release(lo);
                try vs.pushConst(0);
                vs.markTopBit();
                return instr.next();
            }
            try cg.e.cmpImm(lo[0], @intCast(c));
            for (1..4) |k| {
                if (lo[k] != vstack.zr) try cg.e.ccmp(lo[k], vstack.zr, 0, .eq);
            }
            vs.release(lo);
            if (fusedBranch(cg, instr.next(), end_pc)) |fused| {
                try cg.branchTo(if (fused.inverted) .ne else .eq, fused.target);
                return fused.next_pc;
            }
            try vs.pushLimbs(try lower.boolean(vs, .eq));
            vs.markTopBit();
            return instr.next();
        }
        const imm_cond: ?a64.Cond = switch (instr.kind) {
            .eq => .eq,
            .lt => if (a_const) .hi else .lo, // c < other <=> other > c (.hi); other < c (.lo)
            .gt => if (a_const) .lo else .hi, // c > other <=> other < c (.lo); other > c (.hi)
            else => null,
        };
        if (c < 4096 and other.isNarrow()) if (imm_cond) |cond| {
            const lo = try vs.toRegs(other);
            try cg.e.cmpImm(lo[0], @intCast(c));
            vs.release(lo);
            if (fusedBranch(cg, instr.next(), end_pc)) |fused| {
                try cg.branchTo(if (fused.inverted) cond.invert() else cond, fused.target);
                return fused.next_pc;
            }
            try vs.pushLimbs(try lower.boolean(vs, cond));
            vs.markTopBit();
            return instr.next();
        };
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
    vs.markTopBit();
    return instr.next();
}

/// Helpers that read and write the flushed stack slots in place and
/// cannot fail.
pub fn pureHelper(cg: *Codegen, instr: Instr) Error!void {
    const e = &cg.e;
    const shape = instr.shape();
    try cg.vs.flush();
    cg.checked_growth = 0;
    cg.checked_items = 0;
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
