//! Inline fast paths with out-of-line slow paths: MLOAD, MSTORE, MSTORE8,
//! MCOPY, CALLDATALOAD, DIV and MOD.
//!
//! The fast path keeps every virtual-stack register live. It checks its
//! precondition and branches to a slow path placed after the last block:
//!
//! - MLOAD, MSTORE: the offset fits 64 bits and `offset + 32 <= memory_len`.
//!   The word moves between registers and `memory_ptr + offset` with a byte
//!   swap. No gas is due: the memory is already paid for.
//! - MSTORE8: `offset < memory_len`.
//! - MCOPY: a constant size of one to four words with both ranges inside
//!   active memory; the per-word copy gas is charged inline.
//! - CALLDATALOAD: `offset + 32 <= calldata_len`.
//! - DIV, MOD: both operands fit 64 bits; one `udiv`.
//! - SDIV, SMOD: both operands are sign-extended 64-bit values and the
//!   dividend is not INT64_MIN; one `sdiv`.
//!
//! The slow path is the runtime helper. It writes the operands to the stack
//! slots they would occupy and calls one of three shared routines, which
//! parks x0-x13 in the native frame, calls the helper on those slots and
//! restores (the helper itself preserves x26-x28). The slow path then reads the result into the registers the fast
//! path would have filled and rejoins. The virtual stack is the same on both
//! paths, and a slow path costs a handful of instructions per site.

const std = @import("std");
const root = @import("root.zig");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const lower = @import("lower.zig");
const vstack = @import("vstack.zig");
const codegen = @import("codegen.zig");
const ops = @import("ops.zig");

const Codegen = codegen.Codegen;
const Error = codegen.Error;
const Label = codegen.Label;
const VVal = vstack.VVal;
const Limbs = vstack.Limbs;
const Reg = vstack.Reg;
const zr = vstack.zr;
const T = vstack.T;
const R = vstack.R;
const ctxOffset = lower.ctxOffset;

pub const Operand = union(enum) {
    limbs: Limbs,
    constant: u256,
};

pub const SlowKind = enum { mload, calldataload, mstore, mstore8, mcopy, binary };

pub const Slow = struct {
    kind: SlowKind,
    /// Byte offset of the helper in `RuntimeHelpers`.
    helper: u32,
    entry: Label,
    done: Label,
    /// Operands, top of stack first.
    count: u8,
    operands: [3]Operand,
    /// Registers that receive the result, when the operation has one.
    dest: Limbs,
    /// Offset from `R.sp` of the slot the top operand occupies.
    top_home: i32,
};

/// Constant offsets up to this are bounds-checked at compile time against
/// the 32-bit immediates the fast path uses; larger ones go through registers.
const max_const_offset = std.math.maxInt(u32);

fn helperOffset(comptime name: []const u8) u32 {
    return @offsetOf(root.RuntimeHelpers, name);
}

/// A register holding the OR of `regs`, or `zr` when all are `zr`. Clobbers
/// `T.a` when more than one is not.
pub fn orLimbs(cg: *Codegen, regs: []const Reg) Error!Reg {
    var acc: Reg = zr;
    for (regs) |reg| {
        if (reg == zr) continue;
        if (acc == zr) {
            acc = reg;
            continue;
        }
        try cg.e.orr(T.a, acc, reg);
        acc = T.a;
    }
    return acc;
}

fn operandOf(cg: *Codegen, val: VVal) Error!Operand {
    return switch (val) {
        .const_u256 => |value| .{ .constant = value },
        else => .{ .limbs = try cg.vs.toRegs(val) },
    };
}

/// A memory or calldata offset: a small constant stays a constant.
fn offsetOf(cg: *Codegen, val: VVal) Error!Operand {
    if (val == .const_u256 and val.const_u256 <= max_const_offset) return .{ .constant = val.const_u256 };
    return .{ .limbs = try cg.vs.toRegs(val) };
}

fn releaseOperand(cg: *Codegen, operand: Operand) void {
    switch (operand) {
        .limbs => |limbs| cg.vs.release(limbs),
        .constant => {},
    }
}

