//! User-mode x86-64 simulator for the instruction subset the JIT emits.
//!
//! It executes machine code produced by `jit.assembleX86_64` on any host, so
//! the x86-64 backend is run and checked on machines that are not x86-64.
//! Data addresses are host addresses: loads and stores touch the real
//! `JitContext`, EVM stack, EVM memory and jump table. A `call` leaves the
//! simulated code and calls the host function at the target address (a
//! runtime helper) with rdi, rsi, rdx, rcx, after checking that rsp is
//! 16-byte aligned as the System V ABI requires. It then poisons every
//! caller-saved register and marks the flags undefined, so code that wrongly
//! keeps a value or a flag across a call fails.
//!
//! Flags are tracked as defined or undefined: an instruction that leaves
//! them undefined on real hardware (mul, imul, div, bsr) makes any later
//! adc, sbb, jcc or setcc an error until an instruction defines them again.
//!
//! Every instruction is decoded strictly: an encoding outside the supported
//! subset is an error, never a guess.

const std = @import("std");

pub const Error = error{
    UnsupportedInstruction,
    /// A branch, fall-through or instruction fetch left the code.
    PcOutOfRange,
    StepLimit,
    /// The function returned with a different rsp, or a changed rbx, rbp or
    /// r12..r15.
    CalleeSavedClobbered,
    /// A conditional instruction read flags no instruction had defined.
    UndefinedFlags,
    /// rsp was not a multiple of 16 at a helper call.
    MisalignedCall,
    /// DIV by zero or with a quotient wider than 64 bits.
    DivideError,
};

const HostFn = *const fn (u64, u64, u64, u64) callconv(.c) u64;

const poison: u64 = 0xBAD0_BAD0_BAD0_BAD0;
/// Return address of the outermost frame; never a real code address.
const return_sentinel: u64 = 8;

pub const Stats = struct { steps: u64 = 0, host_calls: u64 = 0 };

const rax = 0;
const rcx = 1;
const rdx = 2;
const rbx = 3;
const rsp = 4;
const rbp = 5;
const rsi = 6;
const rdi = 7;

const callee_saved = [_]u4{ rbx, rbp, 12, 13, 14, 15 };

const Flags = struct { c: bool = false, z: bool = false, s: bool = false, o: bool = false };

/// An r/m operand: a register or a host address.
const Rm = union(enum) { reg: u4, mem: u64 };

const ModRm = struct { reg: u4, rm: Rm, rip_relative: bool = false };

fn load(comptime T: type, addr: u64) T {
    return @as(*align(1) const T, @ptrFromInt(addr)).*;
}

fn store(comptime T: type, addr: u64, value: T) void {
    @as(*align(1) T, @ptrFromInt(addr)).* = value;
}

