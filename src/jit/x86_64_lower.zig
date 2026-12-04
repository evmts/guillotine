//! x86-64 lowering of EVM stack values and 256-bit operations.
//!
//! `Stack` is the compile-time model of the EVM stack inside one basic
//! block. Every item has a home slot in the in-memory EVM stack, addressed
//! from `R.sp`. A PUSH only records its constant: the slot is written when
//! something needs it in memory (`materialize`, `flush`), so PUSH, POP, and
//! DUP or SWAP of constants emit nothing and constant operands become
//! immediates. `R.sp` itself moves only at `sync`, with one LEA.
//!
//! The 256-bit operations work limb by limb through `rax` (with `r11` for
//! immediates that do not fit 32 bits) and write their result to the slot
//! that becomes the new top. MOV and LEA leave the flags alone, which is what
//! lets a carry chain or a comparison survive the loads and stores between
//! its instructions, and a `flush` + `sync` before a conditional branch.

const std = @import("std");
const root = @import("root.zig");
const x86 = @import("x86_64_emitter.zig");
const analysis = @import("analysis.zig");
const a64_lower = @import("lower.zig");
const codegen = @import("x86_64_codegen.zig");

const Codegen = codegen.Codegen;
const Emitter = x86.Emitter;
const Instr = analysis.Instr;

pub const Reg = x86.Reg;
pub const Cond = x86.Cond;
pub const Alu = x86.Alu;
pub const Error = x86.Error || error{ UnsupportedOpcode, UnboundLabel };

/// Compile-time evaluation of a pure opcode; shared with the AArch64 backend.
pub const fold = a64_lower.fold;

/// Pinned registers. All are callee-saved under the System V ABI, so helper
/// calls preserve them. `rbx` is saved too and serves as a ninth scratch
/// register for the multiplier.
pub const R = struct {
    pub const ctx: Reg = .r12;
    pub const sp: Reg = .r13;
    pub const gas: Reg = .r14;
    pub const helpers: Reg = .r15;
    pub const budget: Reg = .rbp;
    /// Holds immediates wider than 32 bits; never live across an operation.
    pub const tmp: Reg = .r11;
};

pub fn ctxOffset(comptime name: []const u8) i32 {
    return @offsetOf(root.JitContext, name);
}

/// One EVM stack item. `in_mem == false` means the slot's memory is stale
/// and `value` is the item (a deferred constant).
pub const Slot = struct {
    value: ?u256 = null,
    in_mem: bool = true,
};

/// Where to read an item's limbs from: its slot (displacement from `R.sp`)
/// or a constant.
pub const Operand = union(enum) {
    mem: i32,
    constant: u256,
};

fn limbOf(value: u256, limb: usize) u64 {
    return @truncate(value >> @intCast(64 * limb));
}

fn simm32(value: u64) ?i32 {
    return std.math.cast(i32, @as(i64, @bitCast(value)));
}

pub const Stack = struct {
    e: *Emitter,
    allocator: std.mem.Allocator,
    /// The block's view of the stack, deepest first. It starts with the
    /// items the block needs on entry, so no operation reaches below it.
    slots: std.ArrayList(Slot) = .empty,
    /// The height (`slots.items.len`) whose top item `R.sp` points at.
    synced: usize = 0,
    /// Number of slots with `in_mem == false`.
    deferred: usize = 0,

    pub fn deinit(self: *Stack) void {
        self.slots.deinit(self.allocator);
    }

    /// Starts a block that needs `min_stack` items, all in memory.
    pub fn begin(self: *Stack, min_stack: usize) Error!void {
        self.slots.clearRetainingCapacity();
        try self.slots.appendNTimes(self.allocator, .{}, min_stack);
        self.synced = min_stack;
        self.deferred = 0;
    }

    /// The `n`th item from the top.
    pub fn slot(self: *Stack, n: usize) Error!*Slot {
        const len = self.slots.items.len;
        if (n >= len) return error.UnsupportedOpcode;
        return &self.slots.items[len - 1 - n];
    }

    /// Displacement from `R.sp` of the `n`th item from the top; -1 is the
    /// slot the next push fills.
    pub fn disp(self: *const Stack, n: i64) i32 {
        const above = @as(i64, @intCast(self.slots.items.len)) - @as(i64, @intCast(self.synced));
        return @intCast((n - above) * 32);
    }

    pub fn known(self: *Stack, n: usize) Error!?u256 {
        return (try self.slot(n)).value;
    }

    pub fn operand(self: *Stack, n: usize) Error!Operand {
        const s = try self.slot(n);
        if (s.in_mem) return .{ .mem = self.disp(@intCast(n)) };
        return .{ .constant = s.value orelse return error.UnsupportedOpcode };
    }

    pub fn pushConst(self: *Stack, value: u256) Error!void {
        try self.slots.append(self.allocator, .{ .value = value, .in_mem = false });
        self.deferred += 1;
    }

    /// Pushes an item whose slot the caller writes.
    pub fn pushMem(self: *Stack) Error!void {
        try self.slots.append(self.allocator, .{});
    }

    pub fn drop(self: *Stack, count: usize) Error!void {
        const len = self.slots.items.len;
        if (count > len) return error.UnsupportedOpcode;
        for (self.slots.items[len - count ..]) |s| {
            if (!s.in_mem) self.deferred -= 1;
        }
        self.slots.shrinkRetainingCapacity(len - count);
    }

    /// Marks the `n`th item as an unknown value the caller wrote to its slot.
    pub fn setMem(self: *Stack, n: usize) Error!void {
        const s = try self.slot(n);
        if (!s.in_mem) self.deferred -= 1;
        s.* = .{};
    }

    /// Writes the `n`th item's constant to its slot without recording it.
    /// For a path that leaves the block's straight line (a slow path).
    pub fn emitDeferred(self: *Stack, n: usize) Error!void {
        const s = try self.slot(n);
        if (s.in_mem) return;
        const value = s.value orelse return error.UnsupportedOpcode;
        const at = self.disp(@intCast(n));
        for (0..4) |limb| {
            const offset: i32 = at + @as(i32, @intCast(8 * limb));
            const word = limbOf(value, limb);
            if (simm32(word)) |imm| {
                try self.e.storeImm32(R.sp, offset, imm);
                continue;
            }
            try self.e.movImm(R.tmp, word);
            try self.e.store(R.sp, offset, R.tmp);
        }
    }

    /// Makes the `n`th item's slot hold its value. Changes no flag.
    pub fn materialize(self: *Stack, n: usize) Error!void {
        const s = try self.slot(n);
        if (s.in_mem) return;
        try self.emitDeferred(n);
        s.in_mem = true;
        self.deferred -= 1;
    }

    /// Materializes every item except the top `keep`. Changes no flag.
    pub fn flushBelow(self: *Stack, keep: usize) Error!void {
        var n = keep;
        while (self.deferred > 0 and n < self.slots.items.len) : (n += 1) try self.materialize(n);
    }

    pub fn flush(self: *Stack) Error!void {
        try self.flushBelow(0);
    }

    /// Points `R.sp` at the top item. Changes no flag.
    pub fn sync(self: *Stack) Error!void {
        const delta = self.disp(0);
        if (delta != 0) try self.e.lea(R.sp, R.sp, delta);
        self.synced = self.slots.items.len;
    }

    /// Records a helper that worked on the flushed, synced stack through the
    /// context: it removed `pops` items and added `pushes`.
    pub fn afterCall(self: *Stack, pops: usize, pushes: usize) Error!void {
        try self.drop(pops);
        try self.slots.appendNTimes(self.allocator, .{}, pushes);
        self.synced = self.slots.items.len;
    }
};

