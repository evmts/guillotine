//! User-mode AArch64 simulator for the instruction subset the JIT emits.
//!
//! It executes machine code produced by `jit.assemble` on any host, so the
//! JIT's output is run and checked on machines that are not AArch64. Data
//! addresses are host addresses: loads and stores touch the real
//! `JitContext`, EVM stack and jump table. `blr` leaves the simulated code and
//! calls the host function at the target address (a runtime helper) with
//! x0..x3, then poisons every caller-saved register so code that wrongly
//! keeps a value across a call fails.
//!
//! Every other instruction is decoded strictly: an encoding outside the
//! supported subset is an error, never a guess.

const std = @import("std");

pub const Error = error{
    UnsupportedInstruction,
    /// A branch or fall-through left the code.
    PcOutOfRange,
    StepLimit,
    /// The function returned with a different sp, or a changed x19..x29.
    CalleeSavedClobbered,
};

const HostFn = *const fn (u64, u64, u64, u64) callconv(.c) u64;

const poison: u64 = 0xBAD0_BAD0_BAD0_BAD0;
/// Return address of the outermost frame; never a real code address.
const return_sentinel: u64 = 8;

pub const Stats = struct { steps: u64 = 0, host_calls: u64 = 0 };

const Flags = struct { n: bool = false, z: bool = false, c: bool = false, v: bool = false };

const Machine = struct {
    x: [31]u64,
    sp: u64,
    v: [32]u128,
    flags: Flags = .{},
    pc: u64,

    /// Register 31 reads as zero.
    fn reg(self: *const Machine, r: u5) u64 {
        return if (r == 31) 0 else self.x[r];
    }

    /// Register 31 discards the write.
    fn setReg(self: *Machine, r: u5, value: u64) void {
        if (r != 31) self.x[r] = value;
    }

    /// Register 31 is the stack pointer.
    fn regSp(self: *const Machine, r: u5) u64 {
        return if (r == 31) self.sp else self.x[r];
    }

    fn setRegSp(self: *Machine, r: u5, value: u64) void {
        if (r == 31) self.sp = value else self.x[r] = value;
    }

    fn holds(self: *const Machine, cond: u4) bool {
        const f = self.flags;
        const base = switch (cond >> 1) {
            0 => f.z,
            1 => f.c,
            2 => f.n,
            3 => f.v,
            4 => f.c and !f.z,
            5 => f.n == f.v,
            6 => f.n == f.v and !f.z,
            else => true,
        };
        return if (cond & 1 == 1 and cond != 15) !base else base;
    }

    /// a + b + carry, optionally setting NZCV.
    fn addWithCarry(self: *Machine, a: u64, b: u64, carry: bool, set_flags: bool) u64 {
        const wide = @as(u128, a) + b + @intFromBool(carry);
        const result: u64 = @truncate(wide);
        if (set_flags) {
            const signed = @as(i128, @as(i64, @bitCast(a))) + @as(i64, @bitCast(b)) + @intFromBool(carry);
            self.flags = .{
                .n = result >> 63 == 1,
                .z = result == 0,
                .c = wide >> 64 != 0,
                .v = signed != @as(i64, @bitCast(result)),
            };
        }
        return result;
    }
};

fn load(comptime T: type, addr: u64) T {
    return @as(*align(1) const T, @ptrFromInt(addr)).*;
}

fn store(comptime T: type, addr: u64, value: T) void {
    @as(*align(1) T, @ptrFromInt(addr)).* = value;
}

fn field(word: u32, comptime low: u5, comptime bits: u5) u32 {
    return (word >> low) & ((@as(u32, 1) << bits) - 1);
}

fn r5(word: u32, comptime low: u5) u5 {
    return @intCast(field(word, low, 5));
}

fn signExtend(value: u32, comptime bits: u6) i64 {
    const shift = 64 - @as(u7, bits);
    return @as(i64, @bitCast(@as(u64, value) << @intCast(shift))) >> @intCast(shift);
}

fn offsetPc(pc: u64, delta: i64) u64 {
    return pc +% @as(u64, @bitCast(delta));
}

