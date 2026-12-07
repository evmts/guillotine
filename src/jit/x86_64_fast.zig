//! x86-64 fast-path specializations for register-resident shifts, modular
//! arithmetic (ADDMOD/MULMOD), power-of-two EXP, fused AND+JUMPI branches,
//! and bottom-64 masked MLOAD/CALLDATALOAD projections.

const std = @import("std");
const root = @import("root.zig");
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

const TAbi = root.TransientCacheEntryAbi;
const WAbi = root.WarmSlotEntryAbi;
const warm_storage_gas: i32 = 100;
const sstore_sentry_gas: i32 = 2300;
const warm_flags_writable_dirty: i32 = 0x00010101;

fn cmpKeyAndAddr(
    cg: *Codegen,
    key_op: lower.Operand,
    comptime key_off: i32,
    comptime addr_off: i32,
    slow: codegen.Label,
) Error!void {
    const e = &cg.e;
    if (key_op.isNarrow()) {
        try lower.loadLimb(e, .rdx, key_op, 0);
        try e.aluRM(.xor, .rdx, .rcx, key_off);
        try e.aluRR(.@"or", .rax, .rdx);
        try e.aluRM(.@"or", .rax, .rcx, key_off + 8);
        try e.aluRM(.@"or", .rax, .rcx, key_off + 16);
        try e.aluRM(.@"or", .rax, .rcx, key_off + 24);
    } else {
        for (0..4) |limb| {
            try lower.loadLimb(e, .rdx, key_op, limb);
            try e.aluRM(.xor, .rdx, .rcx, key_off + @as(i32, @intCast(8 * limb)));
            try e.aluRR(.@"or", .rax, .rdx);
        }
    }
    try e.load(.rdx, .rcx, addr_off);
    try e.aluRM(.xor, .rdx, R.ctx, lower.ctxOffset("raw_addr_lo"));
    try e.aluRR(.@"or", .rax, .rdx);
    try e.load(.rdx, .rcx, addr_off + 8);
    try e.aluRM(.xor, .rdx, R.ctx, lower.ctxOffset("raw_addr_mid"));
    try e.aluRR(.@"or", .rax, .rdx);
    try e.load32(.rdx, .rcx, addr_off + 16);
    try e.aluRM(.xor, .rdx, R.ctx, lower.ctxOffset("raw_addr_hi"));
    try e.aluRR(.@"or", .rax, .rdx);
    try e.testRR(.rax, .rax);
    try cg.jcc(.ne, slow);
}

fn computeTransientEntry(cg: *Codegen, key_op: lower.Operand, slow: codegen.Label) Error!void {
    const e = &cg.e;
    try e.load(.rcx, R.ctx, lower.ctxOffset("transient_cache"));
    try e.testRR(.rcx, .rcx);
    try cg.jcc(.e, slow);
    try lower.loadLimb(e, .rax, key_op, 0);
    if (!key_op.isNarrow()) {
        try lower.loadLimb(e, .rdx, key_op, 3);
        try e.aluRR(.xor, .rax, .rdx);
    }
    try e.loadByteZero(.rdx, R.ctx, lower.ctxOffset("raw_addr_hi") + 3);
    try e.aluRR(.xor, .rax, .rdx);
    try e.aluRI(.@"and", .rax, 15);
    // Entry stride is 80 bytes: (idx << 6) + (idx << 4).
    comptime if (@sizeOf(TAbi) != 80) @compileError("expected 80-byte TransientCacheEntryAbi");
    try e.movRR(.rdx, .rax);
    try e.shlImm(.rax, 6);
    try e.shlImm(.rdx, 4);
    try e.aluRR(.add, .rax, .rdx);
    try e.aluRR(.add, .rcx, .rax);
}

fn computeWarmEntry(cg: *Codegen, key_op: lower.Operand, slow: codegen.Label) Error!void {
    const e = &cg.e;
    try e.load(.rcx, R.ctx, lower.ctxOffset("warm_slots"));
    try e.testRR(.rcx, .rcx);
    try cg.jcc(.e, slow);
    try lower.loadLimb(e, .rax, key_op, 0);
    if (!key_op.isNarrow()) {
        try lower.loadLimb(e, .rdx, key_op, 1);
        try e.shlImm(.rdx, 1);
        try e.aluRR(.add, .rax, .rdx);
        try lower.loadLimb(e, .rdx, key_op, 2);
        try e.shlImm(.rdx, 2);
        try e.aluRR(.add, .rax, .rdx);
        try lower.loadLimb(e, .rdx, key_op, 3);
        try e.shlImm(.rdx, 3);
        try e.aluRR(.add, .rax, .rdx);
    }
    try e.aluRM(.xor, .rax, R.ctx, lower.ctxOffset("warm_addr_xor"));
    try e.movImm(.rdx, 0x9e3779b97f4a7c15);
    try e.imulRR(.rax, .rdx);
    try e.shrImm(.rax, 56);
    comptime if (@sizeOf(WAbi) != 128) @compileError("expected 128-byte WarmSlotEntryAbi");
    try e.shlImm(.rax, 7);
    try e.aluRR(.add, .rcx, .rax);
}