fn limbDisp(base: i32, limb: usize) i32 {
    return base + @as(i32, @intCast(8 * limb));
}

pub fn loadLimb(e: *Emitter, dst: Reg, source: Operand, limb: usize) Error!void {
    switch (source) {
        .mem => |at| try e.load(dst, R.sp, limbDisp(at, limb)),
        .constant => |value| try e.movImm(dst, limbOf(value, limb)),
    }
}

/// `dst = op(dst, limb of source)`. Clobbers `R.tmp` for a wide constant.
fn aluLimb(e: *Emitter, op: Alu, dst: Reg, source: Operand, limb: usize) Error!void {
    switch (source) {
        .mem => |at| try e.aluRM(op, dst, R.sp, limbDisp(at, limb)),
        .constant => |value| {
            const word = limbOf(value, limb);
            if (simm32(word)) |imm| return e.aluRI(op, dst, imm);
            try e.movImm(R.tmp, word);
            try e.aluRR(op, dst, R.tmp);
        },
    }
}

/// Folds a two-operand opcode whose operands are both known.
fn foldTop(st: *Stack, op: u8) Error!bool {
    const top = (try st.known(0)) orelse return false;
    const second = (try st.known(1)) orelse return false;
    const value = fold(op, top, second) orelse return false;
    try st.drop(2);
    try st.pushConst(value);
    return true;
}

/// ADD, SUB, AND, OR, XOR with constant-limb specialization and small-constant carry-skip.
pub fn binaryCg(cg: *Codegen, op: u8) Error!void {
    const st = &cg.st;
    if (try foldTop(st, op)) return;
    const e = st.e;
    const chain: [2]Alu = switch (op) {
        0x01 => .{ .add, .adc },
        0x03 => .{ .sub, .sbb },
        0x16 => .{ .@"and", .@"and" },
        0x17 => .{ .@"or", .@"or" },
        0x18 => .{ .xor, .xor },
        else => return error.UnsupportedOpcode,
    };
    const top = try st.operand(0);
    const second = try st.operand(1);
    const dest = st.disp(1);

    // Specialize bitwise ops when one operand is a compile-time constant:
    // skip no-op limbs (~0 for AND, 0 for OR/XOR) and zero-store 0 limbs for AND.
    if (op == 0x16 or op == 0x17 or op == 0x18) {
        const c_and_m: ?struct { val: u256, mem: i32 } = if (top == .constant and second == .mem)
            .{ .val = top.constant, .mem = second.mem }
        else if (second == .constant and top == .mem)
            .{ .val = second.constant, .mem = top.mem }
        else
            null;
        if (c_and_m) |cm| {
            const src_mem = cm.mem;
            const in_place_cm = src_mem == dest;
            for (0..4) |limb| {
                const w = limbOf(cm.val, limb);
                const d_off = limbDisp(dest, limb);
                const s_off = limbDisp(src_mem, limb);
                if (op == 0x16) {
                    if (w == 0) {
                        try e.storeImm32(R.sp, d_off, 0);
                        continue;
                    }
                    if (w == std.math.maxInt(u64)) {
                        if (!in_place_cm) {
                            try e.load(.rax, R.sp, s_off);
                            try e.store(R.sp, d_off, .rax);
                        }
                        continue;
                    }
                } else {
                    if (w == 0) {
                        if (!in_place_cm) {
                            try e.load(.rax, R.sp, s_off);
                            try e.store(R.sp, d_off, .rax);
                        }
                        continue;
                    }
                    if (op == 0x17 and w == std.math.maxInt(u64)) {
                        try e.storeImm32(R.sp, d_off, -1);
                        continue;
                    }
                }
                if (in_place_cm) {
                    if (simm32(w)) |imm| {
                        try e.aluMI(chain[0], R.sp, d_off, imm);
                        continue;
                    }
                }
                try e.load(.rax, R.sp, s_off);
                try aluLimb(e, chain[0], .rax, .{ .constant = cm.val }, limb);
                try e.store(R.sp, d_off, .rax);
            }
            try st.drop(2);
            try st.pushMem();
            return;
        }
    }

    // Fast small-constant ADD (mem + k) or SUB (mem - k) with carry/borrow skip:
    // on loop counters (i+1, n-1, ptr+32), carry/borrow is almost always 0 so limbs 1..3 are untouched.
    if (op == 0x01 and top == .constant and second == .mem) {
        const c = top.constant;
        if (c == 0) {
            try st.drop(1);
            return;
        }
        if (c <= 0x7fff_ffff) {
            const imm: i32 = @intCast(c);
            const done = try cg.newLabel();
            try e.aluMI(.add, R.sp, dest, imm);
            try cg.jcc(.ae, done); // jnc (CF == 0)
            try e.aluMI(.adc, R.sp, limbDisp(dest, 1), 0);
            try e.aluMI(.adc, R.sp, limbDisp(dest, 2), 0);
            try e.aluMI(.adc, R.sp, limbDisp(dest, 3), 0);
            cg.bind(done);
            try st.drop(2);
            try st.pushMem();
            return;
        }
    }
    if (op == 0x03 and second == .constant and top == .mem) {
        const c = second.constant;
        if (c == 0) {
            // top - 0 == top; copy top into dest (second slot)
            try copySlot(e, dest, top.mem);
            try st.drop(2);
            try st.pushMem();
            return;
        }
        if (c <= 0x7fff_ffff) {
            const imm: i32 = @intCast(c);
            try e.load(.rax, R.sp, top.mem);
            try e.aluRI(.sub, .rax, imm);
            try e.store(R.sp, dest, .rax);
            for (1..4) |limb| {
                try e.load(.rax, R.sp, limbDisp(top.mem, limb));
                try e.aluRI(.sbb, .rax, 0);
                try e.store(R.sp, limbDisp(dest, limb), .rax);
            }
            try st.drop(2);
            try st.pushMem();
            return;
        }
    }

    // A commutative op whose second operand is in its slot updates it in place.
    const in_place = op != 0x03 and second == .mem;
    for (0..4) |limb| {
        const alu = chain[@intFromBool(limb > 0)];
        try loadLimb(e, .rax, top, limb);
        if (in_place) {
            try e.aluMR(alu, R.sp, limbDisp(dest, limb), .rax);
            continue;
        }
        try aluLimb(e, alu, .rax, second, limb);
        try e.store(R.sp, limbDisp(dest, limb), .rax);
    }
    try st.drop(2);
    try st.pushMem();
}