/// Calls the function at the start of `code` with `arg0` in x0 and returns
/// x0. Accepts any 4-byte aligned code slice (`ADR` is byte-granular; callers
/// testing `ADRP` directly may still pass a 4 KiB aligned buffer).
pub fn call(code: []const u32, arg0: u64, step_limit: u64, stats: ?*Stats) Error!u64 {
    var native_stack: [512]u64 align(16) = undefined;
    const stack_top = @intFromPtr(&native_stack) + @sizeOf(@TypeOf(native_stack));
    var m = Machine{
        .x = @splat(poison),
        .sp = stack_top,
        .v = @splat(poison),
        .pc = @intFromPtr(code.ptr),
    };
    for (19..30) |r| m.x[r] = 0x5AFE_0000 + r;
    m.x[0] = arg0;
    m.x[30] = return_sentinel;

    const first = @intFromPtr(code.ptr);
    const last = first + code.len * 4;
    var steps: u64 = 0;
    var host_calls: u64 = 0;
    defer if (stats) |out| {
        out.* = .{ .steps = steps, .host_calls = host_calls };
    };
    while (m.pc != return_sentinel) : (steps += 1) {
        if (steps == step_limit) return error.StepLimit;
        if (m.pc < first or m.pc >= last or m.pc % 4 != 0) return error.PcOutOfRange;
        const word = code[(m.pc - first) / 4];
        if (word & 0xFFFFFC1F == 0xD63F0000) {
            hostCall(&m, m.reg(r5(word, 5)));
            host_calls += 1;
            m.pc += 4;
            continue;
        }
        try step(&m, word);
    }
    if (m.sp != stack_top) return error.CalleeSavedClobbered;
    for (19..30) |r| {
        if (m.x[r] != 0x5AFE_0000 + r) return error.CalleeSavedClobbered;
    }
    return m.x[0];
}

/// Calls a runtime helper. Every helper takes at most four integer or
/// pointer arguments and returns nothing or a 32-bit code, so one four-word
/// signature fits them all under the C calling convention.
fn hostCall(m: *Machine, target: u64) void {
    const function: HostFn = @ptrFromInt(target);
    const result = function(m.x[0], m.x[1], m.x[2], m.x[3]);
    for (1..18) |r| m.x[r] = poison;
    m.x[0] = (poison << 32) | (result & 0xFFFF_FFFF);
    for (0..8) |r| m.v[r] = poison;
    for (16..32) |r| m.v[r] = poison;
    m.flags = .{ .n = true, .z = true, .c = true, .v = true };
}

fn step(m: *Machine, word: u32) Error!void {
    const next = m.pc + 4;
    if (try branch(m, word)) return;
    m.pc = next;
    if (word & 0x1F800000 == 0x12800000) return moveWide(m, word);
    if (word & 0x1F800000 == 0x11000000) return addSubImmediate(m, word);
    if (word & 0x1F200000 == 0x0B000000) return addSubRegister(m, word);
    if (word & 0x1FE0FC00 == 0x1A000000) return addSubCarry(m, word);
    if (word & 0x1F000000 == 0x0A000000) return logical(m, word);
    if (word & 0xFFE08000 == 0x9B000000) {
        return m.setReg(r5(word, 0), m.reg(r5(word, 10)) +% m.reg(r5(word, 5)) *% m.reg(r5(word, 16)));
    }
    if (word & 0xFFE0FC00 == 0x9BC07C00) {
        const product = @as(u128, m.reg(r5(word, 5))) * m.reg(r5(word, 16));
        return m.setReg(r5(word, 0), @truncate(product >> 64));
    }
    if (word & 0xFFE0FC00 == 0x9B407C00) {
        const a: i64 = @bitCast(m.reg(r5(word, 5)));
        const b: i64 = @bitCast(m.reg(r5(word, 16)));
        const product: i128 = @as(i128, a) * @as(i128, b);
        return m.setReg(r5(word, 0), @bitCast(@as(i64, @truncate(product >> 64))));
    }
    if (word & 0xFFE08000 == 0x9B008000) {
        return m.setReg(r5(word, 0), m.reg(r5(word, 10)) -% m.reg(r5(word, 5)) *% m.reg(r5(word, 16)));
    }
    if (word & 0xFFE0F800 == 0x9AC00800) return divide(m, word);
    if (word & 0xFFE0F000 == 0x9AC02000) return shiftRegister(m, word);
    if (word & 0xFFFFFC00 == 0xDAC00C00) return m.setReg(r5(word, 0), @byteSwap(m.reg(r5(word, 5))));
    if (word & 0xFFFFFC00 == 0x5AC00800) {
        return m.setReg(r5(word, 0), @byteSwap(@as(u32, @truncate(m.reg(r5(word, 5))))));
    }
    if (word & 0xFFFFFC00 == 0xDAC01000) return m.setReg(r5(word, 0), @clz(m.reg(r5(word, 5))));
    if (word & 0xFFE00C10 == 0xFA400000) return conditionalCompare(m, word);
    if (word & 0x1F800000 == 0x13000000) return bitfield(m, word);
    if (word & 0xFFE00000 == 0x93C00000) return extract(m, word);
    if (word & 0xFFE0FC00 == 0x38206800) {
        return store(u8, m.regSp(r5(word, 5)) +% m.reg(r5(word, 16)), @truncate(m.reg(r5(word, 0))));
    }
    if (word & 0xFFE00800 == 0x9A800000) return conditionalSelect(m, word);
    if (word & 0x3A000000 == 0x28000000) return pair(m, word);
    if (word & 0x3B000000 == 0x39000000 or word & 0xFFE0FC00 == 0xB8A07800) return loadStore(m, word);
    return vector(m, word);
}

