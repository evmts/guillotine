//! x86-64 fast-path specializations for register-resident shifts, modular
//! arithmetic (ADDMOD/MULMOD), power-of-two EXP, fused AND+JUMPI branches,
//! and bottom-64 masked MLOAD/CALLDATALOAD projections.

const std = @import("std");
const x86 = @import("x86_64_emitter.zig");
const analysis = @import("analysis.zig");
const codegen = @import("x86_64_codegen.zig");
const lower = @import("x86_64_lower.zig");
const ops = @import("ops.zig");
const arm64_fast = @import("arm64_fast.zig");

const Codegen = codegen.Codegen;
const Error = codegen.Error;
const Instr = analysis.Instr;
const Reg = x86.Reg;
const R = lower.R;

/// Whole-limb constant shift (64, 128, 192) on `.reg256` with zero instructions.
pub fn tryShiftReg256WholeLimbs(st: *lower.Stack, op: u8, shift: u256) Error!bool {
    if (shift != 64 and shift != 128 and shift != 192) return false;
    if (st.slots.items.len < 2 or st.slots.items[st.slots.items.len - 2] != .reg256) return false;
    const words: usize = @intCast(shift / 64);
    const top = try st.popRaw();
    const val = try st.popRaw();
    const src = val.reg256;
    if (op == 0x1D and src[3] != null) {
        try st.pushSlotOwned(val);
        try st.pushSlotOwned(top);
        return false;
    }
    var out: lower.RegLimbs = .{ null, null, null, null };
    if (op == 0x1B) {
        for (words..4) |k| {
            out[k] = src[k - words];
            if (out[k]) |r| st.retainReg(r);
        }
    } else {
        for (0..4 - words) |k| {
            out[k] = src[k + words];
            if (out[k]) |r| st.retainReg(r);
        }
    }
    st.releaseSlot(top);
    st.releaseSlot(val);
    if (out[1] == null and out[2] == null and out[3] == null) {
        if (out[0]) |r| {
            try st.pushSlotOwned(.{ .reg64 = r });
        } else {
            try st.pushConst(0);
        }
        return true;
    }
    try st.pushSlotOwned(.{ .reg256 = out });
    return true;
}