fn emitLoad256FromPtrOrZero(
    cg: *Codegen,
    ptr_reg: Reg,
    dest_regs: ?[4]Reg,
    dest: i32,
    done: codegen.Label,
) Error!void {
    const e = &cg.e;
    const zero_lbl = try cg.newLabel();
    try e.testRR(ptr_reg, ptr_reg);
    try cg.jcc(.e, zero_lbl);
    if (dest_regs) |regs| {
        for (regs, 0..) |r, limb| try e.load(r, ptr_reg, @intCast(8 * limb));
    } else {
        try e.movdquLoad(0, ptr_reg, 0);
        try e.movdquLoad(1, ptr_reg, 16);
        try e.movdquStore(R.sp, dest, 0);
        try e.movdquStore(R.sp, dest + 16, 1);
    }
    try cg.jmp(done);
    cg.bind(zero_lbl);
    if (dest_regs) |regs| {
        for (regs) |r| try e.movImm(r, 0);
    } else {
        try e.xorpsRR(0, 0);
        try e.movdquStore(R.sp, dest, 0);
        try e.movdquStore(R.sp, dest + 16, 0);
    }
}

fn allocLoadDest(st: *lower.Stack, key_op: lower.Operand) Error!struct { regs: ?[4]Reg, disp: i32 } {
    const use_regs = @popCount(st.free_mask) >= 4;
    const dest_regs: ?[4]Reg = if (use_regs) blk: {
        var rs: [4]Reg = undefined;
        for (&rs) |*r| r.* = st.tryAllocFreeReg().?;
        break :blk rs;
    } else null;
    const keep_len = st.slots.items.len - 1;
    const dest: i32 = if (use_regs) 0 else if (key_op == .mem and !st.isUsedBelow(keep_len, key_op.mem))
        key_op.mem
    else
        try st.allocDisp(keep_len, st.disp(0), null, null);
    return .{ .regs = dest_regs, .disp = dest };
}

fn finishStorageLoad(
    cg: *Codegen,
    helper: u16,
    key_op: lower.Operand,
    dest_regs: ?[4]Reg,
    dest: i32,
    slow: codegen.Label,
    done: codegen.Label,
) Error!void {
    const st = &cg.st;
    cg.bind(done);
    try cg.addMemSlowStub(.{
        .entry = slow,
        .done = done,
        .kind = .storage_load,
        .helper = helper,
        .off_op = key_op,
        .val_op = .{ .constant = 0 },
        .dest = dest,
        .dest_regs = dest_regs,
    });
    try st.drop(1);
    if (dest_regs) |regs| {
        return st.pushSlotOwned(.{ .reg256 = .{ regs[0], regs[1], regs[2], regs[3] } });
    }
    try st.pushMemAt(dest);
}

/// Inline EIP-1153 `TLOAD` against `Database.transient_cache` without flushing
/// register-allocated stack items; misses go through a register-preserving stub.
pub fn emitInlineTload(cg: *Codegen, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const key_op = try st.operand(0);
    const out = try allocLoadDest(st, key_op);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try e.aluRI(.cmp, R.gas, warm_storage_gas);
    try cg.jcc(.l, slow);
    try computeTransientEntry(cg, key_op, slow);
    try e.load(.rax, R.ctx, lower.ctxOffset("transient_epoch_ptr"));
    try e.load(.rax, .rax, 0);
    try e.aluRM(.xor, .rax, .rcx, @offsetOf(TAbi, "epoch"));
    try cmpKeyAndAddr(cg, key_op, @offsetOf(TAbi, "key_limbs"), @offsetOf(TAbi, "address"), slow);
    try e.aluRI(.sub, R.gas, warm_storage_gas);
    try e.load(.rdx, .rcx, @offsetOf(TAbi, "value_ptr"));
    try emitLoad256FromPtrOrZero(cg, .rdx, out.regs, out.disp, done);
    try finishStorageLoad(cg, helper, key_op, out.regs, out.disp, slow, done);
}