/// Adds the full product `rax * src` into the accumulator `lo:hi`, and the
/// carry out of `hi` into `carry` when there is one.
fn mulAdd(e: *Emitter, multiplicand: Reg, src: Reg, lo: Reg, hi: Reg, carry: ?Reg) Error!void {
    try e.movRR(.rax, multiplicand);
    try e.mul(src);
    try e.aluRR(.add, lo, .rax);
    try e.aluRR(.adc, hi, .rdx);
    if (carry) |reg| try e.aluRI(.adc, reg, 0);
}

/// `acc += low64(x * y)`, through `rcx`.
fn mulLowAdd(e: *Emitter, acc: Reg, x: Reg, y: Reg) Error!void {
    try e.movRR(.rcx, x);
    try e.imulRR(.rcx, y);
    try e.aluRR(.add, acc, .rcx);
}

/// MUL: the low 256 bits of the schoolbook product. With the top operand `a`
/// in r8-r11 and the second `b` in rsi, rdi, rbx, rcx, limb 3 collects the
/// low halves of a3*b0, a0*b3, a2*b1 and a1*b2 first, which frees rcx and
/// then rbx to accumulate limbs 1 and 2.
/// Emit 256-bit x 64-bit product (`src_mem * k_reg`), storing into `dest`.
/// Clobbers rax, rdx, rcx, r8, r9, r10.
fn emitMul4x1(e: *Emitter, dest: i32, src_mem: i32, k: Reg) Error!void {
    try e.load(.r8, R.sp, src_mem);
    try e.load(.r9, R.sp, limbDisp(src_mem, 1));
    try e.load(.r10, R.sp, limbDisp(src_mem, 2));
    try e.load(.rcx, R.sp, limbDisp(src_mem, 3));
    try e.imulRR(.rcx, k); // rcx = a3 * k (low 64)
    try e.movRR(.rax, .r8);
    try e.mul(k); // rdx:rax = a0 * k
    try e.store(R.sp, dest, .rax);
    try e.movRR(.r8, .rdx); // carry into limb 1
    try e.movRR(.rax, .r9);
    try e.mul(k); // rdx:rax = a1 * k
    try e.aluRR(.add, .rax, .r8);
    try e.aluRI(.adc, .rdx, 0);
    try e.store(R.sp, limbDisp(dest, 1), .rax);
    try e.movRR(.r8, .rdx); // carry into limb 2
    try e.movRR(.rax, .r10);
    try e.mul(k); // rdx:rax = a2 * k
    try e.aluRR(.add, .rax, .r8);
    try e.aluRR(.adc, .rcx, .rdx);
    try e.store(R.sp, limbDisp(dest, 2), .rax);
    try e.store(R.sp, limbDisp(dest, 3), .rcx);
}