/// Register-resident constant `SHL`/`SHR` on `.reg256` for non-multiple-of-64
/// shifts (e.g. Q96 `SHR 96`, bit-packing `SHR 8`/`SHL 8`). Reuses uniquely-owned
/// source limb registers in place without spilling the 256-bit word to memory.
pub fn tryShiftReg256General(st: *lower.Stack, op: u8, shift: u256) Error!bool {
    if (op != 0x1B and op != 0x1C) return false;
    if (shift == 0 or shift >= 256 or (shift % 64) == 0) return false;
    if (st.slots.items.len < 2 or st.slots.items[st.slots.items.len - 2] != .reg256) return false;
    const src_peek = st.slots.items[st.slots.items.len - 2].reg256;
    const w: usize = @intCast(shift / 64);
    const b: u6 = @intCast(shift % 64);
    const inv_b: u6 = @intCast(64 - @as(u7, b));

    var fresh_needed: usize = 0;
    if (op == 0x1C) {
        for (0..4) |d| {
            const lo_reg: ?Reg = if (d + w < 4) src_peek[d + w] else null;
            const hi_reg: ?Reg = if (d + w + 1 < 4) src_peek[d + w + 1] else null;
            if (lo_reg == null and hi_reg == null) continue;
            if (lo_reg == null or st.refs[@backingInt(lo_reg.?)] != 1) fresh_needed += 1;
        }
    } else {
        for (w..4) |d| {
            const hi_reg: ?Reg = src_peek[d - w];
            const lo_reg: ?Reg = if (d > w) src_peek[d - w - 1] else null;
            if (hi_reg == null and lo_reg == null) continue;
            if (hi_reg == null or st.refs[@backingInt(hi_reg.?)] != 1) fresh_needed += 1;
        }
    }
    if (fresh_needed > @popCount(st.free_mask)) return false;

    const e = st.e;
    const top = try st.popRaw();
    const val = try st.popRaw();
    const src = val.reg256;
    var out: lower.RegLimbs = .{ null, null, null, null };

    if (op == 0x1C) {
        for (0..4) |d| {
            const lo_reg: ?Reg = if (d + w < 4) src[d + w] else null;
            const hi_reg: ?Reg = if (d + w + 1 < 4) src[d + w + 1] else null;
            if (lo_reg == null and hi_reg == null) continue;
            const dst: Reg = if (lo_reg != null and st.refs[@backingInt(lo_reg.?)] == 1) blk: {
                st.retainReg(lo_reg.?);
                break :blk lo_reg.?;
            } else st.tryAllocFreeReg().?;
            if (lo_reg != null and hi_reg != null) {
                if (dst != lo_reg.?) try e.movRR(dst, lo_reg.?);
                try e.shrdImm(dst, hi_reg.?, b);
            } else if (lo_reg != null) {
                if (dst != lo_reg.?) try e.movRR(dst, lo_reg.?);
                try e.shrImm(dst, b);
            } else {
                try e.movRR(dst, hi_reg.?);
                try e.shlImm(dst, inv_b);
            }
            out[d] = dst;
        }
    } else {
        var d: usize = 4;
        while (d > w) {
            d -= 1;
            const hi_reg: ?Reg = src[d - w];
            const lo_reg: ?Reg = if (d > w) src[d - w - 1] else null;
            if (hi_reg == null and lo_reg == null) continue;
            const dst: Reg = if (hi_reg != null and st.refs[@backingInt(hi_reg.?)] == 1) blk: {
                st.retainReg(hi_reg.?);
                break :blk hi_reg.?;
            } else st.tryAllocFreeReg().?;
            if (hi_reg != null and lo_reg != null) {
                if (dst != hi_reg.?) try e.movRR(dst, hi_reg.?);
                try e.shldImm(dst, lo_reg.?, b);
            } else if (hi_reg != null) {
                if (dst != hi_reg.?) try e.movRR(dst, hi_reg.?);
                try e.shlImm(dst, b);
            } else {
                try e.movRR(dst, lo_reg.?);
                try e.shrImm(dst, inv_b);
            }
            out[d] = dst;
        }
    }

    st.releaseSlot(top);
    st.releaseSlot(val);
    if (out[1] == null and out[2] == null and out[3] == null) {
        if (out[0]) |r| {
            try st.pushSlotOwned(.{ .reg64 = r });
        } else {
            try st.pushConst(0);
        }
        return true;
    }
    try st.pushSlotOwned(.{ .reg256 = out });
    return true;
}

/// Register-resident, branchless dynamic `SHR`/`SAR` when the shifted value is
/// known 64-bit (`.reg64`, so bit 255 is 0 and `SAR == SHR`).
/// Avoids `spillAllRegs()` and branches via `CMOVcc`, keeping the result in `.reg64`.
pub fn tryNarrowDynShr(cg: *Codegen, op: u8) Error!bool {
    if (op != 0x1C and op != 0x1D) return false;
    const st = &cg.st;
    if (st.slots.items.len < 2) return false;
    const val_peek = st.slots.items[st.slots.items.len - 2];
    if (val_peek != .reg64) return false;
    const e = &cg.e;
    const reuse = st.refs[@backingInt(val_peek.reg64)] == 1;
    const out: Reg = if (reuse) blk: {
        st.retainReg(val_peek.reg64);
        break :blk val_peek.reg64;
    } else try st.allocReg();
    const top = try st.popRaw();
    const val = try st.popRaw();
    try lower.loadLimb(e, out, val, 0);
    try lower.loadLimb(e, .rcx, top, 0);
    try e.shrCl(out);
    if (!top.isNarrow()) {
        try lower.loadLimb(e, .rax, top, 1);
        try lower.aluLimb(e, .@"or", .rax, top, 2);
        try lower.aluLimb(e, .@"or", .rax, top, 3);
        try e.movImm(.rdx, 0);
        try e.testRR(.rax, .rax);
        try e.cmov(.ne, out, .rdx);
    } else {
        try e.movImm(.rdx, 0);
    }
    try e.aluRI(.cmp, .rcx, 64);
    try e.cmov(.ae, out, .rdx);
    st.releaseSlot(top);
    st.releaseSlot(val);
    try st.pushSlotOwned(.{ .reg64 = out });
    return true;
}