/// Inline EIP-1153 `TSTORE` against `Database.transient_cache` when the slot is
/// already cached in the current snapshot epoch; misses fall back to `tstoreDirect`.
pub fn emitInlineTstore(cg: *Codegen, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const key_op = try st.operand(0);
    const val_op = try st.operand(1);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try e.aluRI(.cmp, R.gas, warm_storage_gas);
    try cg.jcc(.l, slow);
    try e.load32(.rax, R.ctx, lower.ctxOffset("storage_flags"));
    try e.aluRI(.@"and", .rax, 1);
    try cg.jcc(.ne, slow);
    try computeTransientEntry(cg, key_op, slow);
    try e.load(.rax, R.ctx, lower.ctxOffset("transient_epoch_ptr"));
    try e.load(.rax, .rax, 0);
    try e.aluRM(.xor, .rax, .rcx, @offsetOf(TAbi, "epoch"));
    try e.load(.rdx, R.ctx, lower.ctxOffset("snapshot_epoch_ptr"));
    try e.load(.rdx, .rdx, 0);
    try e.aluRM(.xor, .rdx, .rcx, @offsetOf(TAbi, "undo_snap_ver"));
    try e.aluRR(.@"or", .rax, .rdx);
    try cmpKeyAndAddr(cg, key_op, @offsetOf(TAbi, "key_limbs"), @offsetOf(TAbi, "address"), slow);
    try e.load(.rcx, .rcx, @offsetOf(TAbi, "value_ptr"));
    try e.testRR(.rcx, .rcx);
    try cg.jcc(.e, slow);
    try e.aluRI(.sub, R.gas, warm_storage_gas);
    try lower.Stack.storeSlotTo(e, .rcx, 0, val_op);
    cg.bind(done);
    try cg.addMemSlowStub(.{
        .entry = slow,
        .done = done,
        .kind = .storage_store,
        .helper = helper,
        .off_op = key_op,
        .val_op = val_op,
        .dest = 0,
    });
    try st.drop(2);
}

/// Inline Berlin+ warm `SLOAD` against `Evm.warm_slots` without flushing the
/// virtual register stack; cold accesses and misses use a register-preserving stub.
pub fn emitInlineSload(cg: *Codegen, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const key_op = try st.operand(0);
    const out = try allocLoadDest(st, key_op);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try e.aluRI(.cmp, R.gas, warm_storage_gas);
    try cg.jcc(.l, slow);
    try computeWarmEntry(cg, key_op, slow);
    try e.load(.rax, R.ctx, lower.ctxOffset("journal_ver_ptr"));
    try e.load(.rax, .rax, 0);
    try e.aluRM(.xor, .rax, .rcx, @offsetOf(WAbi, "journal_ver"));
    try e.load(.rdx, R.ctx, lower.ctxOffset("access_ver_ptr"));
    try e.load(.rdx, .rdx, 0);
    try e.aluRM(.xor, .rdx, .rcx, @offsetOf(WAbi, "access_ver"));
    try e.aluRR(.@"or", .rax, .rdx);
    try e.load(.rdx, R.ctx, lower.ctxOffset("db_epoch_ptr"));
    try e.load(.rdx, .rdx, 0);
    try e.aluRM(.xor, .rdx, .rcx, @offsetOf(WAbi, "db_epoch"));
    try e.aluRR(.@"or", .rax, .rdx);
    try cmpKeyAndAddr(cg, key_op, @offsetOf(WAbi, "slot_limbs"), @offsetOf(WAbi, "address"), slow);
    try e.aluRI(.sub, R.gas, warm_storage_gas);
    try e.load(.rdx, .rcx, @offsetOf(WAbi, "slot_ptr"));
    try emitLoad256FromPtrOrZero(cg, .rdx, out.regs, out.disp, done);
    try finishStorageLoad(cg, helper, key_op, out.regs, out.disp, slow, done);
}

fn jumpIfSlotZero(cg: *Codegen, op: lower.Operand, slow: codegen.Label) Error!void {
    const e = &cg.e;
    switch (op) {
        .constant => |v| if (v == 0) try cg.jmp(slow),
        .reg64 => |r| {
            try e.testRR(r, r);
            try cg.jcc(.e, slow);
        },
        .reg256 => |limbs| {
            var loaded = false;
            for (limbs) |mr| {
                const r = mr orelse continue;
                if (!loaded) {
                    try e.movRR(.rax, r);
                    loaded = true;
                } else {
                    try e.aluRR(.@"or", .rax, r);
                }
            }
            if (!loaded) return cg.jmp(slow);
            try e.testRR(.rax, .rax);
            try cg.jcc(.e, slow);
        },
        .mem => |at| {
            try e.load(.rax, R.sp, at);
            try e.aluRM(.@"or", .rax, R.sp, at + 8);
            try e.aluRM(.@"or", .rax, R.sp, at + 16);
            try e.aluRM(.@"or", .rax, R.sp, at + 24);
            try cg.jcc(.e, slow);
        },
    }
}

