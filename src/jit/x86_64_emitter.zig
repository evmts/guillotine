//! x86-64 instruction encoder.
//!
//! Covers the instruction subset a 256-bit limb backend needs: 64-bit moves,
//! loads and stores with base+disp32 addressing, add/adc/sub/sbb/and/or/xor/
//! cmp (register, memory and immediate forms), mul, div, bsr, bswap, setcc,
//! push/pop, jumps, calls, RIP-relative lea, and 128-bit SSE loads/stores.
//! `x86_64_codegen.zig` builds the System V backend on it.
//! Encodings are checked against clang's assembler in the tests below.

const std = @import("std");
const invariant = @import("invariant.zig");

pub const Reg = enum(u4) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,

    fn low(self: Reg) u8 {
        return @backingInt(self) & 7;
    }

    fn ext(self: Reg) u8 {
        return @backingInt(self) >> 3;
    }
};

/// XMM registers 0-15.
pub const Xmm = u4;

/// Condition codes. Each pair differs in bit 0, so `invert` flips that bit.
pub const Cond = enum(u4) {
    o = 0,
    no = 1,
    b = 2,
    ae = 3,
    e = 4,
    ne = 5,
    be = 6,
    a = 7,
    s = 8,
    ns = 9,
    l = 12,
    ge = 13,
    le = 14,
    g = 15,

    pub fn invert(self: Cond) Cond {
        return switch (self) {
            .o => .no,
            .no => .o,
            .b => .ae,
            .ae => .b,
            .e => .ne,
            .ne => .e,
            .be => .a,
            .a => .be,
            .s => .ns,
            .ns => .s,
            .l => .ge,
            .ge => .l,
            .le => .g,
            .g => .le,
        };
    }
};

/// Two-operand ALU operations: the /digit for the 0x81 group and the opcode
/// for the `reg, r/m` form.
pub const Alu = enum(u8) {
    add = 0,
    @"or" = 1,
    adc = 2,
    sbb = 3,
    @"and" = 4,
    sub = 5,
    xor = 6,
    cmp = 7,

    fn rmFromReg(self: Alu) u8 {
        return @backingInt(self) * 8 + 1;
    }
};

pub const Error = error{ OutOfMemory, BranchOutOfRange };