/// Branches to `slow` unless `offset + width <= length`, where the length is
/// the context field at `len_field` and `width` is between 1 and 4095.
fn boundsCheck(cg: *Codegen, offset: Operand, width: u32, len_field: u32, slow: Label) Error!void {
    const e = &cg.e;
    switch (offset) {
        .constant => |value| {
            try e.ldr(T.a, R.ctx, len_field);
            try cg.cmpConst(T.a, @as(u64, @intCast(value)) + width);
            try cg.bcond(.lo, slow);
        },
        .limbs => |limbs| {
            const high = try orLimbs(cg, &.{ limbs[1], limbs[2], limbs[3] });
            if (high != zr) try cg.cbnz(high, slow);
            try e.ldr(T.a, R.ctx, len_field);
            if (width == 1) {
                try e.cmp(limbs[0], T.a);
                return cg.bcond(.hs, slow);
            }
            // offset <= length - width, with the subtraction checked first so
            // that neither side can wrap.
            try e.subsImm(T.a, T.a, width);
            try cg.bcond(.lo, slow);
            try e.cmp(limbs[0], T.a);
            try cg.bcond(.hi, slow);
        },
    }
}

/// `T.b` = the context pointer at `ptr_field` plus `offset`.
fn address(cg: *Codegen, offset: Operand, ptr_field: u32) Error!void {
    const e = &cg.e;
    try e.ldr(T.b, R.ctx, ptr_field);
    switch (offset) {
        .constant => |value| {
            const delta: u64 = @intCast(value);
            if (delta < 1 << 24) return cg.vs.addOffset(T.b, T.b, @intCast(delta));
            try e.movImm64(T.a, delta);
            try e.add(T.b, T.b, T.a);
        },
        .limbs => |limbs| try e.add(T.b, T.b, limbs[0]),
    }
}

/// MLOAD and CALLDATALOAD.
pub fn load(cg: *Codegen, kind: SlowKind) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const memory = kind == .mload;
    const offset = try offsetOf(cg, try cg.popVal());
    const dest = try vs.alloc4();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try boundsCheck(cg, offset, 32, if (memory) ctxOffset("memory_len") else ctxOffset("calldata_len"), slow);
    try address(cg, offset, if (memory) ctxOffset("memory_ptr") else ctxOffset("calldata_ptr"));
    // Big-endian word: the first eight bytes are the most significant limb.
    try e.ldp(dest[3], dest[2], T.b, 0, .offset);
    try e.ldp(dest[1], dest[0], T.b, 16, .offset);
    for (dest) |reg| try e.rev(reg, reg);
    releaseOperand(cg, offset);
    try cg.slows.append(cg.allocator, .{
        .kind = kind,
        .helper = if (memory) helperOffset("mload") else helperOffset("calldataload"),
        .entry = slow,
        .done = done,
        .count = 1,
        .operands = .{ offset, .{ .constant = 0 }, .{ .constant = 0 } },
        .dest = dest,
        .top_home = vs.home(vs.len()),
    });
    cg.bind(done);
    try vs.pushLimbs(dest);
}

/// The byte-swapped limb `index` of `value` in a register: `zr`, or `scratch`.
fn swappedLimb(cg: *Codegen, value: Operand, index: usize, scratch: Reg) Error!Reg {
    switch (value) {
        .constant => |constant| {
            const limb = vstack.limbOf(constant, index);
            if (limb == 0) return zr;
            try cg.e.movImm64(scratch, @byteSwap(limb));
        },
        .limbs => |limbs| {
            if (limbs[index] == zr) return zr;
            try cg.e.rev(scratch, limbs[index]);
        },
    }
    return scratch;
}