pub fn mul(cg: *Codegen) Error!void {
    const st = &cg.st;
    if (try foldTop(st, 0x02)) return;
    const e = st.e;
    const top = try st.operand(0);
    const second = try st.operand(1);
    const dest = st.disp(1);

    // Specialize multiplication by a compile-time u64 constant (power-of-2 -> SHL, else 4x1).
    const c_and_m: ?struct { val: u256, mem: i32 } = if (top == .constant and second == .mem)
        .{ .val = top.constant, .mem = second.mem }
    else if (second == .constant and top == .mem)
        .{ .val = second.constant, .mem = top.mem }
    else
        null;
    if (c_and_m) |cm| {
        if (cm.val == 0) {
            try st.drop(2);
            return st.pushConst(0);
        }
        if (cm.val == 1) {
            if (cm.mem != dest) try copySlot(e, dest, cm.mem);
            try st.drop(2);
            return st.pushMem();
        }
        if ((cm.val & (cm.val - 1)) == 0) {
            const shift: u8 = @intCast(@ctz(cm.val));
            try emitShlConst(e, dest, cm.mem, shift);
            try st.drop(2);
            return st.pushMem();
        }
        if (std.math.cast(u64, cm.val)) |k| {
            try e.movImm(.r11, k);
            try emitMul4x1(e, dest, cm.mem, .r11);
            try st.drop(2);
            return st.pushMem();
        }
    }

    // Runtime operands: fast 64x64 -> 128-bit and 256x64 -> 256-bit paths before full 4x4.
    const a = [4]Reg{ .r8, .r9, .r10, .r11 };
    const b = [4]Reg{ .rsi, .rdi, .rbx, .rcx };
    if (top == .mem and second == .mem) {
        const slow_4x4 = try cg.newLabel();
        const check_4x1 = try cg.newLabel();
        const done = try cg.newLabel();
        // Check if top fits in u64 (a1|a2|a3 == 0)
        try e.load(.rax, R.sp, limbDisp(top.mem, 1));
        try e.aluRM(.@"or", .rax, R.sp, limbDisp(top.mem, 2));
        try e.aluRM(.@"or", .rax, R.sp, limbDisp(top.mem, 3));
        try cg.jcc(.ne, slow_4x4);
        // top fits in u64! Check if second also fits in u64 (b1|b2|b3 == 0)
        try e.load(.rax, R.sp, limbDisp(second.mem, 1));
        try e.aluRM(.@"or", .rax, R.sp, limbDisp(second.mem, 2));
        try e.aluRM(.@"or", .rax, R.sp, limbDisp(second.mem, 3));
        try cg.jcc(.ne, check_4x1);
        // 64x64 -> 128-bit: ONE hardware mul!
        try e.load(.rax, R.sp, top.mem);
        try e.load(.rcx, R.sp, second.mem);
        try e.mul(.rcx);
        try e.store(R.sp, dest, .rax);
        try e.store(R.sp, limbDisp(dest, 1), .rdx);
        try e.storeImm32(R.sp, limbDisp(dest, 2), 0);
        try e.storeImm32(R.sp, limbDisp(dest, 3), 0);
        try cg.jmp(done);
        // 256x64 (e.g. factorial loop!): 4 muls instead of 10!
        cg.bind(check_4x1);
        try e.load(.r11, R.sp, top.mem);
        try emitMul4x1(e, dest, second.mem, .r11);
        try cg.jmp(done);
        cg.bind(slow_4x4);
        for (0..4) |limb| {
            try loadLimb(e, a[limb], top, limb);
            try loadLimb(e, b[limb], second, limb);
        }
        try e.imulRR(a[3], b[0]);
        try e.imulRR(b[3], a[0]);
        try e.aluRR(.add, a[3], b[3]);
        try mulLowAdd(e, a[3], a[2], b[1]);
        try mulLowAdd(e, a[3], a[1], b[2]);
        try e.movRR(.rax, a[0]);
        try e.mul(b[0]);
        try e.store(R.sp, dest, .rax);
        try e.movRR(.rcx, .rdx);
        try e.movRR(.rax, a[0]);
        try e.mul(b[2]);
        try e.aluRR(.add, a[3], .rdx);
        try e.movRR(.rbx, .rax);
        try mulAdd(e, a[0], b[1], .rcx, .rbx, a[3]);
        try mulAdd(e, a[1], b[0], .rcx, .rbx, a[3]);
        try e.store(R.sp, limbDisp(dest, 1), .rcx);
        try mulAdd(e, a[1], b[1], .rbx, a[3], null);
        try mulAdd(e, a[2], b[0], .rbx, a[3], null);
        try e.store(R.sp, limbDisp(dest, 2), .rbx);
        try e.store(R.sp, limbDisp(dest, 3), a[3]);
        cg.bind(done);
        try st.drop(2);
        try st.pushMem();
        return;
    }

    for (0..4) |limb| {
        try loadLimb(e, a[limb], top, limb);
        try loadLimb(e, b[limb], second, limb);
    }
    try e.imulRR(a[3], b[0]);
    try e.imulRR(b[3], a[0]);
    try e.aluRR(.add, a[3], b[3]);
    try mulLowAdd(e, a[3], a[2], b[1]);
    try mulLowAdd(e, a[3], a[1], b[2]);
    try e.movRR(.rax, a[0]);
    try e.mul(b[0]);
    try e.store(R.sp, dest, .rax);
    try e.movRR(.rcx, .rdx);
    try e.movRR(.rax, a[0]);
    try e.mul(b[2]);
    try e.aluRR(.add, a[3], .rdx);
    try e.movRR(.rbx, .rax);
    try mulAdd(e, a[0], b[1], .rcx, .rbx, a[3]);
    try mulAdd(e, a[1], b[0], .rcx, .rbx, a[3]);
    try e.store(R.sp, limbDisp(dest, 1), .rcx);
    try mulAdd(e, a[1], b[1], .rbx, a[3], null);
    try mulAdd(e, a[2], b[0], .rbx, a[3], null);
    try e.store(R.sp, limbDisp(dest, 2), .rbx);
    try e.store(R.sp, limbDisp(dest, 3), a[3]);
    try st.drop(2);
    try st.pushMem();
}

/// Emits the flags of LT, GT, SLT, SGT, EQ or ISZERO and pops the operands.
/// Returns the condition under which the result is 1, or null when the
/// result was a constant, which is pushed instead.
pub fn compare(st: *Stack, op: u8) Error!?Cond {
    const e = st.e;
    if (op == 0x15) {
        if (try st.known(0)) |value| {
            try st.drop(1);
            try st.pushConst(@intFromBool(value == 0));
            return null;
        }
        const item = try st.operand(0);
        try loadLimb(e, .rax, item, 0);
        for (1..4) |limb| try aluLimb(e, .@"or", .rax, item, limb);
        try st.drop(1);
        return .e;
    }
    if (try foldTop(st, op)) return null;
    const top = try st.operand(0);
    const second = try st.operand(1);
    if (op == 0x14) {
        try loadLimb(e, .rax, top, 0);
        try aluLimb(e, .xor, .rax, second, 0);
        for (1..4) |limb| {
            try loadLimb(e, .rcx, top, limb);
            try aluLimb(e, .xor, .rcx, second, limb);
            try e.aluRR(.@"or", .rax, .rcx);
        }
        try st.drop(2);
        return .e;
    }
    // x < y leaves a borrow (unsigned) or SF != OF (signed) after x - y.
    const swapped = op == 0x11 or op == 0x13;
    const x = if (swapped) second else top;
    const y = if (swapped) top else second;
    for (0..4) |limb| {
        try loadLimb(e, .rax, x, limb);
        try aluLimb(e, if (limb == 0) .cmp else .sbb, .rax, y, limb);
    }
    try st.drop(2);
    return switch (op) {
        0x10, 0x11 => .b,
        0x12, 0x13 => .l,
        else => error.UnsupportedOpcode,
    };
}