const Machine = struct {
    r: [16]u64,
    xmm: [16]u128,
    flags: Flags = .{},
    flags_defined: bool = false,
    /// The code being executed and the host address of its first byte.
    code: []const u8,
    first: u64,
    /// Offset of the next byte to decode.
    at: usize,
    host_calls: u64 = 0,
    done: bool = false,

    fn byte(self: *Machine) Error!u8 {
        if (self.at >= self.code.len) return error.PcOutOfRange;
        defer self.at += 1;
        return self.code[self.at];
    }

    fn int(self: *Machine, comptime T: type) Error!T {
        const size = @sizeOf(T);
        if (self.code.len - self.at < size) return error.PcOutOfRange;
        defer self.at += size;
        return std.mem.readInt(T, self.code[self.at..][0..size], .little);
    }

    fn rip(self: *const Machine) u64 {
        return self.first + self.at;
    }

    fn jumpTo(self: *Machine, target: u64) Error!void {
        if (target < self.first or target >= self.first + self.code.len) return error.PcOutOfRange;
        self.at = @intCast(target - self.first);
    }

    fn jumpRel(self: *Machine, delta: i32) Error!void {
        try self.jumpTo(self.rip() +% @as(u64, @bitCast(@as(i64, delta))));
    }

    fn modrm(self: *Machine, rex: u8) Error!ModRm {
        const b = try self.byte();
        const mod = b >> 6;
        const reg: u4 = @intCast((b >> 3 & 7) | (rex & 4) << 1);
        const low = b & 7;
        if (mod == 3) return .{ .reg = reg, .rm = .{ .reg = @intCast(low | (rex & 1) << 3) } };
        var addr: u64 = undefined;
        if (low == 4) {
            const sib = try self.byte();
            const index = (sib >> 3 & 7) | (rex & 2) << 2;
            if (sib & 7 == 5 and mod == 0) return error.UnsupportedInstruction;
            addr = self.r[(sib & 7) | (rex & 1) << 3];
            if (index != 4) addr +%= self.r[index] << @intCast(sib >> 6);
        } else if (low == 5 and mod == 0) {
            // RIP-relative: valid here only when no immediate follows.
            const delta = try self.int(i32);
            return .{ .reg = reg, .rm = .{ .mem = self.rip() +% @as(u64, @bitCast(@as(i64, delta))) }, .rip_relative = true };
        } else {
            addr = self.r[low | (rex & 1) << 3];
        }
        const disp: i64 = switch (mod) {
            1 => try self.int(i8),
            2 => try self.int(i32),
            else => 0,
        };
        return .{ .reg = reg, .rm = .{ .mem = addr +% @as(u64, @bitCast(disp)) } };
    }

    fn read(self: *const Machine, rm: Rm) u64 {
        return switch (rm) {
            .reg => |index| self.r[index],
            .mem => |addr| load(u64, addr),
        };
    }

    fn write(self: *Machine, rm: Rm, value: u64) void {
        switch (rm) {
            .reg => |index| self.r[index] = value,
            .mem => |addr| store(u64, addr, value),
        }
    }

    fn setLogicFlags(self: *Machine, result: u64) void {
        self.flags = .{ .z = result == 0, .s = result >> 63 == 1 };
        self.flags_defined = true;
    }

    /// One of the eight two-operand ALU operations, by its /digit.
    fn alu(self: *Machine, op: u8, a: u64, b: u64) Error!u64 {
        const carry_in: u64 = switch (op) {
            2, 3 => blk: {
                if (!self.flags_defined) return error.UndefinedFlags;
                break :blk @intFromBool(self.flags.c);
            },
            else => 0,
        };
        switch (op) {
            0, 2 => {
                const wide = @as(u128, a) + b + carry_in;
                const result: u64 = @truncate(wide);
                self.flags = .{
                    .c = wide >> 64 != 0,
                    .z = result == 0,
                    .s = result >> 63 == 1,
                    .o = ((a ^ result) & (b ^ result)) >> 63 == 1,
                };
                self.flags_defined = true;
                return result;
            },
            3, 5, 7 => {
                const result = a -% b -% carry_in;
                self.flags = .{
                    .c = @as(u128, a) < @as(u128, b) + carry_in,
                    .z = result == 0,
                    .s = result >> 63 == 1,
                    .o = ((a ^ b) & (a ^ result)) >> 63 == 1,
                };
                self.flags_defined = true;
                return result;
            },
            1, 4, 6 => {
                const result = switch (op) {
                    1 => a | b,
                    4 => a & b,
                    else => a ^ b,
                };
                self.setLogicFlags(result);
                return result;
            },
            else => return error.UnsupportedInstruction,
        }
    }

    fn holds(self: *const Machine, cond: u8) Error!bool {
        if (!self.flags_defined) return error.UndefinedFlags;
        const f = self.flags;
        const base = switch (cond >> 1) {
            0 => f.o,
            1 => f.c,
            2 => f.z,
            3 => f.c or f.z,
            4 => f.s,
            6 => f.s != f.o,
            7 => f.z or f.s != f.o,
            else => return error.UnsupportedInstruction,
        };
        return if (cond & 1 == 1) !base else base;
    }

    fn push(self: *Machine, value: u64) void {
        self.r[rsp] -%= 8;
        store(u64, self.r[rsp], value);
    }

    fn pop(self: *Machine) u64 {
        defer self.r[rsp] +%= 8;
        return load(u64, self.r[rsp]);
    }

    /// Calls a runtime helper. Every helper takes at most four integer or
    /// pointer arguments and returns nothing or a 32-bit code, so one
    /// four-word signature fits them all under the C calling convention.
    fn hostCall(self: *Machine, target: u64) Error!void {
        if (self.r[rsp] % 16 != 0) return error.MisalignedCall;
        const function: HostFn = @ptrFromInt(target);
        const result = function(self.r[rdi], self.r[rsi], self.r[rdx], self.r[rcx]);
        for ([_]u4{ rcx, rdx, rsi, rdi, 8, 9, 10, 11 }) |index| self.r[index] = poison;
        self.r[rax] = (poison << 32) | (result & 0xFFFF_FFFF);
        self.xmm = @splat(poison);
        self.flags_defined = false;
        self.host_calls += 1;
    }

    fn step(self: *Machine) Error!void {
        var op = try self.byte();
        const rep = op == 0xF3;
        if (rep) op = try self.byte();
        var rex: u8 = 0;
        if (op & 0xF0 == 0x40) {
            rex = op;
            op = try self.byte();
        }
        const wide = rex & 8 != 0;
        if (op == 0x0F) return self.stepTwoByte(rex, rep);
        if (rep) return error.UnsupportedInstruction;
        switch (op) {
            0x01, 0x09, 0x11, 0x19, 0x21, 0x29, 0x31, 0x39 => {
                const m = try self.operands(rex, true);
                const result = try self.alu(op >> 3, self.read(m.rm), self.r[m.reg]);
                if (op != 0x39) self.write(m.rm, result);
            },
            0x03, 0x0B, 0x13, 0x1B, 0x23, 0x2B, 0x33, 0x3B => {
                const m = try self.operands(rex, true);
                const result = try self.alu(op >> 3, self.r[m.reg], self.read(m.rm));
                if (op != 0x3B) self.r[m.reg] = result;
            },
            0x81, 0x83 => {
                const m = try self.operands(rex, true);
                const imm: i64 = if (op == 0x83) try self.int(i8) else try self.int(i32);
                const digit: u8 = m.reg & 7;
                const result = try self.alu(digit, self.read(m.rm), @bitCast(imm));
                if (digit != 7) self.write(m.rm, result);
            },
            0x85 => {
                const m = try self.operands(rex, false);
                if (m.rm != .reg) return error.UnsupportedInstruction;
                const both = self.r[m.rm.reg] & self.r[m.reg];
                if (wide) return self.setLogicFlags(both);
                const low: u32 = @truncate(both);
                self.flags = .{ .z = low == 0, .s = low >> 31 == 1 };
                self.flags_defined = true;
            },
            0x88 => {
                const m = try self.operands(rex, false);
                // Without REX, registers 4..7 would be ah, ch, dh, bh.
                if (m.rm != .mem or wide or (rex == 0 and m.reg >= 4)) return error.UnsupportedInstruction;
                store(u8, m.rm.mem, @truncate(self.r[m.reg]));
            },
            0x89 => {
                const m = try self.operands(rex, false);
                if (wide) return self.write(m.rm, self.r[m.reg]);
                if (m.rm != .mem) return error.UnsupportedInstruction;
                store(u32, m.rm.mem, @truncate(self.r[m.reg]));
            },
            0x8B => {
                const m = try self.operands(rex, false);
                if (wide) {
                    self.r[m.reg] = self.read(m.rm);
                } else {
                    self.r[m.reg] = switch (m.rm) {
                        .reg => |r| @as(u32, @truncate(self.r[r])),
                        .mem => |addr| load(u32, addr),
                    };
                }
            },
            0x8D => {
                if (!wide) return error.UnsupportedInstruction;
                const m = try self.modrm(rex);
                if (m.rm != .mem) return error.UnsupportedInstruction;
                self.r[m.reg] = m.rm.mem;
            },
            0x63 => {
                const m = try self.operands(rex, true);
                if (m.rm != .mem) return error.UnsupportedInstruction;
                self.r[m.reg] = @bitCast(@as(i64, load(i32, m.rm.mem)));
            },
            0xB8...0xBF => {
                const reg = (op & 7) | (rex & 1) << 3;
                self.r[reg] = if (wide) try self.int(u64) else try self.int(u32);
            },
            0xC7 => {
                const m = try self.operands(rex, true);
                if (m.reg & 7 != 0) return error.UnsupportedInstruction;
                self.write(m.rm, @bitCast(@as(i64, try self.int(i32))));
            },
            0x99 => {
                if (!wide) return error.UnsupportedInstruction;
                const v: i64 = @bitCast(self.r[rax]);
                self.r[rdx] = @bitCast(v >> 63);
            },
            0xC1, 0xD3 => {
                const m = try self.operands(rex, true);
                const raw_count: u8 = if (op == 0xC1) try self.byte() else @truncate(self.r[1]);
                const shift: u6 = @truncate(raw_count);
                const val = self.read(m.rm);
                const res: u64 = switch (m.reg & 7) {
                    4 => val << shift,
                    5 => val >> shift,
                    7 => @bitCast(@as(i64, @bitCast(val)) >> shift),
                    else => return error.UnsupportedInstruction,
                };
                self.write(m.rm, res);
                self.flags_defined = false;
            },
            0xF7 => try self.unaryGroup(rex),
            0x50...0x57 => {
                if (wide) return error.UnsupportedInstruction;
                self.push(self.r[(op & 7) | (rex & 1) << 3]);
            },
            0x58...0x5F => {
                if (wide) return error.UnsupportedInstruction;
                self.r[(op & 7) | (rex & 1) << 3] = self.pop();
            },
            0xC3 => {
                const target = self.pop();
                if (target == return_sentinel) {
                    self.done = true;
                    return;
                }
                try self.jumpTo(target);
            },
            0xE8 => {
                const delta = try self.int(i32);
                self.push(self.rip());
                try self.jumpRel(delta);
            },
            0xE9 => try self.jumpRel(try self.int(i32)),
            0xFF => {
                if (wide) return error.UnsupportedInstruction;
                const m = try self.modrm(rex);
                if (m.rip_relative) return error.UnsupportedInstruction;
                switch (m.reg & 7) {
                    2 => try self.hostCall(self.read(m.rm)),
                    4 => {
                        if (m.rm != .reg) return error.UnsupportedInstruction;
                        try self.jumpTo(self.r[m.rm.reg]);
                    },
                    else => return error.UnsupportedInstruction,
                }
            },
            else => return error.UnsupportedInstruction,
        }
    }

    /// ModRM operands of an instruction that is not RIP-relative and, when
    /// `need_wide`, has REX.W.
    fn operands(self: *Machine, rex: u8, need_wide: bool) Error!ModRm {
        if (need_wide and rex & 8 == 0) return error.UnsupportedInstruction;
        const m = try self.modrm(rex);
        if (m.rip_relative) return error.UnsupportedInstruction;
        return m;
    }

    /// 0xF7: NOT (/2), MUL (/4), DIV (/6).
    fn unaryGroup(self: *Machine, rex: u8) Error!void {
        const m = try self.operands(rex, true);
        const value = self.read(m.rm);
        switch (m.reg & 7) {
            2 => self.write(m.rm, ~value),
            3 => {
                self.write(m.rm, 0 -% value);
                self.flags_defined = false;
            },
            4 => {
                const product = @as(u128, self.r[rax]) * value;
                self.r[rax] = @truncate(product);
                self.r[rdx] = @truncate(product >> 64);
                self.flags_defined = false;
            },
            5 => {
                const a_i: i128 = @as(i64, @bitCast(self.r[rax]));
                const b_i: i128 = @as(i64, @bitCast(value));
                const product: u128 = @bitCast(a_i * b_i);
                self.r[rax] = @truncate(product);
                self.r[rdx] = @truncate(product >> 64);
                self.flags_defined = false;
            },
            6 => {
                const dividend = @as(u128, self.r[rdx]) << 64 | self.r[rax];
                if (value == 0 or dividend / value > std.math.maxInt(u64)) return error.DivideError;
                self.r[rax] = @intCast(dividend / value);
                self.r[rdx] = @intCast(dividend % value);
                self.flags_defined = false;
            },
            7 => {
                const dividend: i128 = @bitCast((@as(u128, self.r[rdx]) << 64) | self.r[rax]);
                const divisor: i128 = @as(i64, @bitCast(value));
                if (divisor == 0) return error.DivideError;
                const q = @divTrunc(dividend, divisor);
                const r = @rem(dividend, divisor);
                if (q < std.math.minInt(i64) or q > std.math.maxInt(i64)) return error.DivideError;
                self.r[rax] = @bitCast(@as(i64, @intCast(q)));
                self.r[rdx] = @bitCast(@as(i64, @intCast(r)));
                self.flags_defined = false;
            },
            else => return error.UnsupportedInstruction,
        }
    }

    fn stepTwoByte(self: *Machine, rex: u8, rep: bool) Error!void {
        const op = try self.byte();
        const wide = rex & 8 != 0;
        if (rep) {
            if (op == 0xBD) {
                // LZCNT r64, r/m64: returns leading zero count (64 for 0), CF=(src==0), ZF=(dst==0).
                const m = try self.operands(rex, true);
                const value = self.read(m.rm);
                const cnt: u64 = @clz(value);
                self.r[m.reg] = cnt;
                self.flags = .{ .c = value == 0, .z = cnt == 0 };
                self.flags_defined = true;
                return;
            }
            // MOVDQU load (6F) and store (7F).
            if (op != 0x6F and op != 0x7F) return error.UnsupportedInstruction;
            const m = try self.operands(rex, false);
            if (m.rm != .mem or wide) return error.UnsupportedInstruction;
            if (op == 0x6F) self.xmm[m.reg] = load(u128, m.rm.mem) else store(u128, m.rm.mem, self.xmm[m.reg]);
            return;
        }
        switch (op) {
            0x18 => {
                // PREFETCHT0 m8 (/1) fetches a cache line: no register, flag or
                // memory changes, and no fault whatever the address.
                const m = try self.modrm(rex);
                if (m.rm != .mem or m.reg != 1) return error.UnsupportedInstruction;
            },
            0x38 => {
                // MOVBE load (0F 38 F0) and store (0F 38 F1), 32-bit (zero-extended) or 64-bit.
                const op3 = try self.byte();
                if (op3 != 0xF0 and op3 != 0xF1) return error.UnsupportedInstruction;
                const m = try self.operands(rex, false);
                if (m.rm != .mem) return error.UnsupportedInstruction;
                if (op3 == 0xF0) {
                    self.r[m.reg] = if (wide) @byteSwap(load(u64, m.rm.mem)) else @byteSwap(load(u32, m.rm.mem));
                } else if (wide) {
                    store(u64, m.rm.mem, @byteSwap(self.r[m.reg]));
                } else {
                    store(u32, m.rm.mem, @byteSwap(@as(u32, @truncate(self.r[m.reg]))));
                }
            },
            0x40...0x4F => {
                const m = try self.operands(rex, true);
                if (try self.holds(op & 0xF)) self.r[m.reg] = self.read(m.rm);
            },
            0x57 => {
                // XORPS xmm, xmm.
                const m = try self.operands(rex, false);
                if (m.rm != .reg or wide) return error.UnsupportedInstruction;
                self.xmm[m.reg] ^= self.xmm[m.rm.reg];
            },
            0x80...0x8F => {
                const delta = try self.int(i32);
                if (try self.holds(op & 0xF)) try self.jumpRel(delta);
            },
            0x90...0x9F => {
                const m = try self.operands(rex, false);
                if (m.rm != .reg or rex == 0 or m.reg != 0) return error.UnsupportedInstruction;
                const bit: u64 = @intFromBool(try self.holds(op & 0xF));
                self.r[m.rm.reg] = (self.r[m.rm.reg] & ~@as(u64, 0xFF)) | bit;
            },
            0xAF => {
                const m = try self.operands(rex, true);
                self.r[m.reg] *%= self.read(m.rm);
                self.flags_defined = false;
            },
            0xA4, 0xA5, 0xAC, 0xAD => {
                const m = try self.operands(rex, true);
                const raw_count: u8 = if (op == 0xA4 or op == 0xAC) try self.byte() else @truncate(self.r[1]);
                const shift: u6 = @truncate(raw_count);
                const dst = self.read(m.rm);
                const src = self.r[m.reg];
                const res: u64 = if (shift == 0) dst else if (op == 0xA4 or op == 0xA5)
                    (dst << shift) | (src >> @intCast(64 - @as(u7, shift)))
                else
                    (dst >> shift) | (src << @intCast(64 - @as(u7, shift)));
                self.write(m.rm, res);
                self.flags_defined = false;
            },
            0xB6 => {
                const m = try self.operands(rex, true);
                self.r[m.reg] = switch (m.rm) {
                    .reg => |reg| self.r[reg] & 0xFF,
                    .mem => |addr| load(u8, addr),
                };
            },
            0xBD => {
                const m = try self.operands(rex, true);
                const value = self.read(m.rm);
                // The destination is undefined for a zero source.
                self.r[m.reg] = if (value == 0) poison else 63 - @as(u64, @clz(value));
                self.flags_defined = false;
            },
            0xC8...0xCF => {
                const reg = (op & 7) | (rex & 1) << 3;
                self.r[reg] = if (wide) @byteSwap(self.r[reg]) else @byteSwap(@as(u32, @truncate(self.r[reg])));
            },
            else => return error.UnsupportedInstruction,
        }
    }
};