/// MSTORE and MSTORE8.
pub fn store(cg: *Codegen, kind: SlowKind) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const word = kind == .mstore;
    const offset = try offsetOf(cg, try cg.popVal());
    const value = try operandOf(cg, try cg.popVal());
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try boundsCheck(cg, offset, if (word) 32 else 1, ctxOffset("memory_len"), slow);
    try address(cg, offset, ctxOffset("memory_ptr"));
    if (word) {
        for (0..2) |half| {
            const index = 3 - 2 * half;
            const first = try swappedLimb(cg, value, index, T.a);
            const second = try swappedLimb(cg, value, index - 1, T.c);
            try e.stp(first, second, T.b, @intCast(16 * half), .offset);
        }
    } else {
        var byte: Reg = zr;
        switch (value) {
            .constant => |constant| if (constant & 0xFF != 0) {
                try e.movImm64(T.a, @intCast(constant & 0xFF));
                byte = T.a;
            },
            .limbs => |limbs| byte = limbs[0],
        }
        try e.strbIndexed(byte, T.b, zr);
    }
    releaseOperand(cg, offset);
    releaseOperand(cg, value);
    try cg.slows.append(cg.allocator, .{
        .kind = kind,
        .helper = if (word) helperOffset("mstore") else helperOffset("mstore8"),
        .entry = slow,
        .done = done,
        .count = 2,
        .operands = .{ offset, value, .{ .constant = 0 } },
        .dest = vstack.zero_limbs,
        .top_home = vs.home(vs.len() + 1),
    });
    cg.bind(done);
}

/// Largest constant MCOPY size copied inline: four pairs of 16-byte
/// registers (q0-q7, which hold nothing else).
const max_inline_copy = 128;

/// MCOPY. A constant size of whole words up to `max_inline_copy` whose
/// source and destination lie inside active memory is copied inline: every
/// load precedes every store, so overlapping ranges behave like `memmove`.
/// The copy still pays its three gas per word; only the expansion, which is
/// zero here, is skipped. Everything else takes the helper.
pub fn copy(cg: *Codegen, instr: analysis.Instr) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const helper = instr.shape().helper;
    const size = vs.peek(2) orelse return error.UnsupportedOpcode;
    const inline_size = size == .const_u256 and size.const_u256 != 0 and
        size.const_u256 <= max_inline_copy and size.const_u256 % 32 == 0;
    if (!inline_size) return cg.ctxCall(helper, null, 3, 0);
    const bytes: u32 = @intCast(size.const_u256);
    const dest = try offsetOf(cg, try cg.popVal());
    const src = try offsetOf(cg, try cg.popVal());
    _ = try cg.popVal();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try boundsCheck(cg, dest, bytes, ctxOffset("memory_len"), slow);
    try boundsCheck(cg, src, bytes, ctxOffset("memory_len"), slow);
    try cg.chargeGas(3 * (bytes / 32));
    const pairs: usize = bytes / 32;
    try address(cg, src, ctxOffset("memory_ptr"));
    for (0..pairs) |pair| try e.ldpQ(@intCast(2 * pair), @intCast(2 * pair + 1), T.b, @intCast(32 * pair), .offset);
    try address(cg, dest, ctxOffset("memory_ptr"));
    for (0..pairs) |pair| try e.stpQ(@intCast(2 * pair), @intCast(2 * pair + 1), T.b, @intCast(32 * pair), .offset);
    releaseOperand(cg, dest);
    releaseOperand(cg, src);
    try cg.slows.append(cg.allocator, .{
        .kind = .mcopy,
        .helper = helper,
        .entry = slow,
        .done = done,
        .count = 3,
        .operands = .{ dest, src, .{ .constant = bytes } },
        .dest = vstack.zero_limbs,
        .top_home = vs.home(vs.len() + 2),
    });
    cg.bind(done);
}

