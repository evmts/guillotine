//! AArch64 lowering of the opcodes that need no control flow, gas or helper
//! call: stack manipulation and 256-bit arithmetic on the in-memory EVM stack.
//!
//! A stack slot is 32 bytes, least significant limb first; `R.sp` points at
//! the top slot and the stack grows down. x0-x12 and v0-v3 are scratch.

const std = @import("std");
const root = @import("root.zig");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");

const Emitter = a64.Emitter;
const Instr = analysis.Instr;
const Kind = analysis.Kind;

pub const Error = a64.Error || error{UnsupportedOpcode};

/// Registers that hold run state inside a compiled function.
pub const R = struct {
    pub const ctx: a64.Reg = 19;
    pub const sp: a64.Reg = 20;
    pub const gas: a64.Reg = 21;
    pub const base: a64.Reg = 22;
    pub const limit: a64.Reg = 23;
    pub const helpers: a64.Reg = 24;
    pub const budget: a64.Reg = 25;
    pub const call: a64.Reg = a64.ip0;
};

pub fn ctxOffset(comptime name: []const u8) u32 {
    return @offsetOf(root.JitContext, name);
}

pub fn pushReg(e: *Emitter, reg: a64.Reg) Error!void {
    try e.stp(reg, a64.xzr, R.sp, -32, .pre);
    try e.stp(a64.xzr, a64.xzr, R.sp, 16, .offset);
}

pub fn pushConst(e: *Emitter, value: u256) Error!void {
    var regs: [4]a64.Reg = undefined;
    for (0..4) |k| {
        const limb: u64 = @truncate(value >> @intCast(k * 64));
        if (limb == 0) {
            regs[k] = a64.xzr;
            continue;
        }
        regs[k] = @intCast(k);
        try e.movImm64(@intCast(k), limb);
    }
    try e.stp(regs[0], regs[1], R.sp, -32, .pre);
    try e.stp(regs[2], regs[3], R.sp, 16, .offset);
}

/// x0..x3 = top, x4..x7 = second.
pub fn loadTwo(e: *Emitter) Error!void {
    try e.ldp(0, 1, R.sp, 0, .offset);
    try e.ldp(2, 3, R.sp, 16, .offset);
    try e.ldp(4, 5, R.sp, 32, .offset);
    try e.ldp(6, 7, R.sp, 48, .offset);
}

/// Pops one slot and overwrites the new top with r0..r3.
pub fn storeBinary(e: *Emitter, r0: a64.Reg, r1: a64.Reg, r2: a64.Reg, r3: a64.Reg) Error!void {
    try e.stp(r0, r1, R.sp, 32, .pre);
    try e.stp(r2, r3, R.sp, 16, .offset);
}

/// Leaves the flags of the 256-bit subtraction x - y, where `x` and `y`
/// name the low registers of two register quads.
pub fn compare(e: *Emitter, x: a64.Reg, y: a64.Reg) Error!void {
    try e.cmp(x, y);
    try e.sbcs(a64.xzr, x + 1, y + 1);
    try e.sbcs(a64.xzr, x + 2, y + 2);
    try e.sbcs(a64.xzr, x + 3, y + 3);
}

pub fn compareOp(e: *Emitter, x: a64.Reg, y: a64.Reg, cond: a64.Cond) Error!void {
    try loadTwo(e);
    try compare(e, x, y);
    try e.cset(0, cond);
    try storeBinary(e, 0, a64.xzr, a64.xzr, a64.xzr);
}

/// x0 = OR of x0..x3, x2 clobbered.
pub fn orLimbs(e: *Emitter) Error!void {
    try e.orr(0, 0, 1);
    try e.orr(2, 2, 3);
    try e.orr(0, 0, 2);
}

pub fn vectorOp(e: *Emitter, kind: Kind) Error!void {
    try e.ldpQ(0, 1, R.sp, 0, .offset);
    try e.ldpQ(2, 3, R.sp, 32, .offset);
    switch (kind) {
        .and_ => {
            try e.and16b(0, 0, 2);
            try e.and16b(1, 1, 3);
        },
        .or_ => {
            try e.orr16b(0, 0, 2);
            try e.orr16b(1, 1, 3);
        },
        .xor => {
            try e.eor16b(0, 0, 2);
            try e.eor16b(1, 1, 3);
        },
        else => return error.UnsupportedOpcode,
    }
    try e.stpQ(0, 1, R.sp, 32, .pre);
}