/// Pushes `reg` as a 64-bit value.
pub fn pushReg(st: *Stack, reg: Reg) Error!void {
    try st.pushMem();
    const dest = st.disp(0);
    try st.e.store(R.sp, dest, reg);
    for (1..4) |limb| try st.e.storeImm32(R.sp, limbDisp(dest, limb), 0);
}

/// Pushes 1 when `cond` holds in the current flags, else 0.
pub fn pushBool(st: *Stack, cond: Cond) Error!void {
    try st.e.setcc(cond, .rax);
    try st.e.movzxByte(.rax, .rax);
    try pushReg(st, .rax);
}

pub fn not(st: *Stack) Error!void {
    if (try st.known(0)) |value| {
        try st.drop(1);
        return st.pushConst(~value);
    }
    const dest = st.disp(0);
    for (0..4) |limb| try st.e.notMem(R.sp, limbDisp(dest, limb));
}

/// Copies the 32-byte slot at `from` to the slot at `to`.
fn copySlot(e: *Emitter, to: i32, from: i32) Error!void {
    try e.movdquLoad(0, R.sp, from);
    try e.movdquLoad(1, R.sp, from + 16);
    try e.movdquStore(R.sp, to, 0);
    try e.movdquStore(R.sp, to + 16, 1);
}

/// DUPn. A known value is pushed as a constant.
pub fn dup(st: *Stack, n: usize) Error!void {
    if (n == 0) return error.UnsupportedOpcode;
    if (try st.known(n - 1)) |value| return st.pushConst(value);
    try st.pushMem();
    try copySlot(st.e, st.disp(0), st.disp(@intCast(n)));
}

/// SWAPn. Two deferred constants trade places for free; a deferred constant
/// and a slot cost one copy.
pub fn swap(st: *Stack, n: usize) Error!void {
    const top = try st.slot(0);
    const other = try st.slot(n);
    const top_at = st.disp(0);
    const other_at = st.disp(@intCast(n));
    if (top.in_mem and other.in_mem) {
        const e = st.e;
        try e.movdquLoad(0, R.sp, top_at);
        try e.movdquLoad(1, R.sp, top_at + 16);
        try e.movdquLoad(2, R.sp, other_at);
        try e.movdquLoad(3, R.sp, other_at + 16);
        try e.movdquStore(R.sp, other_at, 0);
        try e.movdquStore(R.sp, other_at + 16, 1);
        try e.movdquStore(R.sp, top_at, 2);
        try e.movdquStore(R.sp, top_at + 16, 3);
    } else if (top.in_mem) {
        try copySlot(st.e, other_at, top_at);
    } else if (other.in_mem) {
        try copySlot(st.e, top_at, other_at);
    }
    // Each position now holds the other's item in the other's representation.
    std.mem.swap(Slot, top, other);
}

/// Calls `helper(&top, &second[, &third], &result)`; the result replaces
/// the deepest operand. Pure helpers keep nothing in the context, so the
/// stack pointer stays unsynced.
pub fn pureHelper(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const shape = instr.shape();
    const count: usize = shape.pops;
    if (count == 2 and try foldTop(st, instr.op)) return;
    for (0..count) |n| try st.materialize(n);
    try e.lea(.rdi, R.sp, st.disp(0));
    try e.lea(.rsi, R.sp, st.disp(1));
    if (count == 3) {
        try e.lea(.rdx, R.sp, st.disp(2));
        try e.movRR(.rcx, .rdx);
    } else {
        try e.movRR(.rdx, .rsi);
    }
    try e.callMem(R.helpers, shape.helper);
    try st.drop(count);
    try st.pushMem();
}

/// DIV and MOD: one hardware divide when both operands fit 64 bits and the
/// divisor is not zero, else the helper.
pub fn divMod(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, instr.op)) return;
    try st.materialize(0);
    try st.materialize(1);
    const top = st.disp(0);
    const second = st.disp(1);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try e.load(.rax, R.sp, limbDisp(top, 1));
    try e.aluRM(.@"or", .rax, R.sp, limbDisp(top, 2));
    try e.aluRM(.@"or", .rax, R.sp, limbDisp(top, 3));
    for (1..4) |limb| try e.aluRM(.@"or", .rax, R.sp, limbDisp(second, limb));
    try cg.jcc(.ne, slow);
    try e.load(.rcx, R.sp, second);
    try e.testRR(.rcx, .rcx);
    try cg.jcc(.e, slow);
    try e.load(.rax, R.sp, top);
    try e.movImm(.rdx, 0);
    try e.div(.rcx);
    // The divisor's high limbs are zero, so only limb 0 changes.
    try e.store(R.sp, second, if (instr.op == 0x04) .rax else .rdx);
    try cg.jmp(done);
    cg.bind(slow);
    try e.lea(.rdi, R.sp, top);
    try e.lea(.rsi, R.sp, second);
    try e.movRR(.rdx, .rsi);
    try e.callMem(R.helpers, instr.shape().helper);
    cg.bind(done);
    try st.drop(2);
    try st.pushMem();
}