/// DIV and MOD: constant divisors fold to shifts and masks, 64-bit operands
/// divide inline, and wider ones take the helper on the slow path.
pub fn divMod(cg: *Codegen, instr: analysis.Instr) Error!void {
    const vs = &cg.vs;
    const modulo = instr.op == 0x06;
    const dividend = try cg.popVal();
    const divisor = try cg.popVal();
    if (dividend == .const_u256 and divisor == .const_u256) {
        const folded = lower.fold(instr.op, dividend.const_u256, divisor.const_u256);
        return vs.pushConst(folded orelse return error.UnsupportedOpcode);
    }
    if (divisor == .const_u256) {
        const constant = divisor.const_u256;
        if (constant == 0) {
            vs.releaseVal(dividend);
            return vs.pushConst(0);
        }
        if (ops.powerOfTwo(constant)) |shift| {
            const limbs = try vs.toRegs(dividend);
            const out = if (modulo)
                try lower.andConst(vs, limbs, constant - 1)
            else
                try lower.shrConst(vs, limbs, shift);
            vs.release(limbs);
            return vs.pushLimbs(out);
        }
    }
    const nonzero = divisor == .const_u256;
    const narrow = dividend.isNarrow() and divisor.isNarrow();
    const a = try vs.toRegs(dividend);
    const d = try vs.toRegs(divisor);
    if (narrow) {
        const out = try lower.divMod64(vs, a[0], d[0], modulo, nonzero);
        vs.release(a);
        vs.release(d);
        return vs.pushLimbs(out);
    }
    const dest = try vs.alloc4();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    const high = try orLimbs(cg, &.{ a[1], a[2], a[3], d[1], d[2], d[3] });
    if (high != zr) try cg.cbnz(high, slow);
    try lower.divMod64Into(vs, dest[0], a[0], d[0], modulo, nonzero);
    for (dest[1..]) |reg| try cg.e.movz(reg, 0, 0);
    vs.release(a);
    vs.release(d);
    try cg.slows.append(cg.allocator, .{
        .kind = .binary,
        .helper = instr.shape().helper,
        .entry = slow,
        .done = done,
        .count = 2,
        .operands = .{ .{ .limbs = a }, .{ .limbs = d }, .{ .constant = 0 } },
        .dest = dest,
        .top_home = vs.home(vs.len() + 1),
    });
    cg.bind(done);
    try vs.pushLimbs(dest);
}

/// Branches to `slow` unless `limbs` is a sign-extended 64-bit value. A
/// constant is checked here and needs no code; returns false when it fails.
fn checkSigned64(cg: *Codegen, val: VVal, limbs: Limbs, slow: Label) Error!bool {
    if (val == .const_u256) return checkConst(val.const_u256);
    const e = &cg.e;
    try e.asrImm(T.a, limbs[0], 63);
    try e.cmp(limbs[1], T.a);
    try e.ccmp(limbs[2], T.a, 0, .eq);
    try e.ccmp(limbs[3], T.a, 0, .eq);
    try cg.bcond(.ne, slow);
    return true;
}

/// SDIV and SMOD: operands that are sign-extended 64-bit values divide
/// inline with `sdiv`; anything wider takes the helper on the slow path.
pub fn signedDivMod(cg: *Codegen, instr: analysis.Instr) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const modulo = instr.op == 0x07;
    const dividend = vs.peek(0) orelse return error.UnsupportedOpcode;
    const divisor = vs.peek(1) orelse return error.UnsupportedOpcode;
    const min_i64: u256 = @bitCast(@as(i256, std.math.minInt(i64)));
    // Constants the inline path cannot take, and all-constant operands, use
    // the helper on the flushed stack.
    const dividend_fits = dividend != .const_u256 or checkConst(dividend.const_u256) and dividend.const_u256 != min_i64;
    const divisor_fits = divisor != .const_u256 or checkConst(divisor.const_u256) and divisor.const_u256 != 0;
    const both_const = dividend == .const_u256 and divisor == .const_u256;
    if (!dividend_fits or !divisor_fits or both_const) return ops.pureHelper(cg, instr);

    _ = try cg.popVal();
    _ = try cg.popVal();
    const a = try vs.toRegs(dividend);
    const d = try vs.toRegs(divisor);
    const dest = try vs.alloc4();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    _ = try checkSigned64(cg, dividend, a, slow);
    _ = try checkSigned64(cg, divisor, d, slow);
    if (dividend != .const_u256) {
        // INT64_MIN / -1 overflows `sdiv`: negating INT64_MIN sets V.
        try e.subs(T.a, zr, a[0]);
        try cg.bcond(.vs, slow);
    }
    if (modulo) {
        try e.sdiv(T.a, a[0], d[0]);
        try e.msub(dest[0], T.a, d[0], a[0]);
        if (divisor != .const_u256) {
            // a % 0 is 0; the multiply-subtract above left a.
            try e.cmp(d[0], zr);
            try e.csel(dest[0], zr, dest[0], .eq);
        }
    } else {
        // SDIV by zero is 0, as the opcode requires.
        try e.sdiv(dest[0], a[0], d[0]);
    }
    // Sign-extend the 64-bit result.
    try e.asrImm(dest[1], dest[0], 63);
    try e.mov(dest[2], dest[1]);
    try e.mov(dest[3], dest[1]);
    vs.release(a);
    vs.release(d);
    try cg.slows.append(cg.allocator, .{
        .kind = .binary,
        .helper = instr.shape().helper,
        .entry = slow,
        .done = done,
        .count = 2,
        .operands = .{ .{ .limbs = a }, .{ .limbs = d }, .{ .constant = 0 } },
        .dest = dest,
        .top_home = vs.home(vs.len() + 1),
    });
    cg.bind(done);
    try vs.pushLimbs(dest);
}