/// Handles control flow. Returns false when `word` is not a branch.
fn branch(m: *Machine, word: u32) Error!bool {
    // B and BL; BL also sets the link register.
    if (word & 0x7C000000 == 0x14000000) {
        if (word >> 31 == 1) m.x[30] = m.pc + 4;
        m.pc = offsetPc(m.pc, signExtend(field(word, 0, 26), 26) * 4);
        return true;
    }
    if (word & 0xFF000010 == 0x54000000) {
        const taken = m.holds(@intCast(field(word, 0, 4)));
        m.pc = if (taken) offsetPc(m.pc, signExtend(field(word, 5, 19), 19) * 4) else m.pc + 4;
        return true;
    }
    if (word & 0x7E000000 == 0x34000000) {
        var value = m.reg(r5(word, 0));
        if (word >> 31 == 0) value &= 0xFFFF_FFFF;
        const want_nonzero = field(word, 24, 1) == 1;
        const taken = (value != 0) == want_nonzero;
        m.pc = if (taken) offsetPc(m.pc, signExtend(field(word, 5, 19), 19) * 4) else m.pc + 4;
        return true;
    }
    if (word & 0x9F000000 == 0x90000000) {
        const pages = signExtend(field(word, 5, 19) << 2 | field(word, 29, 2), 21);
        m.setReg(r5(word, 0), offsetPc(m.pc & ~@as(u64, 0xFFF), pages * 4096));
        m.pc += 4;
        return true;
    }
    if (word & 0x9F000000 == 0x10000000) {
        const delta = signExtend(field(word, 5, 19) << 2 | field(word, 29, 2), 21);
        m.setReg(r5(word, 0), offsetPc(m.pc, delta));
        m.pc += 4;
        return true;
    }
    if (word & 0xFFFFFC1F == 0xD61F0000 or word & 0xFFFFFC1F == 0xD65F0000) {
        m.pc = m.reg(r5(word, 5));
        return true;
    }
    return false;
}

fn moveWide(m: *Machine, word: u32) Error!void {
    const shift: u6 = @intCast(field(word, 21, 2) * 16);
    const imm = @as(u64, field(word, 5, 16)) << shift;
    const rd = r5(word, 0);
    const wide = word >> 31 == 1;
    if (!wide and shift >= 32) return error.UnsupportedInstruction;
    var value: u64 = switch (field(word, 29, 2)) {
        0 => ~imm,
        2 => imm,
        3 => (m.reg(rd) & ~(@as(u64, 0xFFFF) << shift)) | imm,
        else => return error.UnsupportedInstruction,
    };
    if (!wide) value &= 0xFFFF_FFFF;
    m.setReg(rd, value);
}