/// Emit `dest = src << shift` for `0 < shift < 256` (safe when `dest == src`).
fn emitShlConst(e: *Emitter, dest: i32, src: i32, shift: u8) Error!void {
    const w: usize = shift / 64;
    const b: u6 = @intCast(shift % 64);
    const regs = [4]Reg{ .r8, .r9, .r10, .r11 };
    const n_src: usize = 4 - w;
    for (0..n_src) |i| try e.load(regs[i], R.sp, limbDisp(src, i));
    if (b != 0) {
        var i: usize = n_src;
        while (i > 1) {
            i -= 1;
            try e.shldImm(regs[i], regs[i - 1], b);
        }
        try e.shlImm(regs[0], b);
    }
    for (0..n_src) |i| try e.store(R.sp, limbDisp(dest, i + w), regs[i]);
    for (0..w) |i| try e.storeImm32(R.sp, limbDisp(dest, i), 0);
}

/// Emit `dest = src >> shift` (logical) for `0 < shift < 256`.
fn emitShrConst(e: *Emitter, dest: i32, src: i32, shift: u8) Error!void {
    const w: usize = shift / 64;
    const b: u6 = @intCast(shift % 64);
    const regs = [4]Reg{ .r8, .r9, .r10, .r11 };
    const n_src: usize = 4 - w;
    for (0..n_src) |i| try e.load(regs[i], R.sp, limbDisp(src, i + w));
    if (b != 0) {
        for (0..n_src - 1) |i| try e.shrdImm(regs[i], regs[i + 1], b);
        try e.shrImm(regs[n_src - 1], b);
    }
    for (0..n_src) |i| try e.store(R.sp, limbDisp(dest, i), regs[i]);
    for (n_src..4) |i| try e.storeImm32(R.sp, limbDisp(dest, i), 0);
}

/// Emit `dest = src >> shift` (arithmetic) for `0 < shift < 256`.
fn emitSarConst(e: *Emitter, dest: i32, src: i32, shift: u8) Error!void {
    const w: usize = shift / 64;
    const b: u6 = @intCast(shift % 64);
    const regs = [4]Reg{ .r8, .r9, .r10, .r11 };
    const n_src: usize = 4 - w;
    for (0..n_src) |i| try e.load(regs[i], R.sp, limbDisp(src, i + w));
    if (b != 0) {
        for (0..n_src - 1) |i| try e.shrdImm(regs[i], regs[i + 1], b);
        try e.sarImm(regs[n_src - 1], b);
    }
    for (0..n_src) |i| try e.store(R.sp, limbDisp(dest, i), regs[i]);
    if (w > 0) {
        try e.movRR(.rax, regs[n_src - 1]);
        try e.sarImm(.rax, 63);
        for (n_src..4) |i| try e.store(R.sp, limbDisp(dest, i), .rax);
    }
}

/// SHL (0x1B), SHR (0x1C), SAR (0x1D): inline for all constant shifts and
/// runtime shifts < 64; helper fallback for runtime shifts >= 64.
pub fn shiftOp(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, instr.op)) return;
    const dest = st.disp(1);
    if (try st.known(0)) |shift_u256| {
        if (shift_u256 == 0) {
            try st.drop(1);
            return;
        }
        if (shift_u256 >= 256) {
            if (instr.op == 0x1D) {
                try st.materialize(1);
                try e.load(.rax, R.sp, limbDisp(dest, 3));
                try e.sarImm(.rax, 63);
                for (0..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
                try st.drop(2);
                return st.pushMem();
            }
            try st.drop(2);
            return st.pushConst(0);
        }
        try st.materialize(1);
        const sh: u8 = @intCast(shift_u256);
        switch (instr.op) {
            0x1B => try emitShlConst(e, dest, dest, sh),
            0x1C => try emitShrConst(e, dest, dest, sh),
            0x1D => try emitSarConst(e, dest, dest, sh),
            else => return error.UnsupportedOpcode,
        }
        try st.drop(2);
        return st.pushMem();
    }

    // Runtime shift amount: fast inline path when shift < 64.
    try st.materialize(0);
    try st.materialize(1);
    const top = st.disp(0);
    const second = st.disp(1);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try e.load(.rax, R.sp, limbDisp(top, 1));
    try e.aluRM(.@"or", .rax, R.sp, limbDisp(top, 2));
    try e.aluRM(.@"or", .rax, R.sp, limbDisp(top, 3));
    try cg.jcc(.ne, slow);
    try e.load(.rcx, R.sp, top);
    try e.aluRI(.cmp, .rcx, 64);
    try cg.jcc(.ae, slow);
    const regs = [4]Reg{ .r8, .r9, .r10, .r11 };
    for (0..4) |i| try e.load(regs[i], R.sp, limbDisp(second, i));
    switch (instr.op) {
        0x1B => {
            try e.shldCl(regs[3], regs[2]);
            try e.shldCl(regs[2], regs[1]);
            try e.shldCl(regs[1], regs[0]);
            try e.shlCl(regs[0]);
        },
        0x1C => {
            try e.shrdCl(regs[0], regs[1]);
            try e.shrdCl(regs[1], regs[2]);
            try e.shrdCl(regs[2], regs[3]);
            try e.shrCl(regs[3]);
        },
        0x1D => {
            try e.shrdCl(regs[0], regs[1]);
            try e.shrdCl(regs[1], regs[2]);
            try e.shrdCl(regs[2], regs[3]);
            try e.sarCl(regs[3]);
        },
        else => return error.UnsupportedOpcode,
    }
    for (0..4) |i| try e.store(R.sp, limbDisp(second, i), regs[i]);
    try cg.jmp(done);
    cg.bind(slow);
    try e.lea(.rdi, R.sp, top);
    try e.lea(.rsi, R.sp, second);
    try e.movRR(.rdx, .rsi);
    try e.callMem(R.helpers, instr.shape().helper);
    cg.bind(done);
    try st.drop(2);
    try st.pushMem();
}

/// BYTE (0x1A): 1-load inline path for constant byte index, helper fallback for dynamic.
pub fn byteOp(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, 0x1A)) return;
    if (try st.known(0)) |idx| {
        if (idx >= 32) {
            try st.drop(2);
            return st.pushConst(0);
        }
        try st.materialize(1);
        const dest = st.disp(1);
        const le_byte: i32 = @intCast(31 - idx);
        try e.loadByteZero(.rax, R.sp, dest + le_byte);
        try e.store(R.sp, dest, .rax);
        for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
        try st.drop(2);
        return st.pushMem();
    }
    return pureHelper(cg, instr);
}