pub const Emitter = struct {
    buf: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Emitter {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Emitter) void {
        self.buf.deinit(self.allocator);
    }

    pub fn offset(self: *const Emitter) u32 {
        return @intCast(self.buf.items.len);
    }

    pub fn bytes(self: *const Emitter) []const u8 {
        return self.buf.items;
    }

    inline fn ensure(self: *Emitter, n: usize) Error!void {
        if (self.buf.capacity - self.buf.items.len < n) {
            try self.grow(n);
        }
    }

    fn grow(self: *Emitter, n: usize) Error!void {
        @branchHint(.cold);
        try self.buf.ensureUnusedCapacity(self.allocator, n);
    }

    inline fn byteFast(self: *Emitter, b: u8) void {
        const len = self.buf.items.len;
        self.buf.items.ptr[len] = b;
        self.buf.items.len = len + 1;
    }

    inline fn imm32Fast(self: *Emitter, value: i32) void {
        const len = self.buf.items.len;
        invariant.assert(self.buf.capacity - len >= 4, "x86_64 emitter: imm32 write without reserved capacity");
        std.mem.writeInt(i32, self.buf.items.ptr[len..][0..4], value, .little);
        self.buf.items.len = len + 4;
    }

    inline fn imm64Fast(self: *Emitter, value: u64) void {
        const len = self.buf.items.len;
        invariant.assert(self.buf.capacity - len >= 8, "x86_64 emitter: imm64 write without reserved capacity");
        std.mem.writeInt(u64, self.buf.items.ptr[len..][0..8], value, .little);
        self.buf.items.len = len + 8;
    }

    inline fn byte(self: *Emitter, b: u8) Error!void {
        try self.ensure(1);
        self.byteFast(b);
    }

    inline fn imm32(self: *Emitter, value: i32) Error!void {
        try self.ensure(4);
        self.imm32Fast(value);
    }

    inline fn rexFast(self: *Emitter, w: bool, reg: u8, index: u8, base: u8) void {
        self.byteFast(0x40 | @as(u8, @intFromBool(w)) << 3 | (reg & 1) << 2 | (index & 1) << 1 | (base & 1));
    }

    inline fn modrmRegFast(self: *Emitter, reg: u8, rm: u8) void {
        self.byteFast(0xC0 | (reg & 7) << 3 | (rm & 7));
    }

    inline fn modrmMemFast(self: *Emitter, reg: u8, base: Reg, disp: i32) void {
        invariant.assert(self.buf.capacity - self.buf.items.len >= 6, "x86_64 emitter: ModRM+SIB lacks cap");
        const r = (reg & 7) << 3;
        const needs_sib = base.low() == 4;
        const fits8 = disp >= -128 and disp <= 127;
        const mode: u8 = if (disp == 0 and base.low() != 5) 0x00 else if (fits8) 0x40 else 0x80;
        self.byteFast(mode | r | (if (needs_sib) @as(u8, 4) else base.low()));
        if (needs_sib) self.byteFast(0x24);
        switch (mode) {
            0x40 => self.byteFast(@bitCast(@as(i8, @intCast(disp)))),
            0x80 => self.imm32Fast(disp),
            else => {},
        }
    }

    fn rex(self: *Emitter, w: bool, reg: u8, index: u8, base: u8) Error!void {
        try self.byte(0x40 | @as(u8, @intFromBool(w)) << 3 | (reg & 1) << 2 | (index & 1) << 1 | (base & 1));
    }

    fn modrmReg(self: *Emitter, reg: u8, rm: u8) Error!void {
        try self.byte(0xC0 | (reg & 7) << 3 | (rm & 7));
    }

    /// ModRM (+SIB) (+disp) for [base + disp]. `reg` is the 3-bit field.
    fn modrmMem(self: *Emitter, reg: u8, base: Reg, disp: i32) Error!void {
        try self.ensure(6);
        self.modrmMemFast(reg, base, disp);
    }

    /// MOV dst, src (64-bit).
    pub fn movRR(self: *Emitter, dst: Reg, src: Reg) Error!void {
        try self.ensure(3);
        self.rexFast(true, src.ext(), 0, dst.ext());
        self.byteFast(0x89);
        self.modrmRegFast(src.low(), dst.low());
    }

    /// MOV dst, imm64 (shortest form: mov r32, imm32 / mov r64, simm32 / movabs).
    pub fn movImm(self: *Emitter, dst: Reg, value: u64) Error!void {
        try self.ensure(10);
        if (value <= std.math.maxInt(u32)) {
            if (dst.ext() != 0) self.rexFast(false, 0, 0, 1);
            self.byteFast(0xB8 + dst.low());
            self.imm32Fast(@bitCast(@as(u32, @intCast(value))));
            return;
        }
        const signed: i64 = @bitCast(value);
        if (signed >= std.math.minInt(i32) and signed <= std.math.maxInt(i32)) {
            self.rexFast(true, 0, 0, dst.ext());
            self.byteFast(0xC7);
            self.modrmRegFast(0, dst.low());
            self.imm32Fast(@intCast(signed));
            return;
        }
        self.rexFast(true, 0, 0, dst.ext());
        self.byteFast(0xB8 + dst.low());
        self.imm64Fast(value);
    }

    /// MOV dst, [base + disp].
    pub fn load(self: *Emitter, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.ensure(8);
        self.rexFast(true, dst.ext(), 0, base.ext());
        self.byteFast(0x8B);
        self.modrmMemFast(dst.low(), base, disp);
    }

    /// MOV dst32, dword [base + disp] (zero-extends to 64 bits).
    pub fn load32(self: *Emitter, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.ensure(8);
        if (dst.ext() != 0 or base.ext() != 0) self.rexFast(false, dst.ext(), 0, base.ext());
        self.byteFast(0x8B);
        self.modrmMemFast(dst.low(), base, disp);
    }

    /// MOV [base + disp], src.
    pub fn store(self: *Emitter, base: Reg, disp: i32, src: Reg) Error!void {
        try self.ensure(8);
        self.rexFast(true, src.ext(), 0, base.ext());
        self.byteFast(0x89);
        self.modrmMemFast(src.low(), base, disp);
    }

    /// LEA dst, [base + disp].
    pub fn lea(self: *Emitter, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.ensure(8);
        self.rexFast(true, dst.ext(), 0, base.ext());
        self.byteFast(0x8D);
        self.modrmMemFast(dst.low(), base, disp);
    }

    /// op dst, src (64-bit register form).
    pub fn aluRR(self: *Emitter, op: Alu, dst: Reg, src: Reg) Error!void {
        try self.ensure(3);
        self.rexFast(true, src.ext(), 0, dst.ext());
        self.byteFast(op.rmFromReg());
        self.modrmRegFast(src.low(), dst.low());
    }

    /// op dst, [base + disp].
    pub fn aluRM(self: *Emitter, op: Alu, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.ensure(8);
        self.rexFast(true, dst.ext(), 0, base.ext());
        self.byteFast(op.rmFromReg() + 2);
        self.modrmMemFast(dst.low(), base, disp);
    }

    /// op dst, simm32.
    pub fn aluRI(self: *Emitter, op: Alu, dst: Reg, value: i32) Error!void {
        try self.ensure(7);
        self.rexFast(true, 0, 0, dst.ext());
        if (value >= -128 and value <= 127) {
            self.byteFast(0x83);
            self.modrmRegFast(@backingInt(op), dst.low());
            self.byteFast(@bitCast(@as(i8, @intCast(value))));
            return;
        }
        self.byteFast(0x81);
        self.modrmRegFast(@backingInt(op), dst.low());
        self.imm32Fast(value);
    }

    /// op [base + disp], src.
    pub fn aluMR(self: *Emitter, op: Alu, base: Reg, disp: i32, src: Reg) Error!void {
        try self.ensure(8);
        self.rexFast(true, src.ext(), 0, base.ext());
        self.byteFast(op.rmFromReg());
        self.modrmMemFast(src.low(), base, disp);
    }

    /// op qword [base + disp], simm32.
    pub fn aluMI(self: *Emitter, op: Alu, base: Reg, disp: i32, value: i32) Error!void {
        try self.ensure(12);
        self.rexFast(true, 0, 0, base.ext());
        if (value >= -128 and value <= 127) {
            self.byteFast(0x83);
            self.modrmMemFast(@backingInt(op), base, disp);
            self.byteFast(@bitCast(@as(i8, @intCast(value))));
            return;
        }
        self.byteFast(0x81);
        self.modrmMemFast(@backingInt(op), base, disp);
        self.imm32Fast(value);
    }

    /// MOVZX dst64, byte [base + disp].
    pub fn loadByteZero(self: *Emitter, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.rex(true, dst.ext(), 0, base.ext());
        try self.byte(0x0F);
        try self.byte(0xB6);
        try self.modrmMem(dst.low(), base, disp);
    }

    /// SHL dst, imm8 (64-bit).
    pub fn shlImm(self: *Emitter, dst: Reg, count: u6) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xC1);
        try self.modrmReg(4, dst.low());
        try self.byte(count);
    }

    /// SHR dst, imm8 (64-bit).
    pub fn shrImm(self: *Emitter, dst: Reg, count: u6) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xC1);
        try self.modrmReg(5, dst.low());
        try self.byte(count);
    }

    /// SAR dst, imm8 (64-bit).
    pub fn sarImm(self: *Emitter, dst: Reg, count: u6) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xC1);
        try self.modrmReg(7, dst.low());
        try self.byte(count);
    }

    /// SHL dst, cl (64-bit).
    pub fn shlCl(self: *Emitter, dst: Reg) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xD3);
        try self.modrmReg(4, dst.low());
    }

    /// SHR dst, cl (64-bit).
    pub fn shrCl(self: *Emitter, dst: Reg) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xD3);
        try self.modrmReg(5, dst.low());
    }

    /// SAR dst, cl (64-bit).
    pub fn sarCl(self: *Emitter, dst: Reg) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xD3);
        try self.modrmReg(7, dst.low());
    }

    /// SHLD dst, src, imm8 (64-bit): shift dst left, filling low bits from high bits of src.
    pub fn shldImm(self: *Emitter, dst: Reg, src: Reg, count: u6) Error!void {
        try self.rex(true, src.ext(), 0, dst.ext());
        try self.byte(0x0F);
        try self.byte(0xA4);
        try self.modrmReg(src.low(), dst.low());
        try self.byte(count);
    }

    /// SHRD dst, src, imm8 (64-bit): shift dst right, filling high bits from low bits of src.
    pub fn shrdImm(self: *Emitter, dst: Reg, src: Reg, count: u6) Error!void {
        try self.rex(true, src.ext(), 0, dst.ext());
        try self.byte(0x0F);
        try self.byte(0xAC);
        try self.modrmReg(src.low(), dst.low());
        try self.byte(count);
    }

    /// SHLD dst, src, cl (64-bit).
    pub fn shldCl(self: *Emitter, dst: Reg, src: Reg) Error!void {
        try self.rex(true, src.ext(), 0, dst.ext());
        try self.byte(0x0F);
        try self.byte(0xA5);
        try self.modrmReg(src.low(), dst.low());
    }

    /// SHRD dst, src, cl (64-bit).
    pub fn shrdCl(self: *Emitter, dst: Reg, src: Reg) Error!void {
        try self.rex(true, src.ext(), 0, dst.ext());
        try self.byte(0x0F);
        try self.byte(0xAD);
        try self.modrmReg(src.low(), dst.low());
    }

    /// CQO: sign-extend rax into rdx:rax.
    pub fn cqo(self: *Emitter) Error!void {
        try self.byte(0x48);
        try self.byte(0x99);
    }

    /// IDIV src: rax = rdx:rax / src, rdx = remainder (signed).
    pub fn idiv(self: *Emitter, src: Reg) Error!void {
        try self.rex(true, 0, 0, src.ext());
        try self.byte(0xF7);
        try self.modrmReg(7, src.low());
    }

    /// MOV qword [base + disp], simm32 (sign-extended to 64 bits).
    pub fn storeImm32(self: *Emitter, base: Reg, disp: i32, value: i32) Error!void {
        try self.rex(true, 0, 0, base.ext());
        try self.byte(0xC7);
        try self.modrmMem(0, base, disp);
        try self.imm32(value);
    }

    /// MOV dword [base + disp], src32.
    pub fn store32(self: *Emitter, base: Reg, disp: i32, src: Reg) Error!void {
        if (src.ext() != 0 or base.ext() != 0) try self.rex(false, src.ext(), 0, base.ext());
        try self.byte(0x89);
        try self.modrmMem(src.low(), base, disp);
    }

    /// MOV byte [base + disp], src8. REX makes sil/dil/r8b.. addressable.
    pub fn store8(self: *Emitter, base: Reg, disp: i32, src: Reg) Error!void {
        if (@backingInt(src) >= 4 or base.ext() != 0) try self.rex(false, src.ext(), 0, base.ext());
        try self.byte(0x88);
        try self.modrmMem(src.low(), base, disp);
    }

    /// TEST a, b (64-bit).
    pub fn testRR(self: *Emitter, a: Reg, b: Reg) Error!void {
        try self.rex(true, b.ext(), 0, a.ext());
        try self.byte(0x85);
        try self.modrmReg(b.low(), a.low());
    }

    /// TEST a32, b32.
    pub fn testRR32(self: *Emitter, a: Reg, b: Reg) Error!void {
        if (a.ext() != 0 or b.ext() != 0) try self.rex(false, b.ext(), 0, a.ext());
        try self.byte(0x85);
        try self.modrmReg(b.low(), a.low());
    }

    /// DIV src: rax = rdx:rax / src, rdx = remainder (unsigned).
    pub fn div(self: *Emitter, src: Reg) Error!void {
        try self.rex(true, 0, 0, src.ext());
        try self.byte(0xF7);
        try self.modrmReg(6, src.low());
    }

    /// BSR dst, src: index of the highest set bit; undefined for src == 0.
    pub fn bsr(self: *Emitter, dst: Reg, src: Reg) Error!void {
        try self.rex(true, dst.ext(), 0, src.ext());
        try self.byte(0x0F);
        try self.byte(0xBD);
        try self.modrmReg(dst.low(), src.low());
    }

    /// LZCNT dst, src (64-bit, requires LZCNT/ABM): leading zero count, 64 for src == 0.
    pub fn lzcnt(self: *Emitter, dst: Reg, src: Reg) Error!void {
        try self.byte(0xF3);
        try self.rex(true, dst.ext(), 0, src.ext());
        try self.byte(0x0F);
        try self.byte(0xBD);
        try self.modrmReg(dst.low(), src.low());
    }

    /// MOVBE dst, qword [base + disp] (requires MOVBE): 64-bit byte-swapping load.
    pub fn movbeLoad(self: *Emitter, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.ensure(10);
        self.rexFast(true, dst.ext(), 0, base.ext());
        self.byteFast(0x0F);
        self.byteFast(0x38);
        self.byteFast(0xF0);
        self.modrmMemFast(dst.low(), base, disp);
    }

    /// MOVBE dst32, dword [base + disp] (requires MOVBE): 32-bit byte-swapping load, zero-extended to 64 bits.
    pub fn movbeLoad32(self: *Emitter, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.ensure(10);
        if (dst.ext() != 0 or base.ext() != 0) self.rexFast(false, dst.ext(), 0, base.ext());
        self.byteFast(0x0F);
        self.byteFast(0x38);
        self.byteFast(0xF0);
        self.modrmMemFast(dst.low(), base, disp);
    }

    /// MOVBE qword [base + disp], src (requires MOVBE): 64-bit byte-swapping store.
    pub fn movbeStore(self: *Emitter, base: Reg, disp: i32, src: Reg) Error!void {
        try self.ensure(10);
        self.rexFast(true, src.ext(), 0, base.ext());
        self.byteFast(0x0F);
        self.byteFast(0x38);
        self.byteFast(0xF1);
        self.modrmMemFast(src.low(), base, disp);
    }

    /// BSWAP reg (64-bit).
    pub fn bswap(self: *Emitter, reg: Reg) Error!void {
        try self.rex(true, 0, 0, reg.ext());
        try self.byte(0x0F);
        try self.byte(0xC8 + reg.low());
    }

    /// BSWAP reg32 (zero-extends to 64 bits).
    pub fn bswap32(self: *Emitter, reg: Reg) Error!void {
        if (reg.ext() != 0) try self.rex(false, 0, 0, reg.ext());
        try self.byte(0x0F);
        try self.byte(0xC8 + reg.low());
    }

    /// NOT qword [base + disp].
    pub fn notMem(self: *Emitter, base: Reg, disp: i32) Error!void {
        try self.rex(true, 0, 0, base.ext());
        try self.byte(0xF7);
        try self.modrmMem(2, base, disp);
    }

    /// LEA dst, [rip + rel32] placeholder; returns the offset of the rel32
    /// field, which `patchRel32` points at a byte offset.
    pub fn leaRipPlaceholder(self: *Emitter, dst: Reg) Error!u32 {
        try self.rex(true, dst.ext(), 0, 0);
        try self.byte(0x8D);
        try self.byte(0x05 | dst.low() << 3);
        const at = self.offset();
        try self.imm32(0);
        return at;
    }

    /// PREFETCHT0 [rip + rel32] placeholder; returns the offset of the rel32
    /// field, which `patchRel32` points at a byte offset. Changes no register
    /// and no flag, and never faults.
    pub fn prefetchRipPlaceholder(self: *Emitter) Error!u32 {
        try self.byte(0x0F);
        try self.byte(0x18);
        try self.byte(0x0D);
        const at = self.offset();
        try self.imm32(0);
        return at;
    }

    /// MOVSXD dst, dword [base + index * 4]. `base` must not be rbp or r13
    /// and `index` must not be rsp: those encodings mean something else.
    pub fn movsxdIndexed(self: *Emitter, dst: Reg, base: Reg, index: Reg) Error!void {
        invariant.assert(base.low() != 5, "x86_64 MOVSXD: rbp/r13 base would encode a disp32 form");
        invariant.assert(index != .rsp, "x86_64 MOVSXD: rsp cannot be a SIB index");
        try self.rex(true, dst.ext(), index.ext(), base.ext());
        try self.byte(0x63);
        try self.byte(0x04 | dst.low() << 3);
        try self.byte(0x80 | index.low() << 3 | base.low());
    }

    /// CALL reg.
    pub fn callReg(self: *Emitter, reg: Reg) Error!void {
        if (reg.ext() != 0) try self.rex(false, 0, 0, 1);
        try self.byte(0xFF);
        try self.modrmReg(2, reg.low());
    }

    /// MUL src: rdx:rax = rax * src (unsigned).
    pub fn mul(self: *Emitter, src: Reg) Error!void {
        try self.rex(true, 0, 0, src.ext());
        try self.byte(0xF7);
        try self.modrmReg(4, src.low());
    }

    /// IMUL src: rdx:rax = rax * src (signed 64x64 -> 128-bit).
    pub fn imul1(self: *Emitter, src: Reg) Error!void {
        try self.rex(true, 0, 0, src.ext());
        try self.byte(0xF7);
        try self.modrmReg(5, src.low());
    }

    /// IMUL dst, src (low 64 bits).
    pub fn imulRR(self: *Emitter, dst: Reg, src: Reg) Error!void {
        try self.rex(true, dst.ext(), 0, src.ext());
        try self.byte(0x0F);
        try self.byte(0xAF);
        try self.modrmReg(dst.low(), src.low());
    }

    /// NOT dst.
    pub fn not(self: *Emitter, dst: Reg) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xF7);
        try self.modrmReg(2, dst.low());
    }

    /// NEG dst.
    pub fn neg(self: *Emitter, dst: Reg) Error!void {
        try self.rex(true, 0, 0, dst.ext());
        try self.byte(0xF7);
        try self.modrmReg(3, dst.low());
    }

    /// SETcc dst8 (always emits REX so low bytes of rsi/rdi/r8+ are addressable).
    pub fn setcc(self: *Emitter, cond: Cond, dst: Reg) Error!void {
        try self.rex(false, 0, 0, dst.ext());
        try self.byte(0x0F);
        try self.byte(0x90 | @as(u8, @backingInt(cond)));
        try self.modrmReg(0, dst.low());
    }

    /// MOVZX dst, dst8.
    pub fn movzxByte(self: *Emitter, dst: Reg, src: Reg) Error!void {
        try self.rex(true, dst.ext(), 0, src.ext());
        try self.byte(0x0F);
        try self.byte(0xB6);
        try self.modrmReg(dst.low(), src.low());
    }

    pub fn push(self: *Emitter, reg: Reg) Error!void {
        if (reg.ext() != 0) try self.rex(false, 0, 0, 1);
        try self.byte(0x50 + reg.low());
    }

    pub fn pop(self: *Emitter, reg: Reg) Error!void {
        if (reg.ext() != 0) try self.rex(false, 0, 0, 1);
        try self.byte(0x58 + reg.low());
    }

    pub fn ret(self: *Emitter) Error!void {
        try self.byte(0xC3);
    }

    /// CALL [base + disp].
    pub fn callMem(self: *Emitter, base: Reg, disp: i32) Error!void {
        if (base.ext() != 0) try self.rex(false, 0, 0, 1);
        try self.byte(0xFF);
        try self.modrmMem(2, base, disp);
    }

    /// JMP reg.
    pub fn jmpReg(self: *Emitter, reg: Reg) Error!void {
        if (reg.ext() != 0) try self.rex(false, 0, 0, 1);
        try self.byte(0xFF);
        try self.modrmReg(4, reg.low());
    }

    /// CMOVcc dst, src (64-bit).
    pub fn cmov(self: *Emitter, cond: Cond, dst: Reg, src: Reg) Error!void {
        try self.rex(true, dst.ext(), 0, src.ext());
        try self.byte(0x0F);
        try self.byte(0x40 | @as(u8, @backingInt(cond)));
        try self.modrmReg(dst.low(), src.low());
    }

    /// CALL rel32 placeholder; returns the offset of the rel32 field.
    pub fn callRel32Placeholder(self: *Emitter) Error!u32 {
        try self.byte(0xE8);
        const at = self.offset();
        try self.imm32(0);
        return at;
    }

    /// JMP rel32 placeholder; returns the offset of the rel32 field.
    pub fn jmpPlaceholder(self: *Emitter) Error!u32 {
        try self.byte(0xE9);
        const at = self.offset();
        try self.imm32(0);
        return at;
    }

    /// Jcc rel32 placeholder; returns the offset of the rel32 field.
    pub fn jccPlaceholder(self: *Emitter, cond: Cond) Error!u32 {
        try self.byte(0x0F);
        try self.byte(0x80 | @as(u8, @backingInt(cond)));
        const at = self.offset();
        try self.imm32(0);
        return at;
    }

    /// Points the rel32 field at `at` to byte offset `target`.
    pub fn patchRel32(self: *Emitter, at: u32, target: u32) Error!void {
        const delta: i64 = @as(i64, target) - (@as(i64, at) + 4);
        if (delta < std.math.minInt(i32) or delta > std.math.maxInt(i32)) return error.BranchOutOfRange;
        invariant.assert(@as(usize, at) + 4 <= self.buf.items.len, "x86_64 patchRel32: rel32 past code");
        std.mem.writeInt(i32, self.buf.items[at..][0..4], @intCast(delta), .little);
    }

    /// MOVDQU xmm, [base + disp].
    pub fn movdquLoad(self: *Emitter, dst: Xmm, base: Reg, disp: i32) Error!void {
        try self.byte(0xF3);
        if (dst >> 3 != 0 or base.ext() != 0) try self.rex(false, dst >> 3, 0, base.ext());
        try self.byte(0x0F);
        try self.byte(0x6F);
        try self.modrmMem(dst & 7, base, disp);
    }

    /// MOVDQU [base + disp], xmm.
    pub fn movdquStore(self: *Emitter, base: Reg, disp: i32, src: Xmm) Error!void {
        try self.byte(0xF3);
        if (src >> 3 != 0 or base.ext() != 0) try self.rex(false, src >> 3, 0, base.ext());
        try self.byte(0x0F);
        try self.byte(0x7F);
        try self.modrmMem(src & 7, base, disp);
    }

    fn sse(self: *Emitter, op: u8, dst: Xmm, src: Xmm) Error!void {
        try self.byte(0x66);
        if (dst >> 3 != 0 or src >> 3 != 0) try self.rex(false, dst >> 3, 0, src >> 3);
        try self.byte(0x0F);
        try self.byte(op);
        try self.modrmReg(dst & 7, src & 7);
    }

    pub fn pand(self: *Emitter, dst: Xmm, src: Xmm) Error!void {
        try self.sse(0xDB, dst, src);
    }
    pub fn por(self: *Emitter, dst: Xmm, src: Xmm) Error!void {
        try self.sse(0xEB, dst, src);
    }
    pub fn pxor(self: *Emitter, dst: Xmm, src: Xmm) Error!void {
        try self.sse(0xEF, dst, src);
    }

    /// XORPS dst, src (SSE baseline; zero-latency zeroing idiom for dst == src).
    pub fn xorpsRR(self: *Emitter, dst: Xmm, src: Xmm) Error!void {
        if (dst >> 3 != 0 or src >> 3 != 0) try self.rex(false, dst >> 3, 0, src >> 3);
        try self.byte(0x0F);
        try self.byte(0x57);
        try self.modrmReg(dst & 7, src & 7);
    }
};