fn checkSstoreDirtyOverwrite(cg: *Codegen, val_op: lower.Operand, slow: codegen.Label) Error!void {
    const e = &cg.e;
    const orig_off = @offsetOf(WAbi, "original_limbs");
    // Require cur != 0 and new != 0 (no zero-crossing or slot-count change).
    try e.load(.rax, .rdx, 0);
    try e.aluRM(.@"or", .rax, .rdx, 8);
    try e.aluRM(.@"or", .rax, .rdx, 16);
    try e.aluRM(.@"or", .rax, .rdx, 24);
    try cg.jcc(.e, slow);
    try jumpIfSlotZero(cg, val_op, slow);
    // Require cur != orig (already dirty in this tx -> 100 gas, 0 refund).
    const cur_dirty = try cg.newLabel();
    for (0..4) |limb| {
        const off: i32 = @intCast(8 * limb);
        try e.load(.rax, .rdx, off);
        try e.aluRM(.cmp, .rax, .rcx, orig_off + off);
        try cg.jcc(.ne, cur_dirty);
    }
    try cg.jmp(slow);
    cg.bind(cur_dirty);
    // Require new != orig (no restore refund).
    const new_ne_orig = try cg.newLabel();
    for (0..4) |limb| {
        const off: i32 = @intCast(8 * limb);
        try lower.loadLimb(e, .rax, val_op, limb);
        try e.aluRM(.cmp, .rax, .rcx, orig_off + off);
        try cg.jcc(.ne, new_ne_orig);
    }
    try cg.jmp(slow);
    cg.bind(new_ne_orig);
}

/// Inline Berlin+ dirty non-zero `SSTORE` overwrite (exact 100 gas, 0 refund)
/// against `Evm.warm_slots`; cold, first-write, zero-crossing, restore, static,
/// and sentry-failing writes fall back to `sstoreDirect` without flushing regs.
pub fn emitInlineSstore(cg: *Codegen, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const key_op = try st.operand(0);
    const val_op = try st.operand(1);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try e.aluRI(.cmp, R.gas, sstore_sentry_gas);
    try cg.jcc(.le, slow);
    try e.load32(.rax, R.ctx, lower.ctxOffset("storage_flags"));
    try e.aluRI(.@"and", .rax, 1);
    try cg.jcc(.ne, slow);
    try computeWarmEntry(cg, key_op, slow);
    try e.load(.rax, R.ctx, lower.ctxOffset("journal_ver_ptr"));
    try e.load(.rax, .rax, 0);
    try e.aluRM(.xor, .rax, .rcx, @offsetOf(WAbi, "journal_ver"));
    try e.load(.rdx, R.ctx, lower.ctxOffset("access_ver_ptr"));
    try e.load(.rdx, .rdx, 0);
    try e.aluRM(.xor, .rdx, .rcx, @offsetOf(WAbi, "access_ver"));
    try e.aluRR(.@"or", .rax, .rdx);
    try e.load(.rdx, R.ctx, lower.ctxOffset("db_epoch_ptr"));
    try e.load(.rdx, .rdx, 0);
    try e.aluRM(.xor, .rdx, .rcx, @offsetOf(WAbi, "db_epoch"));
    try e.aluRR(.@"or", .rax, .rdx);
    try e.load(.rdx, R.ctx, lower.ctxOffset("snapshot_epoch_ptr"));
    try e.load(.rdx, .rdx, 0);
    try e.aluRM(.xor, .rdx, .rcx, @offsetOf(WAbi, "undo_snapshot_ver"));
    try e.aluRR(.@"or", .rax, .rdx);
    try e.load32(.rdx, .rcx, @offsetOf(WAbi, "has_original"));
    try e.aluRI(.xor, .rdx, warm_flags_writable_dirty);
    try e.aluRR(.@"or", .rax, .rdx);
    try cmpKeyAndAddr(cg, key_op, @offsetOf(WAbi, "slot_limbs"), @offsetOf(WAbi, "address"), slow);
    try e.load(.rdx, .rcx, @offsetOf(WAbi, "slot_ptr"));
    try e.testRR(.rdx, .rdx);
    try cg.jcc(.e, slow);
    try checkSstoreDirtyOverwrite(cg, val_op, slow);
    try e.aluRI(.sub, R.gas, warm_storage_gas);
    try e.movRR(.rcx, .rdx);
    try lower.Stack.storeSlotTo(e, .rcx, 0, val_op);
    cg.bind(done);
    try cg.addMemSlowStub(.{
        .entry = slow,
        .done = done,
        .kind = .storage_store,
        .helper = helper,
        .off_op = key_op,
        .val_op = val_op,
        .dest = 0,
    });
    try st.drop(2);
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