/// SIGNEXTEND (0x0B): inline for constant byte position, helper fallback for dynamic.
pub fn signExtendOp(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, 0x0B)) return;
    if (try st.known(0)) |b_u256| {
        if (b_u256 >= 31) {
            try st.drop(1);
            return;
        }
        try st.materialize(1);
        const dest = st.disp(1);
        const b: usize = @intCast(b_u256);
        const w: usize = b / 8;
        const bit_in_limb: u6 = @intCast(((b % 8) + 1) * 8);
        try e.load(.rax, R.sp, limbDisp(dest, w));
        if (bit_in_limb < 64) {
            const sh: u6 = @intCast(64 - @as(u7, bit_in_limb));
            try e.shlImm(.rax, sh);
            try e.sarImm(.rax, sh);
            try e.store(R.sp, limbDisp(dest, w), .rax);
        }
        try e.sarImm(.rax, 63);
        for (w + 1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
        try st.drop(2);
        return st.pushMem();
    }
    return pureHelper(cg, instr);
}

/// SDIV (0x05) and SMOD (0x07): inline signed 64-bit hardware idiv fast path,
/// else helper fallback (handles 256-bit, div-by-0, and i64::MIN / -1).
pub fn sdivMod(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, instr.op)) return;
    try st.materialize(0);
    try st.materialize(1);
    const top = st.disp(0);
    const second = st.disp(1);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();

    // Check dividend `top` fits in i64: sign-extend limb 0 via cqo into rdx, verify limbs 1..3 == rdx.
    try e.load(.rax, R.sp, top);
    try e.cqo();
    try e.movRR(.r8, .rdx);
    try e.aluRM(.xor, .r8, R.sp, limbDisp(top, 1));
    try e.movRR(.r9, .rdx);
    try e.aluRM(.xor, .r9, R.sp, limbDisp(top, 2));
    try e.aluRR(.@"or", .r8, .r9);
    try e.movRR(.r9, .rdx);
    try e.aluRM(.xor, .r9, R.sp, limbDisp(top, 3));
    try e.aluRR(.@"or", .r8, .r9);
    try cg.jcc(.ne, slow);

    // Check divisor `second` fits in i64 and != 0 and != -1 (avoids i64::MIN / -1 trap cleanly).
    try e.load(.rax, R.sp, second);
    try e.testRR(.rax, .rax);
    try cg.jcc(.e, slow);
    try e.aluRI(.cmp, .rax, -1);
    try cg.jcc(.e, slow);
    try e.cqo();
    try e.movRR(.r8, .rdx);
    try e.aluRM(.xor, .r8, R.sp, limbDisp(second, 1));
    try e.movRR(.r9, .rdx);
    try e.aluRM(.xor, .r9, R.sp, limbDisp(second, 2));
    try e.aluRR(.@"or", .r8, .r9);
    try e.movRR(.r9, .rdx);
    try e.aluRM(.xor, .r9, R.sp, limbDisp(second, 3));
    try e.aluRR(.@"or", .r8, .r9);
    try cg.jcc(.ne, slow);

    try e.movRR(.rcx, .rax);
    try e.load(.rax, R.sp, top);
    try e.cqo();
    try e.idiv(.rcx);
    const res: Reg = if (instr.op == 0x05) .rax else .rdx;
    try e.store(R.sp, second, res);
    if (res != .rax) try e.movRR(.rax, res);
    try e.sarImm(.rax, 63);
    for (1..4) |limb| try e.store(R.sp, limbDisp(second, limb), .rax);
    try cg.jmp(done);

    cg.bind(slow);
    try e.lea(.rdi, R.sp, top);
    try e.lea(.rsi, R.sp, second);
    try e.movRR(.rdx, .rsi);
    try e.callMem(R.helpers, instr.shape().helper);
    cg.bind(done);
    try st.drop(2);
    try st.pushMem();
}

/// CLZ with BSR, which every x86-64 CPU has (LZCNT needs ABM).
pub fn clz(cg: *Codegen) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try st.known(0)) |value| {
        try st.drop(1);
        return st.pushConst(@clz(value));
    }
    const dest = st.disp(0);
    const found = try cg.newLabel();
    const write = try cg.newLabel();
    for (0..4) |index| {
        try e.load(.rax, R.sp, limbDisp(dest, 3 - index));
        try e.movImm(.rcx, 64 * index);
        try e.testRR(.rax, .rax);
        try cg.jcc(.ne, found);
    }
    try e.movImm(.rax, 256);
    try cg.jmp(write);
    cg.bind(found);
    // For a set bit at index i, the leading zeros are 63 - i == i ^ 63.
    try e.bsr(.rax, .rax);
    try e.aluRI(.xor, .rax, 63);
    try e.aluRR(.add, .rax, .rcx);
    cg.bind(write);
    try e.store(R.sp, dest, .rax);
    for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
}

/// Loads the top item into rax as a 64-bit offset, or branches to `slow`
/// when it does not fit 64 bits.
fn offsetToRax(cg: *Codegen, slow: codegen.Label) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try st.known(0)) |value| {
        const offset = std.math.cast(u64, value) orelse return cg.jmp(slow);
        return e.movImm(.rax, offset);
    }
    const at = st.disp(0);
    try e.load(.rax, R.sp, limbDisp(at, 1));
    try e.aluRM(.@"or", .rax, R.sp, limbDisp(at, 2));
    try e.aluRM(.@"or", .rax, R.sp, limbDisp(at, 3));
    try cg.jcc(.ne, slow);
    try e.load(.rax, R.sp, at);
}

/// Branches to `slow` unless `[rax, rax + 32)` lies inside the buffer whose
/// length is at `len_field`; then turns rax into the address of its byte.
fn boundWord(cg: *Codegen, slow: codegen.Label, len_field: i32, ptr_field: i32) Error!void {
    const e = &cg.e;
    try e.load(.rcx, R.ctx, len_field);
    try e.aluRI(.sub, .rcx, 32);
    try cg.jcc(.b, slow);
    try e.aluRR(.cmp, .rax, .rcx);
    try cg.jcc(.a, slow);
    try e.aluRM(.add, .rax, R.ctx, ptr_field);
}