// Each expected byte string was produced by `clang -c -target x86_64-apple-macos`
// from the instruction text in the comment.
test "x86_64 encodings match clang" {
    const allocator = std.testing.allocator;
    const Case = struct { text: []const u8, want: []const u8 };
    var e = Emitter.init(allocator);
    defer e.deinit();
    var cases: std.ArrayList(Case) = .empty;
    defer cases.deinit(allocator);
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(allocator);

    const Step = struct {
        fn mark(list: *std.ArrayList(usize), alloc: std.mem.Allocator, em: *const Emitter) !void {
            try list.append(alloc, em.buf.items.len);
        }
    };

    try e.movRR(.rax, .rbx);
    try cases.append(allocator, .{ .text = "movq %rbx, %rax", .want = &.{ 0x48, 0x89, 0xD8 } });
    try Step.mark(&ends, allocator, &e);
    try e.movRR(.r12, .rdi);
    try cases.append(allocator, .{ .text = "movq %rdi, %r12", .want = &.{ 0x49, 0x89, 0xFC } });
    try Step.mark(&ends, allocator, &e);
    try e.movImm(.rax, 42);
    try cases.append(allocator, .{ .text = "movl $42, %eax", .want = &.{ 0xB8, 0x2A, 0x00, 0x00, 0x00 } });
    try Step.mark(&ends, allocator, &e);
    try e.movImm(.r9, 7);
    try cases.append(allocator, .{ .text = "movl $7, %r9d", .want = &.{ 0x41, 0xB9, 0x07, 0x00, 0x00, 0x00 } });
    try Step.mark(&ends, allocator, &e);
    try e.movImm(.rcx, 0xFFFF_FFFF_FFFF_FFFF);
    try cases.append(allocator, .{ .text = "movq $-1, %rcx", .want = &.{ 0x48, 0xC7, 0xC1, 0xFF, 0xFF, 0xFF, 0xFF } });
    try Step.mark(&ends, allocator, &e);
    try e.movImm(.rdx, 0x1122334455667788);
    try cases.append(
        allocator,
        .{
            .text = "movabsq $0x1122334455667788, %rdx",
            .want = &.{ 0x48, 0xBA, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 },
        },
    );
    try Step.mark(&ends, allocator, &e);
    try e.load(.rax, .rdi, 0);
    try cases.append(allocator, .{ .text = "movq (%rdi), %rax", .want = &.{ 0x48, 0x8B, 0x07 } });
    try Step.mark(&ends, allocator, &e);
    try e.load(.r8, .r13, 8);
    try cases.append(allocator, .{ .text = "movq 8(%r13), %r8", .want = &.{ 0x4D, 0x8B, 0x45, 0x08 } });
    try Step.mark(&ends, allocator, &e);
    try e.load(.rax, .rsp, 16);
    try cases.append(allocator, .{ .text = "movq 16(%rsp), %rax", .want = &.{ 0x48, 0x8B, 0x44, 0x24, 0x10 } });
    try Step.mark(&ends, allocator, &e);
    try e.store(.r12, 512, .rcx);
    try cases.append(
        allocator,
        .{ .text = "movq %rcx, 512(%r12)", .want = &.{ 0x49, 0x89, 0x8C, 0x24, 0x00, 0x02, 0x00, 0x00 } },
    );
    try Step.mark(&ends, allocator, &e);
    try e.lea(.rsi, .rbx, -32);
    try cases.append(allocator, .{ .text = "leaq -32(%rbx), %rsi", .want = &.{ 0x48, 0x8D, 0x73, 0xE0 } });
    try Step.mark(&ends, allocator, &e);
    try e.aluRR(.add, .rax, .rcx);
    try cases.append(allocator, .{ .text = "addq %rcx, %rax", .want = &.{ 0x48, 0x01, 0xC8 } });
    try Step.mark(&ends, allocator, &e);
    try e.aluRR(.adc, .r10, .r11);
    try cases.append(allocator, .{ .text = "adcq %r11, %r10", .want = &.{ 0x4D, 0x11, 0xDA } });
    try Step.mark(&ends, allocator, &e);
    try e.aluRM(.sbb, .rdx, .rbx, 24);
    try cases.append(allocator, .{ .text = "sbbq 24(%rbx), %rdx", .want = &.{ 0x48, 0x1B, 0x53, 0x18 } });
    try Step.mark(&ends, allocator, &e);
    try e.aluRI(.sub, .rbx, 32);
    try cases.append(allocator, .{ .text = "subq $32, %rbx", .want = &.{ 0x48, 0x83, 0xEB, 0x20 } });
    try Step.mark(&ends, allocator, &e);
    try e.aluRI(.cmp, .r14, 4096);
    try cases.append(
        allocator,
        .{ .text = "cmpq $4096, %r14", .want = &.{ 0x49, 0x81, 0xFE, 0x00, 0x10, 0x00, 0x00 } },
    );
    try Step.mark(&ends, allocator, &e);
    try e.aluRR(.xor, .rax, .rax);
    try cases.append(allocator, .{ .text = "xorq %rax, %rax", .want = &.{ 0x48, 0x31, 0xC0 } });
    try Step.mark(&ends, allocator, &e);
    try e.mul(.r9);
    try cases.append(allocator, .{ .text = "mulq %r9", .want = &.{ 0x49, 0xF7, 0xE1 } });
    try Step.mark(&ends, allocator, &e);
    try e.imulRR(.rax, .r8);
    try cases.append(allocator, .{ .text = "imulq %r8, %rax", .want = &.{ 0x49, 0x0F, 0xAF, 0xC0 } });
    try Step.mark(&ends, allocator, &e);
    try e.not(.rdx);
    try cases.append(allocator, .{ .text = "notq %rdx", .want = &.{ 0x48, 0xF7, 0xD2 } });
    try Step.mark(&ends, allocator, &e);
    try e.setcc(.b, .rax);
    try cases.append(allocator, .{ .text = "rex setb %al", .want = &.{ 0x40, 0x0F, 0x92, 0xC0 } });
    try Step.mark(&ends, allocator, &e);
    try e.movzxByte(.rax, .rax);
    try cases.append(allocator, .{ .text = "movzbq %al, %rax", .want = &.{ 0x48, 0x0F, 0xB6, 0xC0 } });
    try Step.mark(&ends, allocator, &e);
    try e.push(.r15);
    try cases.append(allocator, .{ .text = "pushq %r15", .want = &.{ 0x41, 0x57 } });
    try Step.mark(&ends, allocator, &e);
    try e.pop(.rbx);
    try cases.append(allocator, .{ .text = "popq %rbx", .want = &.{0x5B} });
    try Step.mark(&ends, allocator, &e);
    try e.callMem(.r14, 48);
    try cases.append(allocator, .{ .text = "callq *48(%r14)", .want = &.{ 0x41, 0xFF, 0x56, 0x30 } });
    try Step.mark(&ends, allocator, &e);
    try e.jmpReg(.rcx);
    try cases.append(allocator, .{ .text = "jmpq *%rcx", .want = &.{ 0xFF, 0xE1 } });
    try Step.mark(&ends, allocator, &e);
    try e.movdquLoad(0, .rbx, 16);
    try cases.append(allocator, .{ .text = "movdqu 16(%rbx), %xmm0", .want = &.{ 0xF3, 0x0F, 0x6F, 0x43, 0x10 } });
    try Step.mark(&ends, allocator, &e);
    try e.movdquStore(.r12, 0, 9);
    try cases.append(allocator, .{ .text = "movdqu %xmm9, (%r12)", .want = &.{ 0xF3, 0x45, 0x0F, 0x7F, 0x0C, 0x24 } });
    try Step.mark(&ends, allocator, &e);
    try e.pand(0, 2);
    try cases.append(allocator, .{ .text = "pand %xmm2, %xmm0", .want = &.{ 0x66, 0x0F, 0xDB, 0xC2 } });
    try Step.mark(&ends, allocator, &e);
    try e.pxor(1, 3);
    try cases.append(allocator, .{ .text = "pxor %xmm3, %xmm1", .want = &.{ 0x66, 0x0F, 0xEF, 0xCB } });
    try Step.mark(&ends, allocator, &e);
    try e.por(8, 1);
    try cases.append(allocator, .{ .text = "por %xmm1, %xmm8", .want = &.{ 0x66, 0x44, 0x0F, 0xEB, 0xC1 } });
    try Step.mark(&ends, allocator, &e);
    try e.ret();
    try cases.append(allocator, .{ .text = "retq", .want = &.{0xC3} });
    try Step.mark(&ends, allocator, &e);

    var start: usize = 0;
    for (cases.items, ends.items) |case, end| {
        const got = e.buf.items[start..end];
        if (!std.mem.eql(u8, case.want, got)) {
            std.log.err("{s}: want {x} got {x}", .{ case.text, case.want, got });
            return error.TestUnexpectedResult;
        }
        start = end;
    }
}