fn addSubImmediate(m: *Machine, word: u32) Error!void {
    if (word >> 31 == 0) return error.UnsupportedInstruction;
    const imm = @as(u64, field(word, 10, 12)) << @intCast(field(word, 22, 1) * 12);
    const subtract = field(word, 30, 1) == 1;
    const set_flags = field(word, 29, 1) == 1;
    const operand = if (subtract) ~imm else imm;
    const result = m.addWithCarry(m.regSp(r5(word, 5)), operand, subtract, set_flags);
    if (set_flags) m.setReg(r5(word, 0), result) else m.setRegSp(r5(word, 0), result);
}

fn addSubRegister(m: *Machine, word: u32) Error!void {
    if (word >> 31 == 0 or field(word, 22, 2) != 0 or field(word, 10, 6) != 0) return error.UnsupportedInstruction;
    const subtract = field(word, 30, 1) == 1;
    const rhs = m.reg(r5(word, 16));
    const operand = if (subtract) ~rhs else rhs;
    const result = m.addWithCarry(m.reg(r5(word, 5)), operand, subtract, field(word, 29, 1) == 1);
    m.setReg(r5(word, 0), result);
}

fn addSubCarry(m: *Machine, word: u32) Error!void {
    if (word >> 31 == 0) return error.UnsupportedInstruction;
    const rhs = m.reg(r5(word, 16));
    const operand = if (field(word, 30, 1) == 1) ~rhs else rhs;
    const result = m.addWithCarry(m.reg(r5(word, 5)), operand, m.flags.c, field(word, 29, 1) == 1);
    m.setReg(r5(word, 0), result);
}

fn logical(m: *Machine, word: u32) Error!void {
    if (word >> 31 == 0 or field(word, 22, 2) != 0 or field(word, 10, 6) != 0) return error.UnsupportedInstruction;
    const lhs = m.reg(r5(word, 5));
    var rhs = m.reg(r5(word, 16));
    if (field(word, 21, 1) == 1) rhs = ~rhs;
    const opc = field(word, 29, 2);
    const result = switch (opc) {
        0, 3 => lhs & rhs,
        1 => lhs | rhs,
        else => lhs ^ rhs,
    };
    if (opc == 3) m.flags = .{ .n = result >> 63 == 1, .z = result == 0 };
    m.setReg(r5(word, 0), result);
}

/// UDIV and SDIV on X registers. Division by zero gives 0 and
/// INT64_MIN / -1 gives INT64_MIN, as on the CPU.
fn divide(m: *Machine, word: u32) Error!void {
    const n = m.reg(r5(word, 5));
    const d = m.reg(r5(word, 16));
    if (d == 0) return m.setReg(r5(word, 0), 0);
    if (field(word, 10, 1) == 0) return m.setReg(r5(word, 0), n / d);
    const sn: i64 = @bitCast(n);
    const sd: i64 = @bitCast(d);
    if (sn == std.math.minInt(i64) and sd == -1) return m.setReg(r5(word, 0), n);
    m.setReg(r5(word, 0), @bitCast(@divTrunc(sn, sd)));
}

/// LSLV, LSRV, and ASRV on X registers (shift amount taken mod 64).
fn shiftRegister(m: *Machine, word: u32) Error!void {
    const n = m.reg(r5(word, 5));
    const shift: u6 = @truncate(m.reg(r5(word, 16)));
    const result: u64 = switch (field(word, 10, 2)) {
        0 => n << shift,
        1 => n >> shift,
        2 => @bitCast(@as(i64, @bitCast(n)) >> shift),
        else => return error.UnsupportedInstruction,
    };
    m.setReg(r5(word, 0), result);
}

/// CCMP (register): compares when the condition holds, else loads NZCV.
fn conditionalCompare(m: *Machine, word: u32) Error!void {
    if (m.holds(@intCast(field(word, 12, 4)))) {
        _ = m.addWithCarry(m.reg(r5(word, 5)), ~m.reg(r5(word, 16)), true, true);
        return;
    }
    const nzcv = field(word, 0, 4);
    m.flags = .{ .n = nzcv & 8 != 0, .z = nzcv & 4 != 0, .c = nzcv & 2 != 0, .v = nzcv & 1 != 0 };
}