pub const WordLoad = enum { mload, calldataload };

/// MLOAD and CALLDATALOAD: a byte-swapped inline load when the 32 bytes are
/// in bounds, else the helper (expansion, or a truncated calldata tail).
pub fn loadWord(cg: *Codegen, which: WordLoad, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    try st.flushBelow(1);
    try st.sync();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try offsetToRax(cg, slow);
    switch (which) {
        .mload => try boundWord(cg, slow, ctxOffset("memory_len"), ctxOffset("memory_ptr")),
        .calldataload => try boundWord(cg, slow, ctxOffset("calldata_len"), ctxOffset("calldata_ptr")),
    }
    // Byte 0 is the most significant: the first 8 bytes are limb 3.
    for (0..4) |index| {
        try e.load(.rcx, .rax, @intCast(8 * index));
        try e.bswap(.rcx);
        try e.store(R.sp, limbDisp(0, 3 - index), .rcx);
    }
    try cg.jmp(done);
    cg.bind(slow);
    try st.emitDeferred(0);
    switch (which) {
        .mload => try cg.ctxCallBody(helper, null),
        .calldataload => {
            try e.store(R.ctx, ctxOffset("stack_ptr"), R.sp);
            try e.movRR(.rdi, R.ctx);
            try e.callMem(R.helpers, helper);
        },
    }
    cg.bind(done);
    try st.setMem(0);
}

pub const WordStore = enum { mstore, mstore8 };

/// MSTORE and MSTORE8: an inline store when the bytes are inside active
/// memory, else the helper, which charges and performs the expansion.
pub fn storeWord(cg: *Codegen, which: WordStore, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    try st.flushBelow(2);
    try st.sync();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try offsetToRax(cg, slow);
    const value = try st.operand(1);
    switch (which) {
        .mstore => {
            try boundWord(cg, slow, ctxOffset("memory_len"), ctxOffset("memory_ptr"));
            for (0..4) |index| {
                switch (value) {
                    .constant => |word| try e.movImm(.rcx, @byteSwap(limbOf(word, 3 - index))),
                    .mem => |at| {
                        try e.load(.rcx, R.sp, limbDisp(at, 3 - index));
                        try e.bswap(.rcx);
                    },
                }
                try e.store(.rax, @intCast(8 * index), .rcx);
            }
        },
        .mstore8 => {
            try e.aluRM(.cmp, .rax, R.ctx, ctxOffset("memory_len"));
            try cg.jcc(.ae, slow);
            try e.aluRM(.add, .rax, R.ctx, ctxOffset("memory_ptr"));
            try loadLimb(e, .rcx, value, 0);
            try e.store8(.rax, 0, .rcx);
        },
    }
    try e.aluRI(.add, R.sp, 64);
    try cg.jmp(done);
    cg.bind(slow);
    try st.emitDeferred(0);
    try st.emitDeferred(1);
    try cg.ctxCallBody(helper, null);
    cg.bind(done);
    try st.afterCall(2, 0);
}

const testing = std.testing;

test "constants, DUP and SWAP of constants, and POP emit no code" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var st = Stack{ .e = &e, .allocator = testing.allocator };
    defer st.deinit();
    try st.begin(0);
    try st.pushConst(1);
    try st.pushConst(2);
    try dup(&st, 2);
    try swap(&st, 2);
    try testing.expectEqual(@as(?u256, 1), try st.known(2));
    try testing.expectEqual(@as(?u256, 2), try st.known(1));
    try testing.expectEqual(@as(?u256, 1), try st.known(0));
    try testing.expect(try foldTop(&st, 0x01));
    try testing.expectEqual(@as(?u256, 3), try st.known(0));
    try st.drop(1);
    try testing.expectEqual(@as(usize, 0), e.bytes().len);
    try testing.expectEqual(@as(usize, 1), st.deferred);
}

test "slot displacements follow the unsynced height" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var st = Stack{ .e = &e, .allocator = testing.allocator };
    defer st.deinit();
    try st.begin(2);
    try testing.expectEqual(@as(i32, 0), st.disp(0));
    try testing.expectEqual(@as(i32, 32), st.disp(1));
    try st.pushConst(7);
    try testing.expectEqual(@as(i32, -32), st.disp(0));
    try testing.expectEqual(@as(i32, 0), st.disp(1));
    try testing.expectEqual(Operand{ .constant = 7 }, try st.operand(0));
    try testing.expectEqual(Operand{ .mem = 0 }, try st.operand(1));
    try st.flush();
    try testing.expectEqual(Operand{ .mem = -32 }, try st.operand(0));
    try testing.expectEqual(@as(?u256, 7), try st.known(0));
    // movq $7, -32(%r13) and three movq $0: no flag-changing instruction.
    try testing.expectEqual(@as(usize, 32), e.bytes().len);
    try st.sync();
    try testing.expectEqual(@as(i32, 0), st.disp(0));
    // leaq -32(%r13), %r13
    try testing.expectEqualSlices(u8, &.{ 0x4D, 0x8D, 0x6D, 0xE0 }, e.bytes()[32..]);
    try st.drop(3);
    try testing.expectEqual(@as(i32, 64), st.disp(-1));
    try testing.expectError(error.UnsupportedOpcode, st.slot(0));
}

test "a deferred constant swapped with a slot costs one copy" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var st = Stack{ .e = &e, .allocator = testing.allocator };
    defer st.deinit();
    try st.begin(1);
    try st.pushConst(9);
    try swap(&st, 1);
    try testing.expectEqual(@as(?u256, null), try st.known(0));
    try testing.expectEqual(Operand{ .constant = 9 }, try st.operand(1));
    try testing.expectEqual(@as(usize, 1), st.deferred);
    // Two movdqu loads from 0(%r13) and two stores to -32(%r13).
    try testing.expectEqual(@as(usize, 24), e.bytes().len);
}