// Expected bytes from `clang -c -target x86_64-apple-macos`, as above.
test "x86_64 codegen encodings match clang" {
    const Case = struct { text: []const u8, want: []const u8, emit: *const fn (*Emitter) Error!void };
    const E = Emitter;
    const cases = [_]Case{
        .{ .text = "movq $0, 8(%r13)", .want = &.{ 0x49, 0xC7, 0x45, 0x08, 0, 0, 0, 0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.storeImm32(.r13, 8, 0);
            }
        }.f },
        .{ .text = "movq $-1, 256(%r13)", .want = &.{ 0x49, 0xC7, 0x85, 0x00, 0x01, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.storeImm32(.r13, 256, -1);
            }
        }.f },
        .{ .text = "movq $0x7fffffff, -32(%r13)", .want = &.{ 0x49, 0xC7, 0x45, 0xE0, 0xFF, 0xFF, 0xFF, 0x7F }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.storeImm32(.r13, -32, 0x7FFF_FFFF);
            }
        }.f },
        .{ .text = "movq $5, (%r12)", .want = &.{ 0x49, 0xC7, 0x04, 0x24, 0x05, 0, 0, 0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.storeImm32(.r12, 0, 5);
            }
        }.f },
        .{ .text = "movl %eax, 96(%r12)", .want = &.{ 0x41, 0x89, 0x44, 0x24, 0x60 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.store32(.r12, 96, .rax);
            }
        }.f },
        .{ .text = "movb %cl, (%rax)", .want = &.{ 0x88, 0x08 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.store8(.rax, 0, .rcx);
            }
        }.f },
        .{ .text = "movb %sil, 3(%r9)", .want = &.{ 0x41, 0x88, 0x71, 0x03 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.store8(.r9, 3, .rsi);
            }
        }.f },
        .{ .text = "movb %al, 31(%rbx)", .want = &.{ 0x88, 0x43, 0x1F }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.store8(.rbx, 31, .rax);
            }
        }.f },
        .{ .text = "testq %rcx, %rcx", .want = &.{ 0x48, 0x85, 0xC9 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.testRR(.rcx, .rcx);
            }
        }.f },
        .{ .text = "testq %r10, %rdx", .want = &.{ 0x4C, 0x85, 0xD2 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.testRR(.rdx, .r10);
            }
        }.f },
        .{ .text = "testl %eax, %eax", .want = &.{ 0x85, 0xC0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.testRR32(.rax, .rax);
            }
        }.f },
        .{ .text = "divq %rcx", .want = &.{ 0x48, 0xF7, 0xF1 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.div(.rcx);
            }
        }.f },
        .{ .text = "divq %r9", .want = &.{ 0x49, 0xF7, 0xF1 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.div(.r9);
            }
        }.f },
        .{ .text = "bsrq %rax, %rax", .want = &.{ 0x48, 0x0F, 0xBD, 0xC0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.bsr(.rax, .rax);
            }
        }.f },
        .{ .text = "bsrq %r8, %rdx", .want = &.{ 0x49, 0x0F, 0xBD, 0xD0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.bsr(.rdx, .r8);
            }
        }.f },
        .{ .text = "bswapq %rcx", .want = &.{ 0x48, 0x0F, 0xC9 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.bswap(.rcx);
            }
        }.f },
        .{ .text = "bswapq %r9", .want = &.{ 0x49, 0x0F, 0xC9 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.bswap(.r9);
            }
        }.f },
        .{ .text = "leaq (%rip), %rcx", .want = &.{ 0x48, 0x8D, 0x0D, 0, 0, 0, 0 }, .emit = struct {
            fn f(e: *E) Error!void {
                _ = try e.leaRipPlaceholder(.rcx);
            }
        }.f },
        .{ .text = "movslq (%rcx,%rax,4), %rdx", .want = &.{ 0x48, 0x63, 0x14, 0x81 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.movsxdIndexed(.rdx, .rcx, .rax);
            }
        }.f },
        .{ .text = "callq *%rax", .want = &.{ 0xFF, 0xD0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.callReg(.rax);
            }
        }.f },
        .{ .text = "callq *%r11", .want = &.{ 0x41, 0xFF, 0xD3 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.callReg(.r11);
            }
        }.f },
        .{ .text = "addq %rax, 8(%r13)", .want = &.{ 0x49, 0x01, 0x45, 0x08 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.aluMR(.add, .r13, 8, .rax);
            }
        }.f },
        .{ .text = "adcq %rax, -24(%r13)", .want = &.{ 0x49, 0x11, 0x45, 0xE8 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.aluMR(.adc, .r13, -24, .rax);
            }
        }.f },
        .{ .text = "xorq %r9, 512(%r12)", .want = &.{ 0x4D, 0x31, 0x8C, 0x24, 0x00, 0x02, 0, 0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.aluMR(.xor, .r12, 512, .r9);
            }
        }.f },
        .{ .text = "notq 16(%r13)", .want = &.{ 0x49, 0xF7, 0x55, 0x10 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.notMem(.r13, 16);
            }
        }.f },
        .{ .text = "notq (%r13)", .want = &.{ 0x49, 0xF7, 0x55, 0x00 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.notMem(.r13, 0);
            }
        }.f },
        .{ .text = "adcq $0, %r11", .want = &.{ 0x49, 0x83, 0xD3, 0x00 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.aluRI(.adc, .r11, 0);
            }
        }.f },
        .{ .text = "movbeq (%rax), %rcx", .want = &.{ 0x48, 0x0F, 0x38, 0xF0, 0x08 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.movbeLoad(.rcx, .rax, 0);
            }
        }.f },
        .{ .text = "movbeq 24(%r8), %r9", .want = &.{ 0x4D, 0x0F, 0x38, 0xF0, 0x48, 0x18 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.movbeLoad(.r9, .r8, 24);
            }
        }.f },
        .{ .text = "movbel (%rax), %ecx", .want = &.{ 0x0F, 0x38, 0xF0, 0x08 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.movbeLoad32(.rcx, .rax, 0);
            }
        }.f },
        .{ .text = "movbel 8(%rax), %r8d", .want = &.{ 0x44, 0x0F, 0x38, 0xF0, 0x40, 0x08 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.movbeLoad32(.r8, .rax, 8);
            }
        }.f },
        .{ .text = "movbeq %r8, 16(%rax)", .want = &.{ 0x4C, 0x0F, 0x38, 0xF1, 0x40, 0x10 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.movbeStore(.rax, 16, .r8);
            }
        }.f },
        .{ .text = "movbeq %rax, (%r12)", .want = &.{ 0x49, 0x0F, 0x38, 0xF1, 0x04, 0x24 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.movbeStore(.r12, 0, .rax);
            }
        }.f },
        .{ .text = "lzcntq %rax, %rax", .want = &.{ 0xF3, 0x48, 0x0F, 0xBD, 0xC0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.lzcnt(.rax, .rax);
            }
        }.f },
        .{ .text = "lzcntq %r8, %r9", .want = &.{ 0xF3, 0x4D, 0x0F, 0xBD, 0xC8 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.lzcnt(.r9, .r8);
            }
        }.f },
        .{ .text = "xorps %xmm0, %xmm0", .want = &.{ 0x0F, 0x57, 0xC0 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.xorpsRR(0, 0);
            }
        }.f },
        .{ .text = "xorps %xmm8, %xmm9", .want = &.{ 0x45, 0x0F, 0x57, 0xC8 }, .emit = struct {
            fn f(e: *E) Error!void {
                try e.xorpsRR(9, 8);
            }
        }.f },
    };
    for (cases) |case| {
        var e = Emitter.init(std.testing.allocator);
        defer e.deinit();
        try case.emit(&e);
        if (!std.mem.eql(u8, case.want, e.bytes())) {
            std.log.err("{s}: want {x} got {x}", .{ case.text, case.want, e.bytes() });
            return error.TestUnexpectedResult;
        }
    }
}

test "x86_64 condition inversion flips the encoding's low bit" {
    for (std.enums.values(Cond)) |cond| {
        try std.testing.expectEqual(@backingInt(cond) ^ 1, @backingInt(cond.invert()));
        try std.testing.expectEqual(cond, cond.invert().invert());
    }
}

test "x86_64 jump patching" {
    var e = Emitter.init(std.testing.allocator);
    defer e.deinit();
    const j = try e.jmpPlaceholder(); // E9 rel32 at 1
    const c = try e.jccPlaceholder(.ne); // 0F 85 rel32 at 7
    try e.ret(); // at 11
    try e.patchRel32(j, 11);
    try e.patchRel32(c, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0xE9, 0x06, 0x00, 0x00, 0x00 }, e.buf.items[0..5]);
    try std.testing.expectEqualSlices(u8, &.{ 0x0F, 0x85, 0xF5, 0xFF, 0xFF, 0xFF }, e.buf.items[5..11]);
}