/// The LSL, LSR (UBFM) and ASR (SBFM) immediate aliases on X registers.
fn bitfield(m: *Machine, word: u32) Error!void {
    if (word >> 31 == 0 or field(word, 22, 1) == 0) return error.UnsupportedInstruction;
    const immr: u6 = @intCast(field(word, 16, 6));
    const imms: u6 = @intCast(field(word, 10, 6));
    const value = m.reg(r5(word, 5));
    const rd = r5(word, 0);
    switch (field(word, 29, 2)) {
        2 => {
            if (imms >= immr) {
                const width: u7 = @as(u7, imms - immr) + 1;
                const mask: u64 = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
                return m.setReg(rd, (value >> immr) & mask);
            }
            if (imms +% 1 != immr) return error.UnsupportedInstruction;
            return m.setReg(rd, value << (63 - imms));
        },
        0 => {
            if (imms < immr) return error.UnsupportedInstruction;
            const width: u7 = @as(u7, imms - immr) + 1;
            const sh: u6 = @intCast(64 - width);
            return m.setReg(rd, @bitCast(@as(i64, @bitCast((value >> immr) << sh)) >> sh));
        },
        else => return error.UnsupportedInstruction,
    }
}

/// EXTR Xd, Xn, Xm, #lsb.
fn extract(m: *Machine, word: u32) Error!void {
    const lsb: u7 = @intCast(field(word, 10, 6));
    const wide = (@as(u128, m.reg(r5(word, 5))) << 64) | m.reg(r5(word, 16));
    m.setReg(r5(word, 0), @truncate(wide >> lsb));
}

/// CSEL and CSINC.
fn conditionalSelect(m: *Machine, word: u32) Error!void {
    const increment = field(word, 10, 1) == 1;
    const other = m.reg(r5(word, 16));
    const value = if (m.holds(@intCast(field(word, 12, 4)))) m.reg(r5(word, 5)) else other +% @intFromBool(increment);
    m.setReg(r5(word, 0), value);
}

/// LDP and STP of X or Q registers, in offset, pre-index and post-index form.
fn pair(m: *Machine, word: u32) Error!void {
    const is_vector = field(word, 26, 1) == 1;
    // opc 2 selects X registers without V and Q registers with it.
    if (field(word, 30, 2) != 2) return error.UnsupportedInstruction;
    const size: u64 = if (is_vector) 16 else 8;
    const mode = field(word, 23, 2);
    if (mode == 0) return error.UnsupportedInstruction;
    const is_load = field(word, 22, 1) == 1;
    const rn = r5(word, 5);
    const rt = r5(word, 0);
    const rt2 = r5(word, 10);
    const delta = signExtend(field(word, 15, 7), 7) * @as(i64, @intCast(size));
    const base = m.regSp(rn);
    const addr = if (mode == 1) base else offsetPc(base, delta);
    if (is_vector) {
        if (is_load) {
            m.v[rt] = load(u128, addr);
            m.v[rt2] = load(u128, addr + 16);
        } else {
            store(u128, addr, m.v[rt]);
            store(u128, addr + 16, m.v[rt2]);
        }
    } else if (is_load) {
        m.setReg(rt, load(u64, addr));
        m.setReg(rt2, load(u64, addr + 8));
    } else {
        store(u64, addr, m.reg(rt));
        store(u64, addr + 8, m.reg(rt2));
    }
    if (mode != 2) m.setRegSp(rn, offsetPc(base, delta));
}