/// Applies `mask` (1..maxInt(u64)) in-place to 64-bit register `reg`. Clobbers `.rdx`.
pub fn applyMask64(e: *x86.Emitter, reg: Reg, mask: u64) Error!void {
    if (mask == std.math.maxInt(u64)) return;
    if (lower.simm32(mask)) |imm| {
        try e.aluRI(.@"and", reg, imm);
        return;
    }
    try e.movImm(R.tmp, mask);
    try e.aluRR(.@"and", reg, R.tmp);
}

/// Fused `MLOAD/CALLDATALOAD; PUSH (1..u64::MAX); AND`.
pub fn loadWordMasked(cg: *Codegen, which: lower.WordLoad, helper: u16, mask: u64) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const memory = which == .mload;
    const off_op = try st.operand(0);
    const r0: ?Reg = st.tryAllocFreeReg();
    const keep_len = st.slots.items.len - 1;
    const dest: i32 = if (r0 != null) 0 else if (off_op == .mem and !st.isUsedBelow(keep_len, off_op.mem))
        off_op.mem
    else
        try st.allocDisp(keep_len, st.disp(0), null, null);
    const checked = memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32) and
        @as(u64, @intCast(off_op.constant)) + 32 <= cg.known_mem_bound;
    const slow: ?codegen.Label = if (checked) null else try cg.newLabel();
    const done: ?codegen.Label = if (checked) null else try cg.newLabel();
    if (slow) |s| {
        const len_f = if (memory) lower.ctxOffset("memory_len") else lower.ctxOffset("calldata_len");
        try lower.boundRange(cg, off_op, 32, s, len_f);
    }
    const ptr_f = if (memory) lower.ctxOffset("memory_ptr") else lower.ctxOffset("calldata_ptr");
    const disp = try lower.addressForMem(cg, off_op, 32, ptr_f, slow != null and off_op != .constant);
    const dst_reg: Reg = r0 orelse .rcx;
    if (cg.use_movbe) {
        try e.movbeLoad(dst_reg, .rax, disp + 24);
    } else {
        try e.load(dst_reg, .rax, disp + 24);
        try e.bswap(dst_reg);
    }
    try applyMask64(e, dst_reg, mask);
    if (r0 == null) {
        try e.store(R.sp, dest, dst_reg);
        for (1..4) |limb| try e.storeImm32(R.sp, lower.limbDisp(dest, limb), 0);
    }
    if (slow) |s| {
        cg.bind(done.?);
        try cg.addMemSlowStub(.{
            .entry = s,
            .done = done.?,
            .kind = if (memory) .mload else .calldataload,
            .helper = helper,
            .off_op = off_op,
            .val_op = .{ .constant = 0 },
            .dest = dest,
            .rem_gas = if (memory) cg.seg_remaining_gas else 0,
            .post_mask = .{ .mask = mask, .dest_r0 = r0 },
        });
        if (memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32)) {
            const end32 = (@as(u64, @intCast(off_op.constant)) + 32 + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    try st.drop(1);
    if (r0) |lo| {
        try st.pushSlotOwned(.{ .reg64 = lo });
        if (mask == 1) st.markTopBit();
        return;
    }
    try st.pushMemAt(dest);
    if (mask == 1) st.markTopBit();
}

/// Fuses `MLOAD/CALLDATALOAD; ADD/AND/OR/XOR` directly into a uniquely-owned
/// 4-limb `.reg256` accumulator sitting below the offset on the virtual stack.
/// Eliminates all stack stores/reloads even when `carry = 2` leaves zero free GPRs.
pub fn tryLoadWordFusedAccum(
    cg: *Codegen,
    which: lower.WordLoad,
    helper: u16,
    op: codegen.AccumOp,
) Error!bool {
    const st = &cg.st;
    if (st.slots.items.len < 2) return false;
    const acc_slot = st.slots.items[st.slots.items.len - 2];
    if (acc_slot != .reg256) return false;
    var acc_regs: [4]Reg = undefined;
    for (acc_slot.reg256, 0..) |mr, i| {
        const r = mr orelse return false;
        if (st.refs[@backingInt(r)] != 1) return false;
        acc_regs[i] = r;
    }

    const e = &cg.e;
    const memory = which == .mload;
    const off_op = try st.operand(0);
    const checked = memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32) and
        @as(u64, @intCast(off_op.constant)) + 32 <= cg.known_mem_bound;
    const slow: ?codegen.Label = if (checked) null else try cg.newLabel();
    const done: ?codegen.Label = if (checked) null else try cg.newLabel();
    const do_load: ?codegen.Label = if (!checked and memory) try cg.newLabel() else null;
    if (slow) |s| {
        const len_f = if (memory) lower.ctxOffset("memory_len") else lower.ctxOffset("calldata_len");
        try lower.boundRange(cg, off_op, 32, s, len_f);
    }
    if (do_load) |lbl| cg.bind(lbl);
    const ptr_f = if (memory) lower.ctxOffset("memory_ptr") else lower.ctxOffset("calldata_ptr");
    const disp = try lower.addressForMem(cg, off_op, 32, ptr_f, slow != null and do_load == null and off_op != .constant);
    for (0..4) |limb| {
        const be_offset: i32 = disp + @as(i32, @intCast(8 * (3 - limb)));
        if (cg.use_movbe) {
            try e.movbeLoad(.rcx, .rax, be_offset);
        } else {
            try e.load(.rcx, .rax, be_offset);
            try e.bswap(.rcx);
        }
        switch (op) {
            .add => try e.aluRR(if (limb == 0) .add else .adc, acc_regs[limb], .rcx),
            .@"and" => try e.aluRR(.@"and", acc_regs[limb], .rcx),
            .@"or" => try e.aluRR(.@"or", acc_regs[limb], .rcx),
            .xor => try e.aluRR(.xor, acc_regs[limb], .rcx),
        }
    }
    if (slow) |s| {
        cg.bind(done.?);
        try cg.addMemSlowStub(.{
            .entry = s,
            .done = done.?,
            .kind = if (memory) .mload else .calldataload,
            .helper = helper,
            .off_op = off_op,
            .val_op = .{ .constant = 0 },
            .dest = 0,
            .rem_gas = if (memory) cg.seg_remaining_gas else 0,
            .rejoin_op = do_load,
            .post_accum = .{ .op = op, .acc_regs = acc_regs },
        });
        if (memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32)) {
            const end32 = (@as(u64, @intCast(off_op.constant)) + 32 + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    // Pop offset; `acc_slot` stays at the top of the virtual stack updated in place.
    try st.drop(1);
    if (op != .@"and") st.setBitAt(st.slots.items.len - 1, false);
    return true;
}

fn jumpStaticTarget(cg: *Codegen, target_pc: u256) Error!void {
    const res = cg.resolveStaticTarget(target_pc);
    if (res.carry > 0) {
        try cg.st.transferCarry(res.carry);
    } else {
        try cg.st.flush();
        try cg.st.sync();
    }
    try cg.jmp(res.label);
}

/// Fuses `AND(x, const_mask); ISZERO*; PUSH target; JUMPI` into a single masked zero test.
pub fn tryFusedAndBranch(cg: *Codegen, instr: Instr, end_pc: u32) Error!?u32 {
    const st = &cg.st;
    const top = try st.operand(0);
    const second = try st.operand(1);
    if (top != .constant and second != .constant) return null;
    var inverted = false;
    var pc = instr.next();
    while (pc < end_pc) {
        const next = Instr.decode(cg.code, cg.kinds, pc);
        if (next.kind != .iszero) break;
        inverted = !inverted;
        pc = next.next();
    }
    if (pc >= end_pc) return null;
    const push = Instr.decode(cg.code, cg.kinds, pc);
    if (push.kind != .push or cg.isParamPush(push.pc) or push.next() >= end_pc) return null;
    const jump = Instr.decode(cg.code, cg.kinds, push.next());
    if (jump.kind != .jumpi) return null;

    const mask = if (top == .constant) top.constant else second.constant;
    const other = if (top == .constant) second else top;
    const target_pc = push.immediate(cg.code);
    if (other == .constant or mask == 0) {
        const nz = (if (other == .constant) other.constant & mask else 0) != 0;
        try st.drop(2);
        if (nz != inverted) try jumpStaticTarget(cg, target_pc);
        return jump.next();
    }
    const e = &cg.e;
    var started = false;
    for (0..4) |limb| {
        const bits = lower.limbOf(mask, limb);
        if (bits == 0) continue;
        if (other == .reg64 and limb > 0) continue;
        if (other == .reg256 and other.reg256[limb] == null) continue;
        const dst: Reg = if (!started) .rax else .rcx;
        try lower.loadLimb(e, dst, other, limb);
        if (bits != std.math.maxInt(u64)) try applyMask64(e, dst, bits);
        if (!started) {
            started = true;
        } else {
            try e.aluRR(.@"or", .rax, .rcx);
        }
    }
    try st.drop(2);
    if (!started) {
        if (inverted) try jumpStaticTarget(cg, target_pc);
        return jump.next();
    }
    try e.testRR(.rax, .rax);
    try cg.emitCondBranch(if (inverted) .e else .ne, target_pc);
    return jump.next();
}

/// Exact narrow 64-bit `ADDMOD(a, b, m)`: allocates `out` before popping so
/// spilling cannot clobber any operand's `.mem` slot, and loads `b` into `out`
/// before zeroing `.rdx` so wide immediates never clobber `.rdx` or CF.
fn emitNarrowAddMod(cg: *Codegen) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const out = try st.allocReg();
    const a = try st.popRaw();
    const b = try st.popRaw();
    const m = try st.popRaw();
    const zero_lbl = try cg.newLabel();
    const done = try cg.newLabel();
    try lower.loadLimb(e, .rcx, m, 0);
    if (m != .constant) {
        try e.aluRI(.cmp, .rcx, 1);
        try cg.jcc(.be, zero_lbl);
    }
    try lower.loadLimb(e, .rax, a, 0);
    try lower.loadLimb(e, out, b, 0);
    try e.movImm(.rdx, 0);
    try e.aluRR(.add, .rax, out);
    try e.aluRI(.adc, .rdx, 0);
    try e.div(.rcx);
    try e.movRR(out, .rdx);
    if (m != .constant) {
        try cg.jmp(done);
        cg.bind(zero_lbl);
        try e.movImm(out, 0);
        cg.bind(done);
    }
    st.releaseSlot(a);
    st.releaseSlot(b);
    st.releaseSlot(m);
    try st.pushSlotOwned(.{ .reg64 = out });
}

/// Exact narrow 64-bit `MULMOD(a, b, m)`: `rdx:rax = a * b`. When `rdx < m`,
/// a single `div` computes `(a * b) % m`; otherwise reduces `rdx % m` first.
fn emitNarrowMulMod(cg: *Codegen) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const out = try st.allocReg();
    const a = try st.popRaw();
    const b = try st.popRaw();
    const m = try st.popRaw();
    const zero_lbl = try cg.newLabel();
    const one_div = try cg.newLabel();
    const done = try cg.newLabel();
    try lower.loadLimb(e, .rcx, m, 0);
    if (m != .constant) {
        try e.aluRI(.cmp, .rcx, 1);
        try cg.jcc(.be, zero_lbl);
    }
    try lower.loadLimb(e, .rax, a, 0);
    try lower.loadLimb(e, .rdx, b, 0);
    try e.mul(.rdx);
    try e.aluRR(.cmp, .rdx, .rcx);
    try cg.jcc(.b, one_div);
    try e.movRR(out, .rax);
    try e.movRR(.rax, .rdx);
    try e.movImm(.rdx, 0);
    try e.div(.rcx);
    try e.movRR(.rax, out);
    cg.bind(one_div);
    try e.div(.rcx);
    try e.movRR(out, .rdx);
    if (m != .constant) {
        try cg.jmp(done);
        cg.bind(zero_lbl);
        try e.movImm(out, 0);
        cg.bind(done);
    }
    st.releaseSlot(a);
    st.releaseSlot(b);
    st.releaseSlot(m);
    try st.pushSlotOwned(.{ .reg64 = out });
}