/// Calls the function at the start of `code` with `arg0` in rdi and returns
/// rax. The code is position independent, so it runs where it is.
pub fn call(code: []const u8, arg0: u64, step_limit: u64, stats: ?*Stats) Error!u64 {
    var native_stack: [512]u64 align(16) = undefined;
    const stack_top = @intFromPtr(&native_stack) + @sizeOf(@TypeOf(native_stack));
    var m = Machine{
        .r = @splat(poison),
        .xmm = @splat(poison),
        .code = code,
        .first = @intFromPtr(code.ptr),
        .at = 0,
    };
    for (callee_saved) |index| m.r[index] = 0x5AFE_0000 + @as(u64, index);
    m.r[rdi] = arg0;
    // As after a `call`: the return address is on the stack, so rsp is 8
    // below a 16-byte boundary.
    m.r[rsp] = stack_top;
    m.push(return_sentinel);

    var steps: u64 = 0;
    defer if (stats) |out| {
        out.* = .{ .steps = steps, .host_calls = m.host_calls };
    };
    while (!m.done) : (steps += 1) {
        if (steps == step_limit) return error.StepLimit;
        try m.step();
    }
    if (m.r[rsp] != stack_top) return error.CalleeSavedClobbered;
    for (callee_saved) |index| {
        if (m.r[index] != 0x5AFE_0000 + @as(u64, index)) return error.CalleeSavedClobbered;
    }
    return m.r[rax];
}