/// LDR/STR with an unsigned scaled offset (X, W and Q), and LDRSW indexed.
fn loadStore(m: *Machine, word: u32) Error!void {
    const rt = r5(word, 0);
    const base = m.regSp(r5(word, 5));
    if (word & 0xFFE0FC00 == 0xB8A07800) {
        const addr = base +% (m.reg(r5(word, 16)) << 2);
        return m.setReg(rt, @bitCast(@as(i64, load(i32, addr))));
    }
    const imm: u64 = field(word, 10, 12);
    switch (word & 0xFFC00000) {
        0xF9400000 => m.setReg(rt, load(u64, base + imm * 8)),
        0xF9000000 => store(u64, base + imm * 8, m.reg(rt)),
        0xB9400000 => m.setReg(rt, load(u32, base + imm * 4)),
        0xB9000000 => store(u32, base + imm * 4, @truncate(m.reg(rt))),
        0x3DC00000 => m.v[rt] = load(u128, base + imm * 16),
        0x3D800000 => store(u128, base + imm * 16, m.v[rt]),
        else => return error.UnsupportedInstruction,
    }
}

/// AND, ORR, EOR and MVN on 16-byte vectors.
fn vector(m: *Machine, word: u32) Error!void {
    const rd = r5(word, 0);
    const lhs = m.v[r5(word, 5)];
    if (word & 0xFFFFFC00 == 0x6E205800) {
        m.v[rd] = ~lhs;
        return;
    }
    const rhs = m.v[r5(word, 16)];
    m.v[rd] = switch (word & 0xFFE0FC00) {
        0x4E201C00 => lhs & rhs,
        0x4EA01C00 => lhs | rhs,
        0x6E201C00 => lhs ^ rhs,
        else => return error.UnsupportedInstruction,
    };
}

const testing = std.testing;

fn runWords(words: []const u32, arg0: u64) Error!u64 {
    var page: [64]u32 align(4096) = undefined;
    @memcpy(page[0..words.len], words);
    return call(page[0..words.len], arg0, 10_000, null);
}

test "simulator: move wide, add, sub and flags" {
    // movz x1, #0x1234, lsl #16 ; movk x1, #0xBEEF ; add x0, x0, x1 ; ret
    try testing.expectEqual(@as(u64, 0x1234BEEF + 5), try runWords(&.{ 0xD2A24681, 0xF297DDE1, 0x8B010000, 0xD65F03C0 }, 5));
    // movn x0, #0 ; ret
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), try runWords(&.{ 0x92800000, 0xD65F03C0 }, 0));
    // movz w0, #3 ; ret
    try testing.expectEqual(@as(u64, 3), try runWords(&.{ 0x52800060, 0xD65F03C0 }, poison));
    // subs x0, x0, #7 ; cset x0, lo ; ret   (borrow clears C)
    try testing.expectEqual(@as(u64, 1), try runWords(&.{ 0xF1001C00, 0x9A9F27E0, 0xD65F03C0 }, 6));
    try testing.expectEqual(@as(u64, 0), try runWords(&.{ 0xF1001C00, 0x9A9F27E0, 0xD65F03C0 }, 7));
    // cmp x0, #1 ; cset x0, lt ; ret   (signed)
    const signed_lt = [_]u32{ 0xF100041F, 0x9A9FA7E0, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 1), try runWords(&signed_lt, @bitCast(@as(i64, -5))));
    try testing.expectEqual(@as(u64, 0), try runWords(&signed_lt, 1));
    try testing.expectEqual(@as(u64, 1), try runWords(&signed_lt, 1 << 63));
}

test "simulator: carry chain, multiply and logical" {
    // movn x1, #0 ; adds x2, x0, x1 ; adc x0, xzr, xzr ; ret   (carry out of x0 + (2^64-1))
    const carry = [_]u32{ 0x92800001, 0xAB010002, 0x9A1F03E0, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 1), try runWords(&carry, 1));
    try testing.expectEqual(@as(u64, 0), try runWords(&carry, 0));
    // movn x1, #0 ; umulh x2, x0, x1 ; madd x0, x0, x1, x2 ; ret
    const mul = [_]u32{ 0x92800001, 0x9BC17C02, 0x9B010800, 0xD65F03C0 };
    const a: u64 = 0x1234_5678_9ABC_DEF0;
    const wide = @as(u128, a) * std.math.maxInt(u64);
    try testing.expectEqual(@as(u64, @truncate(wide >> 64)) +% @as(u64, @truncate(wide)), try runWords(&mul, a));
    // movz x1, #0xFF ; eor x2, x0, x1 ; orr x0, x2, x1 ; ret
    try testing.expectEqual(@as(u64, 0x1FF), try runWords(&.{ 0xD2801FE1, 0xCA010002, 0xAA010040, 0xD65F03C0 }, 0x1F0));
}