/// True when the constant is a sign-extended 64-bit value.
fn checkConst(value: u256) bool {
    const signed: i256 = @bitCast(value);
    return signed >= std.math.minInt(i64) and signed <= std.math.maxInt(i64);
}

/// Stores or reloads x0-x13 in the save area of the native frame.
fn park(cg: *Codegen, restore: bool) Error!void {
    var reg: Reg = 0;
    while (reg < vstack.parked_count) : (reg += 2) {
        const at: i32 = @intCast(codegen.save_base + 8 * @as(u32, reg));
        if (restore) {
            try cg.e.ldp(reg, reg + 1, a64.sp, at, .offset);
        } else {
            try cg.e.stp(reg, reg + 1, a64.sp, at, .offset);
        }
    }
}

/// The shared routine a slow path calls with `bl`.
pub const Routine = enum(u8) {
    /// `helper(ctx)` returning a code: MLOAD, MSTORE, MSTORE8, MCOPY.
    ctx,
    /// `helper(ctx)` returning nothing and charging nothing: CALLDATALOAD.
    ctx_void,
    /// `helper(&top, &second, out = &second)`: DIV, MOD, SDIV, SMOD.
    binary,

    pub fn label(self: Routine) Label {
        return switch (self) {
            .ctx => Codegen.routine_ctx,
            .ctx_void => Codegen.routine_ctx_void,
            .binary => Codegen.routine_binary,
        };
    }
};

fn routineOf(kind: SlowKind) Routine {
    return switch (kind) {
        .mload, .mstore, .mstore8, .mcopy => .ctx,
        .calldataload => .ctx_void,
        .binary => .binary,
    };
}

/// Byte offset in the native frame where a routine keeps its return address.
const link_slot = 72;

/// Emits one shared routine. On entry `T.b` is the address of the top
/// operand's stack slot and `R.call` the helper. Every allocatable register
/// survives; `T.a` and `T.b` do not.
pub fn emitRoutine(cg: *Codegen, routine: Routine) Error!void {
    const e = &cg.e;
    cg.bind(routine.label());
    try e.str(a64.lr, a64.sp, link_slot);
    try park(cg, false);
    switch (routine) {
        .binary => {
            try e.mov(0, T.b);
            try e.addImm(1, T.b, 32);
            try e.mov(2, 1);
            try e.blr(R.call);
        },
        .ctx, .ctx_void => {
            // The helper sees the operands as the top of the stack. `R.sp`
            // itself does not move: the virtual stack still describes it.
            try e.str(T.b, R.ctx, ctxOffset("stack_ptr"));
            if (routine == .ctx) try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
            try e.mov(0, R.ctx);
            try e.blr(R.call);
            if (routine == .ctx) {
                try cg.cbnzW(0, Codegen.exit_helper_err);
                try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
            }
        },
    }
    try park(cg, true);
    try e.ldr(a64.lr, a64.sp, link_slot);
    try e.ret();
}

pub fn emitSlow(cg: *Codegen, slow: Slow) Error!void {
    const vs = &cg.vs;
    cg.bind(slow.entry);
    for (slow.operands[0..slow.count], 0..) |operand, index| {
        const at = slow.top_home + 32 * @as(i32, @intCast(index));
        switch (operand) {
            .limbs => |limbs| try vs.storeLimbs(limbs, at),
            .constant => |value| try vs.storeConst(value, at),
        }
    }
    const routine = routineOf(slow.kind);
    try vs.addOffset(T.b, R.sp, slow.top_home);
    try cg.e.ldr(R.call, R.helpers, slow.helper);
    try cg.bl(routine);
    switch (slow.kind) {
        .mload, .calldataload => try vs.loadInto(slow.dest, slow.top_home),
        .binary => try vs.loadInto(slow.dest, slow.top_home + 32),
        .mstore, .mstore8, .mcopy => {},
    }
    try cg.b(slow.done);
}