/// x86-64 machine code from `jit.assembleX86_64`, runnable in the simulator
/// under the same guard as a native `Program`. `jit` is the JIT namespace
/// (the standalone module, or the one compiled into the EVM).
pub fn Loaded(comptime jit: type) type {
    return struct {
        const Self = @This();

        /// Simulator steps allowed per run; far above any test program.
        const step_limit = 1 << 34;

        allocator: std.mem.Allocator,
        assembly: jit.X86_64Assembly,
        stats: ?*Stats = null,
        /// The program and its options, for the Tier 3 cross-check.
        code: []const u8,
        options: jit.Options,

        const tier3 = @import("tier3_check.zig").Check(jit);

        /// Returns null when the code is ineligible. `code` must outlive the result.
        pub fn init(allocator: std.mem.Allocator, code: []const u8, options: jit.Options) !?Self {
            const assembly = (try jit.assembleX86_64(allocator, code, options)) orelse return null;
            return .{ .allocator = allocator, .assembly = assembly, .code = code, .options = options };
        }

        /// Assembles with explicit x86-64 CPU feature flags (`use_movbe`, `use_lzcnt`)
        /// so tests exercise both baseline and MOVBE/LZCNT codegen in the simulator on every host.
        pub fn initWithFeatures(
            allocator: std.mem.Allocator,
            code: []const u8,
            options: jit.Options,
            use_movbe: bool,
            use_lzcnt: bool,
        ) !?Self {
            const kinds = jit.analysis.kindTable(options);
            const assembly = (try jit.assembleX86_64WithFeatures(
                allocator,
                code,
                options,
                &kinds,
                use_movbe,
                use_lzcnt,
            )) orelse return null;
            return .{ .allocator = allocator, .assembly = assembly, .code = code, .options = options };
        }

        pub fn deinit(self: *Self) void {
            self.assembly.deinit(self.allocator);
        }

        pub fn enter(self: *const Self, ctx: *jit.JitContext) Error!u32 {
            return @truncate(try call(self.assembly.code, @intFromPtr(ctx), step_limit, self.stats));
        }

        /// Runs the code in the simulator and, in an LLVM build, as Tier 3
        /// code on a shadow frame; the two must agree.
        pub fn run(self: *const Self, ctx: *jit.JitContext) !jit.ExitCode {
            var shadow = try tier3.start(self.allocator, self.code, self.options, ctx);
            defer shadow.deinit();
            const exit = try self.assembly.guard().run(ctx, self);
            try shadow.expectSame(ctx, exit);
            return exit;
        }
    };
}