test "simulator: divide, multiply-subtract, byte reverse, count zeros and shifts" {
    // movz x1, #7 ; udiv x2, x0, x1 ; msub x0, x2, x1, x0 ; ret   (x0 % 7)
    const rem = [_]u32{ 0xD28000E1, 0x9AC10802, 0x9B018040, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 1000 % 7), try runWords(&rem, 1000));
    // udiv x0, x0, xzr ; ret
    try testing.expectEqual(@as(u64, 0), try runWords(&.{ 0x9ADF0800, 0xD65F03C0 }, 99));
    // movn x1, #0 ; sdiv x0, x0, x1 ; ret   (x0 / -1)
    const neg = [_]u32{ 0x92800001, 0x9AC10C00, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), try runWords(&neg, 5));
    try testing.expectEqual(@as(u64, 1) << 63, try runWords(&neg, 1 << 63));
    // rev x0, x0 ; ret
    try testing.expectEqual(@as(u64, 0xEFCDAB8967452301), try runWords(&.{ 0xDAC00C00, 0xD65F03C0 }, 0x0123456789ABCDEF));
    // clz x0, x0 ; ret
    try testing.expectEqual(@as(u64, 64), try runWords(&.{ 0xDAC01000, 0xD65F03C0 }, 0));
    try testing.expectEqual(@as(u64, 47), try runWords(&.{ 0xDAC01000, 0xD65F03C0 }, 0x1FFFF));
    // lsl x0, x0, #60 ; ret  and  lsr x0, x0, #60 ; ret  and  asr x0, x0, #63 ; ret
    try testing.expectEqual(@as(u64, 0xF) << 60, try runWords(&.{ 0xD3440C00, 0xD65F03C0 }, 0xFF));
    try testing.expectEqual(@as(u64, 0xA), try runWords(&.{ 0xD37CFC00, 0xD65F03C0 }, 0xA << 60));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), try runWords(&.{ 0x937FFC00, 0xD65F03C0 }, 1 << 63));
    // movz x1, #0xAB ; extr x0, x1, x0, #8 ; ret   (x1:x0 >> 8)
    try testing.expectEqual(@as(u64, 0xAB00_0000_0000_0012), try runWords(&.{ 0xD2801561, 0x93C02020, 0xD65F03C0 }, 0x1234));
    // movz x1, #5 ; cmp x0, x1 ; ccmp x0, x1, #0, ne ; cset x0, eq ; ret   (ccmp skipped when equal: Z from nzcv 0)
    const cc = [_]u32{ 0xD28000A1, 0xEB01001F, 0xFA411000, 0x9A9F17E0, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 0), try runWords(&cc, 5));
    try testing.expectEqual(@as(u64, 0), try runWords(&cc, 6));
    // movz x1, #5 ; cmp x0, x0 ; ccmp x0, x1, #0, eq ; cset x0, eq ; ret
    const chain = [_]u32{ 0xD28000A1, 0xEB00001F, 0xFA410000, 0x9A9F17E0, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 1), try runWords(&chain, 5));
    try testing.expectEqual(@as(u64, 0), try runWords(&chain, 6));
    // movz x1, #0x1FF ; movz x2, #3 ; strb w1, [x0, x2] ; ret
    var bytes = @as([8]u8, @splat(0));
    _ = try runWords(&.{ 0xD2803FE1, 0xD2800062, 0x38226801, 0xD65F03C0 }, @intFromPtr(&bytes));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0xFF, 0, 0, 0, 0 }, &bytes);
}