/// `ADDMOD` (0x08) and `MULMOD` (0x09) specialization before the ternary helper.
pub fn emitTernaryMod(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const is_mul = instr.op == 0x09;
    const a_peek = try st.operand(0);
    const b_peek = try st.operand(1);
    const m_peek = try st.operand(2);
    if (m_peek == .constant) {
        const m = m_peek.constant;
        if (m <= 1) {
            try st.drop(3);
            return st.pushConst(0);
        }
        if (a_peek == .constant and b_peek == .constant) {
            try st.drop(3);
            const res = if (is_mul)
                arm64_fast.foldMulMod(a_peek.constant, b_peek.constant, m)
            else
                arm64_fast.foldAddMod(a_peek.constant, b_peek.constant, m);
            return st.pushConst(res);
        }
        if (ops.powerOfTwo(m)) |_| {
            const a = try st.popRaw();
            const b = try st.popRaw();
            try st.drop(1);
            try st.pushSlotOwned(b);
            try st.pushSlotOwned(a);
            if (is_mul) try lower.mul(cg) else try lower.binaryCg(cg, 0x01);
            try st.pushConst(m - 1);
            return lower.binaryCg(cg, 0x16);
        }
    }
    if (is_mul and ((a_peek == .constant and a_peek.constant == 0) or
        (b_peek == .constant and b_peek.constant == 0)))
    {
        try st.drop(3);
        return st.pushConst(0);
    }
    if (a_peek.isNarrow() and b_peek.isNarrow() and m_peek.isNarrow()) {
        if (is_mul) return emitNarrowMulMod(cg);
        return emitNarrowAddMod(cg);
    }
    return lower.pureHelper(cg, instr);
}