/// Low 256 bits of top * second. top = x0..x3, second = x4..x7.
pub fn mul256(e: *Emitter) Error!void {
    const zr = a64.xzr;
    try loadTwo(e);
    // column 0
    try e.mul(8, 0, 4);
    try e.umulh(9, 0, 4);
    // column 1: x9 += lo(a1 b0) + lo(a0 b1); carries counted in x10
    try e.mul(12, 1, 4);
    try e.adds(9, 9, 12);
    try e.adc(10, zr, zr);
    try e.mul(12, 0, 5);
    try e.adds(9, 9, 12);
    try e.adc(10, 10, zr);
    // column 2: x10 += hi(a1 b0) + hi(a0 b1) + lo(a2 b0) + lo(a1 b1) + lo(a0 b2)
    const col2 = [_][3]a64.Reg{ .{ 1, 4, 1 }, .{ 0, 5, 1 }, .{ 2, 4, 0 }, .{ 1, 5, 0 }, .{ 0, 6, 0 } };
    for (col2, 0..) |term, k| {
        if (term[2] == 1) try e.umulh(12, term[0], term[1]) else try e.mul(12, term[0], term[1]);
        try e.adds(10, 10, 12);
        if (k == 0) try e.adc(11, zr, zr) else try e.adc(11, 11, zr);
    }
    // column 3 (mod 2^64): x11 += hi(a2 b0) + hi(a1 b1) + hi(a0 b2) + sum lo(ai bj), i+j=3
    const hi3 = [_][2]a64.Reg{ .{ 2, 4 }, .{ 1, 5 }, .{ 0, 6 } };
    for (hi3) |term| {
        try e.umulh(12, term[0], term[1]);
        try e.add(11, 11, 12);
    }
    const lo3 = [_][2]a64.Reg{ .{ 3, 4 }, .{ 2, 5 }, .{ 1, 6 }, .{ 0, 7 } };
    for (lo3) |term| try e.madd(11, term[0], term[1], 11);
    try storeBinary(e, 8, 9, 10, 11);
}

/// x0 = OR of the four limbs at the top of stack; pops it.
pub fn popTruth(e: *Emitter) Error!void {
    try e.ldp(0, 1, R.sp, 0, .offset);
    try e.ldp(2, 3, R.sp, 16, .offset);
    try e.addImm(R.sp, R.sp, 32);
    try orLimbs(e);
}

pub fn stackOp(e: *Emitter, instr: Instr) Error!void {
    switch (instr.kind) {
        .pop => try e.addImm(R.sp, R.sp, 32),
        .dup => {
            const n: i32 = instr.op - 0x7F;
            try e.ldpQ(0, 1, R.sp, (n - 1) * 32, .offset);
            try e.stpQ(0, 1, R.sp, -32, .pre);
        },
        .swap => {
            const n: i32 = instr.op - 0x8F;
            try e.ldpQ(0, 1, R.sp, 0, .offset);
            try e.ldpQ(2, 3, R.sp, n * 32, .offset);
            try e.stpQ(2, 3, R.sp, 0, .offset);
            try e.stpQ(0, 1, R.sp, n * 32, .offset);
        },
        .calldatasize => {
            try e.ldr(0, R.ctx, ctxOffset("calldata_len"));
            try pushReg(e, 0);
        },
        .msize => {
            try e.ldr(0, R.ctx, ctxOffset("memory_len"));
            try pushReg(e, 0);
        },
        .gas => try pushReg(e, R.gas),
        .pc => try pushConst(e, instr.pc),
        else => return error.UnsupportedOpcode,
    }
}