test "simulator: branches and compare-and-branch" {
    // cbz x0, +12 ; movz x0, #1 ; ret ; movz x0, #2 ; ret
    const code = [_]u32{ 0xB4000060, 0xD2800020, 0xD65F03C0, 0xD2800040, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 2), try runWords(&code, 0));
    try testing.expectEqual(@as(u64, 1), try runWords(&code, 9));
    // cbnz w0, +12 with only the high half set: not taken
    const narrow = [_]u32{ 0x35000060, 0xD2800020, 0xD65F03C0, 0xD2800040, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 1), try runWords(&narrow, 1 << 40));
    try testing.expectEqual(@as(u64, 2), try runWords(&narrow, 1));
    // b +8 ; (skipped) ; ret
    try testing.expectEqual(@as(u64, 4), try runWords(&.{ 0x14000002, 0xD2800020, 0xD65F03C0 }, 4));
    // mov x9, x30 ; bl +12 ; mov x30, x9 ; ret ; add x0, x0, #1 ; ret   (a local call and return)
    const local = [_]u32{ 0xAA1E03E9, 0x94000003, 0xAA0903FE, 0xD65F03C0, 0x91000400, 0xD65F03C0 };
    try testing.expectEqual(@as(u64, 8), try runWords(&local, 7));
}

test "simulator: pairs, vectors and memory through host addresses" {
    var slots: [4]u128 align(32) = .{ 0x0F0F, 0xFF00, 0x1111, 0x2222 };
    // ldp q0, q1, [x0] ; ldp q2, q3, [x0, #32] ; eor v0, v0, v2 ; mvn v1, v1 ;
    // stp q0, q1, [x0, #32]! ; ret
    const code = [_]u32{ 0xAD400400, 0xAD410C02, 0x6E221C00, 0x6E205821, 0xAD810400, 0xD65F03C0 };
    try testing.expectEqual(@intFromPtr(&slots) + 32, try runWords(&code, @intFromPtr(&slots)));
    try testing.expectEqual(@as(u128, 0x0F0F ^ 0x1111), slots[2]);
    try testing.expectEqual(~@as(u128, 0xFF00), slots[3]);
    try testing.expectEqual(@as(u128, 0x0F0F), slots[0]);
}

test "simulator: host calls pass x0..x3 and poison scratch registers" {
    const Host = struct {
        fn sum(a: *const u64, b: *const u64, out: *u64) callconv(.c) void {
            out.* = a.* +% b.*;
        }
    };
    var cells = [_]u64{ 40, 2, 0, @intFromPtr(&Host.sum) };
    // stp x29, x30, [sp, #-16]! ; mov x9, x0 ; ldr x16, [x9, #24] ; add x1, x9, #8 ; add x2, x9, #16 ;
    // blr x16 ; ldp x29, x30, [sp], #16 ; ret
    const code = [_]u32{
        0xA9BF7BFD, 0xAA0003E9, 0xF9400D30, 0x91002121, 0x91004122, 0xD63F0200, 0xA8C17BFD, 0xD65F03C0,
    };
    var stats: Stats = .{};
    var page: [16]u32 align(4096) = undefined;
    @memcpy(page[0..code.len], &code);
    _ = try call(page[0..code.len], @intFromPtr(&cells), 100, &stats);
    try testing.expectEqual(@as(u64, 42), cells[2]);
    try testing.expectEqual(@as(u64, 1), stats.host_calls);
    try testing.expectEqual(@as(u64, 8), stats.steps);
}

test "simulator: rejects unknown encodings, wild branches, runaway code and ABI violations" {
    try testing.expectError(error.UnsupportedInstruction, runWords(&.{ 0x1E602820, 0xD65F03C0 }, 0)); // fadd
    try testing.expectError(error.UnsupportedInstruction, runWords(&.{ 0x0B010000, 0xD65F03C0 }, 0)); // add w0
    try testing.expectError(error.PcOutOfRange, runWords(&.{0xD2800020}, 0)); // runs off the end
    try testing.expectError(error.PcOutOfRange, runWords(&.{ 0xD2800029, 0xD61F0120 }, 0)); // br to 1
    try testing.expectError(error.StepLimit, runWords(&.{0x14000000}, 0)); // b .
    // movz x19, #0 ; ret: clobbers a callee-saved register
    try testing.expectError(error.CalleeSavedClobbered, runWords(&.{ 0xD2800013, 0xD65F03C0 }, 0));
    // sub sp, sp, #16 ; ret: unbalanced stack
    try testing.expectError(error.CalleeSavedClobbered, runWords(&.{ 0xD10043FF, 0xD65F03C0 }, 0));
}