/// Inline `EXP(2^k, dynamic_e)` (`1 <= k <= 255`, narrow `e`) with exact EIP-160 dynamic gas.
pub fn tryEmitExpPow2(cg: *Codegen, base_val: u256) Error!bool {
    const k = ops.powerOfTwo(base_val) orelse return false;
    if (k == 0) return false;
    const st = &cg.st;
    const exp_peek = try st.operand(1);
    if (!exp_peek.isNarrow()) return false;
    const e = &cg.e;
    const base_slot = try st.popRaw();
    const exp_slot = try st.popRaw();
    st.releaseSlot(base_slot);
    const keep_len = st.slots.items.len;
    const dest = if (exp_slot == .mem and !st.isUsedBelow(keep_len, exp_slot.mem))
        exp_slot.mem
    else
        try st.allocDisp(keep_len, st.disp(-1), null, null);
    const zero_exp = try cg.newLabel();
    const done = try cg.newLabel();

    try lower.loadLimb(e, .rcx, exp_slot, 0);
    try e.testRR(.rcx, .rcx);
    try cg.jcc(.e, zero_exp);
    try e.bsr(.rax, .rcx);
    try e.shrImm(.rax, 3);
    try e.aluRI(.add, .rax, 1);
    try e.movImm(.rdx, cg.exp_byte_gas);
    try e.imulRR(.rax, .rdx);
    try e.aluRR(.sub, R.gas, .rax);
    try cg.jcc(.l, Codegen.exit_oog);

    for (0..4) |limb| try e.storeImm32(R.sp, lower.limbDisp(dest, limb), 0);
    const max_e: i32 = @intCast(255 / @as(u32, k));
    try e.aluRI(.cmp, .rcx, max_e);
    try cg.jcc(.a, done);
    if (k != 1) {
        if ((k & (k - 1)) == 0) {
            try e.shlImm(.rcx, @intCast(@ctz(k)));
        } else {
            try e.movImm(.rdx, k);
            try e.imulRR(.rcx, .rdx);
        }
    }
    try e.movImm(.rax, 1);
    try e.shlCl(.rax);
    try e.shrImm(.rcx, 6);
    try e.lea(.rdx, R.sp, dest);
    try e.shlImm(.rcx, 3);
    try e.aluRR(.add, .rdx, .rcx);
    try e.store(.rdx, 0, .rax);
    try cg.jmp(done);

    cg.bind(zero_exp);
    try e.storeImm32(R.sp, dest, 1);
    for (1..4) |limb| try e.storeImm32(R.sp, lower.limbDisp(dest, limb), 0);

    cg.bind(done);
    st.releaseSlot(exp_slot);
    try st.pushMemAt(dest);
    return true;
}

test "x86_64_fast whole-limb shift on reg256 emits zero bytes" {
    const allocator = std.testing.allocator;
    var e = x86.Emitter.init(allocator);
    defer e.deinit();
    var st = lower.Stack{ .e = &e, .allocator = allocator };
    defer st.deinit();
    try st.begin(0, 8);
    const r0 = st.tryAllocFreeReg().?;
    const r1 = st.tryAllocFreeReg().?;
    try st.pushSlotOwned(.{ .reg256 = .{ r0, r1, null, null } });
    try st.pushConst(64);
    try std.testing.expect(try tryShiftReg256WholeLimbs(&st, 0x1C, 64));
    try std.testing.expectEqual(@as(usize, 0), e.bytes().len);
    const top = try st.operand(0);
    try std.testing.expectEqual(lower.Slot{ .reg64 = r1 }, top);
}