pub fn arithmetic(e: *Emitter, kind: Kind) Error!void {
    switch (kind) {
        .add => {
            try loadTwo(e);
            try e.adds(0, 0, 4);
            try e.adcs(1, 1, 5);
            try e.adcs(2, 2, 6);
            try e.adc(3, 3, 7);
            try storeBinary(e, 0, 1, 2, 3);
        },
        .sub => {
            try loadTwo(e);
            try e.subs(0, 0, 4);
            try e.sbcs(1, 1, 5);
            try e.sbcs(2, 2, 6);
            try e.sbc(3, 3, 7);
            try storeBinary(e, 0, 1, 2, 3);
        },
        .mul => try mul256(e),
        .and_, .or_, .xor => try vectorOp(e, kind),
        .lt => try compareOp(e, 0, 4, .lo),
        .gt => try compareOp(e, 4, 0, .lo),
        .slt => try compareOp(e, 0, 4, .lt),
        .sgt => try compareOp(e, 4, 0, .lt),
        .eq => {
            try loadTwo(e);
            try e.eor(0, 0, 4);
            try e.eor(1, 1, 5);
            try e.eor(2, 2, 6);
            try e.eor(3, 3, 7);
            try orLimbs(e);
            try e.cmpImm(0, 0);
            try e.cset(0, .eq);
            try storeBinary(e, 0, a64.xzr, a64.xzr, a64.xzr);
        },
        .iszero => {
            try e.ldp(0, 1, R.sp, 0, .offset);
            try e.ldp(2, 3, R.sp, 16, .offset);
            try orLimbs(e);
            try e.cmpImm(0, 0);
            try e.cset(0, .eq);
            try e.stp(0, a64.xzr, R.sp, 0, .offset);
            try e.stp(a64.xzr, a64.xzr, R.sp, 16, .offset);
        },
        .not => {
            try e.ldpQ(0, 1, R.sp, 0, .offset);
            try e.mvn16b(0, 0);
            try e.mvn16b(1, 1);
            try e.stpQ(0, 1, R.sp, 0, .offset);
        },
        else => return error.UnsupportedOpcode,
    }
}

test "ADD lowers to a four-limb carry chain over the two top slots" {
    var e = Emitter.init(std.testing.allocator);
    defer e.deinit();
    try arithmetic(&e, .add);
    // ldp x0,x1,[x20] ; ldp x2,x3,[x20,#16] ; ldp x4,x5,[x20,#32] ; ldp x6,x7,[x20,#48]
    // adds x0,x0,x4 ; adcs x1,x1,x5 ; adcs x2,x2,x6 ; adc x3,x3,x7
    // stp x0,x1,[x20,#32]! ; stp x2,x3,[x20,#16]
    try std.testing.expectEqualSlices(u32, &.{
        0xA9400680, 0xA9410E82, 0xA9421684, 0xA9431E86, 0xAB040000,
        0xBA050021, 0xBA060042, 0x9A070063, 0xA9820680, 0xA9010E82,
    }, e.words.items);
}

test "pushConst materializes only nonzero limbs" {
    var e = Emitter.init(std.testing.allocator);
    defer e.deinit();
    try pushConst(&e, 0);
    // stp xzr,xzr,[x20,#-32]! ; stp xzr,xzr,[x20,#16]
    try std.testing.expectEqualSlices(u32, &.{ 0xA9BE7E9F, 0xA9017E9F }, e.words.items);
    try pushConst(&e, std.math.maxInt(u256));
    try std.testing.expectEqual(@as(usize, 2 + 4 + 2), e.words.items.len);
    try pushConst(&e, @as(u256, 7) << 64);
    try std.testing.expectEqual(@as(usize, 8 + 1 + 2), e.words.items.len);
}

test "stackOp and arithmetic reject kinds they do not lower" {
    var e = Emitter.init(std.testing.allocator);
    defer e.deinit();
    for (std.enums.values(Kind)) |kind| {
        const before = e.words.items.len;
        const lowered = switch (kind) {
            .add, .sub, .mul, .lt, .gt, .slt, .sgt, .eq, .iszero, .not, .and_, .or_, .xor => true,
            else => false,
        };
        if (lowered) {
            try arithmetic(&e, kind);
            try std.testing.expect(e.words.items.len > before);
            continue;
        }
        try std.testing.expectError(error.UnsupportedOpcode, arithmetic(&e, kind));
        try std.testing.expectEqual(before, e.words.items.len);
    }
    try std.testing.expectError(error.UnsupportedOpcode, stackOp(&e, .{ .pc = 0, .op = 0x01, .kind = .add }));
    try stackOp(&e, .{ .pc = 0, .op = 0x50, .kind = .pop });
    // add x20, x20, #32
    try std.testing.expectEqual(@as(u32, 0x91008294), e.words.items[e.words.items.len - 1]);
}
