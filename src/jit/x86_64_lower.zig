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

/// One EVM stack item: either a deferred compile-time constant or a
/// 256-bit value currently residing at byte displacement `mem` from `R.sp`
/// (as `R.sp` stood at `begin` / last `sync`). Multiple `Slot` entries may
/// alias the same `mem` displacement (zero-instruction `DUP`), and `SWAP`
/// merely swaps two `Slot` structs (zero instructions).
pub const Slot = union(enum) {
    constant: u256,
    mem: i32,
};

/// Where to read an item's limbs from: its memory displacement from `R.sp`
/// or a compile-time constant.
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
    /// The block's view of the stack, deepest first.
    slots: std.ArrayList(Slot) = .empty,
    /// The height (`slots.items.len`) whose top item `R.sp` points at.
    synced: usize = 0,
    /// Lowest (most negative) stack-slot displacement checked safe by `max_growth`.
    min_disp: i32 = 0,
    /// Highest (most positive) stack-slot displacement checked safe by `min_stack`.
    max_disp: i32 = -32,

    pub fn deinit(self: *Stack) void {
        self.slots.deinit(self.allocator);
    }

    /// Starts a block that needs `min_stack` items (all in canonical homes)
    /// and may grow by up to `max_growth` slots above entry.
    pub fn begin(self: *Stack, min_stack: usize, max_growth: usize) Error!void {
        self.slots.clearRetainingCapacity();
        for (0..min_stack) |i| {
            const d: i32 = @intCast((@as(i64, @intCast(min_stack)) - 1 - @as(i64, @intCast(i))) * 32);
            try self.slots.append(self.allocator, .{ .mem = d });
        }
        self.synced = min_stack;
        self.min_disp = -@as(i32, @intCast(max_growth)) * 32;
        self.max_disp = (@as(i32, @intCast(min_stack)) - 1) * 32;
    }

    /// True when every slot is in its canonical home and R.sp is already synced.
    pub fn isFlushedSynced(self: *const Stack) bool {
        if (self.slots.items.len != self.synced) return false;
        for (self.slots.items, 0..) |sl, i| {
            if (sl != .mem or sl.mem != self.homeAt(i)) return false;
        }
        return true;
    }

    /// Extends the window downward by extra canonical in-memory slots below the
    /// deepest currently tracked entry (used when continuing across fallthrough blocks).
    pub fn extend(self: *Stack, extra: usize) Error!void {
        if (extra == 0) return;
        const old_len = self.slots.items.len;
        try self.slots.ensureUnusedCapacity(self.allocator, extra);
        self.slots.items.len = old_len + extra;
        @memmove(self.slots.items[extra..], self.slots.items[0..old_len]);
        self.synced += extra;
        for (0..extra) |i| {
            self.slots.items[i] = .{ .mem = self.homeAt(i) };
        }
        const new_max = self.homeAt(0);
        if (new_max > self.max_disp) self.max_disp = new_max;
    }

    /// Guaranteed available items on stack once synced to current height.
    pub fn availItemsAfterSync(self: *const Stack) i64 {
        const delta: i64 = self.disp(0);
        return @divExact(@as(i64, self.max_disp) - delta, 32) + 1;
    }

    /// Guaranteed free headroom slots above top once synced to current height.
    pub fn availHeadroomAfterSync(self: *const Stack) i64 {
        const delta: i64 = self.disp(0);
        return @divExact(-(@as(i64, self.min_disp) - delta), 32);
    }

    /// Canonical home displacement from `R.sp` of `slots.items[idx]` (deepest = 0).
    pub fn homeAt(self: *const Stack, idx: usize) i32 {
        return @intCast((@as(i64, @intCast(self.synced)) - 1 - @as(i64, @intCast(idx))) * 32);
    }

    /// The `n`th item from the top.
    pub fn slot(self: *Stack, n: usize) Error!*Slot {
        const len = self.slots.items.len;
        if (n >= len) return error.UnsupportedOpcode;
        return &self.slots.items[len - 1 - n];
    }

    /// Canonical home displacement from `R.sp` of the `n`th item from the top;
    /// -1 is the slot the next push fills.
    pub fn disp(self: *const Stack, n: i64) i32 {
        const above = @as(i64, @intCast(self.slots.items.len)) - @as(i64, @intCast(self.synced));
        return @intCast((n - above) * 32);
    }

    pub fn known(self: *Stack, n: usize) Error!?u256 {
        return switch ((try self.slot(n)).*) {
            .constant => |v| v,
            .mem => null,
        };
    }

    pub fn operand(self: *Stack, n: usize) Error!Operand {
        return switch ((try self.slot(n)).*) {
            .constant => |v| .{ .constant = v },
            .mem => |d| .{ .mem = d },
        };
    }

    pub fn pushConst(self: *Stack, value: u256) Error!void {
        try self.slots.append(self.allocator, .{ .constant = value });
    }

    pub fn pushMemAt(self: *Stack, at: i32) Error!void {
        try self.slots.append(self.allocator, .{ .mem = at });
    }

    pub fn drop(self: *Stack, count: usize) Error!void {
        const len = self.slots.items.len;
        if (count > len) return error.UnsupportedOpcode;
        self.slots.shrinkRetainingCapacity(len - count);
    }

    /// True if any slot in `slots.items[0..limit]` currently lives at `d`.
    pub fn isUsedBelow(self: *const Stack, limit: usize, d: i32) bool {
        for (self.slots.items[0..limit]) |s| {
            if (s == .mem and s.mem == d) return true;
        }
        return false;
    }

    /// Picks a safe memory slot inside `[min_disp, max_disp]` not used by any
    /// slot in `slots.items[0..keep_limit]` and distinct from optional `avoid0`/`avoid1`.
    /// Prefers `preferred` (normally the result's canonical home) so `flush` stays a no-op.
    pub fn allocDisp(self: *const Stack, keep_limit: usize, preferred: i32, avoid0: ?i32, avoid1: ?i32) Error!i32 {
        if (preferred >= self.min_disp and preferred <= self.max_disp and
            (avoid0 == null or preferred != avoid0.?) and
            (avoid1 == null or preferred != avoid1.?) and
            !self.isUsedBelow(keep_limit, preferred))
        {
            return preferred;
        }
        var d: i32 = self.max_disp;
        while (d >= self.min_disp) : (d -= 32) {
            if ((avoid0 == null or d != avoid0.?) and
                (avoid1 == null or d != avoid1.?) and
                !self.isUsedBelow(keep_limit, d))
            {
                return d;
            }
        }
        return error.UnsupportedOpcode;
    }

    /// Allocate a free slot for a brand-new push (keeps all existing slots).
    pub fn allocPush(self: *Stack) Error!i32 {
        const pref = self.disp(-1);
        const d = try self.allocDisp(self.slots.items.len, pref, null, null);
        try self.pushMemAt(d);
        return d;
    }

    /// Writes value into [base + at]. Changes no CPU flag.
    pub fn emitConstAtReg(e: *Emitter, base: Reg, at: i32, value: u256) Error!void {
        for (0..4) |limb| {
            const offset: i32 = at + @as(i32, @intCast(8 * limb));
            const word = limbOf(value, limb);
            if (simm32(word)) |imm| {
                try e.storeImm32(base, offset, imm);
                continue;
            }
            try e.movImm(R.tmp, word);
            try e.store(base, offset, R.tmp);
        }
    }

    /// Writes value into [R.sp + at]. Changes no CPU flag.
    pub fn emitConstAt(self: *Stack, at: i32, value: u256) Error!void {
        return emitConstAtReg(self.e, R.sp, at, value);
    }

    /// Materializes `slots.items[len - 1 - n]` into a memory slot (allocating a
    /// free slot if it was a constant) and returns its memory displacement.
    pub fn materializeToMem(self: *Stack, n: usize) Error!i32 {
        const s = try self.slot(n);
        switch (s.*) {
            .mem => |d| return d,
            .constant => |v| {
                const pref = self.disp(@intCast(n));
                const d = try self.allocDisp(self.slots.items.len, pref, null, null);
                try self.emitConstAt(d, v);
                s.* = .{ .mem = d };
                return d;
            },
        }
    }

    /// Parallel-moves every `.mem` slot into its canonical home `homeAt(i)` and
    /// materializes every `.constant` into its canonical home. Changes NO CPU flags!
    pub fn flush(self: *Stack) Error!void {
        const len = self.slots.items.len;
        if (len == 0) return;
        const e = self.e;

        // Phase 1: move all .mem slots whose current disp != homeAt(i) into homeAt(i).
        while (true) {
            var any_unplaced = false;
            var moved_one = false;

            // Try to find an unplaced .mem slot whose destination homeAt(i) is NOT
            // currently needed as a source by any other unplaced .mem slot.
            for (0..len) |i| {
                const cur = self.slots.items[i];
                if (cur != .mem) continue;
                const dst = self.homeAt(i);
                if (cur.mem == dst) continue;
                any_unplaced = true;
                var blocked = false;
                for (0..len) |j| {
                    if (j == i) continue;
                    const other = self.slots.items[j];
                    if (other == .mem and other.mem == dst and other.mem != self.homeAt(j)) {
                        blocked = true;
                        break;
                    }
                }
                if (!blocked) {
                    try copySlot(e, dst, cur.mem);
                    self.slots.items[i] = .{ .mem = dst };
                    moved_one = true;
                }
            }

            if (!any_unplaced) break;
            if (moved_one) continue;

            // Only pure cycles remain: break one cycle using xmm2:xmm3 as temporary.
            var start_idx: usize = 0;
            for (0..len) |i| {
                if (self.slots.items[i] == .mem and self.slots.items[i].mem != self.homeAt(i)) {
                    start_idx = i;
                    break;
                }
            }
            const saved_disp = self.homeAt(start_idx);
            try e.movdquLoad(2, R.sp, saved_disp);
            try e.movdquLoad(3, R.sp, saved_disp + 16);

            var cur_idx = start_idx;
            while (true) {
                const dst = self.homeAt(cur_idx);
                const src = self.slots.items[cur_idx].mem;
                if (src == saved_disp) {
                    try e.movdquStore(R.sp, dst, 2);
                    try e.movdquStore(R.sp, dst + 16, 3);
                    self.slots.items[cur_idx] = .{ .mem = dst };
                    break;
                }
                try copySlot(e, dst, src);
                self.slots.items[cur_idx] = .{ .mem = dst };
                // Find the slot whose homeAt(next) == src (guaranteed unique in a cycle).
                var found_next = false;
                for (0..len) |j| {
                    if (self.slots.items[j] == .mem and self.homeAt(j) == src and self.slots.items[j].mem != src) {
                        cur_idx = j;
                        found_next = true;
                        break;
                    }
                }
                if (!found_next) break;
            }
        }

        // Phase 2: materialize all deferred constants into their canonical homes.
        for (0..len) |i| {
            if (self.slots.items[i] == .constant) {
                const dst = self.homeAt(i);
                try self.emitConstAt(dst, self.slots.items[i].constant);
                self.slots.items[i] = .{ .mem = dst };
            }
        }
    }

    /// Points `R.sp` at the top item (must be called after `flush()`). Changes no flag.
    pub fn sync(self: *Stack) Error!void {
        const delta = self.disp(0);
        if (delta != 0) {
            try self.e.lea(R.sp, R.sp, delta);
            for (self.slots.items) |*s| {
                if (s.* == .mem) s.mem -= delta;
            }
            self.min_disp -= delta;
            self.max_disp -= delta;
        }
        self.synced = self.slots.items.len;
    }

    /// Records a helper that worked on the flushed, synced stack through the
    /// context: it removed `pops` items and added `pushes`.
    pub fn afterCall(self: *Stack, pops: usize, pushes: usize) Error!void {
        try self.drop(pops);
        const net_shift: i32 = (@as(i32, @intCast(pops)) - @as(i32, @intCast(pushes))) * 32;
        // R.sp moved by net_shift inside the helper!
        for (self.slots.items) |*s| {
            if (s.* == .mem) s.mem -= net_shift;
        }
        self.min_disp -= net_shift;
        self.max_disp -= net_shift;
        for (0..pushes) |p| {
            const d: i32 = @intCast((@as(i64, @intCast(pushes)) - 1 - @as(i64, @intCast(p))) * 32);
            try self.slots.append(self.allocator, .{ .mem = d });
        }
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
    const keep_len = st.slots.items.len - 2;
    const pref = st.disp(1);
    const dest = blk: {
        // Prefer updating an unaliased popped operand in place (saves copies!).
        if (second == .mem and !st.isUsedBelow(keep_len, second.mem) and
            (op != 0x03 or top != .mem or top.mem != second.mem))
        {
            break :blk second.mem;
        }
        if (top == .mem and !st.isUsedBelow(keep_len, top.mem)) {
            if (op == 0x03 and second == .constant) break :blk top.mem;
            if (op != 0x03 and second == .constant) break :blk top.mem;
        }
        break :blk try st.allocDisp(keep_len, pref, null, null);
    };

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
            try st.pushMemAt(dest);
            return;
        }
    }

    // Fast small-constant ADD (mem + k) or SUB (mem - k) with carry/borrow skip:
    // on loop counters (i+1, n-1, ptr+32), carry/borrow is almost always 0 so limbs 1..3 are untouched.
    if (op == 0x01 and ((top == .constant and second == .mem) or (second == .constant and top == .mem))) {
        const c = if (top == .constant) top.constant else second.constant;
        const src_m = if (top == .mem) top.mem else second.mem;
        if (c == 0) {
            try st.drop(2);
            return st.pushMemAt(src_m);
        }
        if (c <= 0x7fff_ffff and dest == src_m) {
            const imm: i32 = @intCast(c);
            const done = try cg.newLabel();
            try e.aluMI(.add, R.sp, dest, imm);
            try cg.jcc(.ae, done);
            try e.aluMI(.adc, R.sp, limbDisp(dest, 1), 0);
            try e.aluMI(.adc, R.sp, limbDisp(dest, 2), 0);
            try e.aluMI(.adc, R.sp, limbDisp(dest, 3), 0);
            cg.bind(done);
            try st.drop(2);
            return st.pushMemAt(dest);
        }
    }
    if (op == 0x03 and top == .mem and second == .mem and top.mem == second.mem) {
        try st.drop(2);
        return st.pushConst(0);
    }
    if (op == 0x03 and second == .constant and top == .mem) {
        const c = second.constant;
        if (c == 0) {
            try st.drop(2);
            return st.pushMemAt(top.mem);
        }
        if (c <= 0x7fff_ffff and dest == top.mem) {
            const imm: i32 = @intCast(c);
            const done = try cg.newLabel();
            try e.aluMI(.sub, R.sp, dest, imm);
            try cg.jcc(.ae, done);
            try e.aluMI(.sbb, R.sp, limbDisp(dest, 1), 0);
            try e.aluMI(.sbb, R.sp, limbDisp(dest, 2), 0);
            try e.aluMI(.sbb, R.sp, limbDisp(dest, 3), 0);
            cg.bind(done);
            try st.drop(2);
            return st.pushMemAt(dest);
        }
    }

    // Commutative op updating second (or top) in place when dest matches it.
    const in_place_second = op != 0x03 and second == .mem and dest == second.mem;
    const in_place_top = op != 0x03 and top == .mem and dest == top.mem and !in_place_second;
    for (0..4) |limb| {
        const alu = chain[@intFromBool(limb > 0)];
        if (in_place_second) {
            try loadLimb(e, .rax, top, limb);
            try e.aluMR(alu, R.sp, limbDisp(dest, limb), .rax);
            continue;
        }
        if (in_place_top) {
            try loadLimb(e, .rax, second, limb);
            try e.aluMR(alu, R.sp, limbDisp(dest, limb), .rax);
            continue;
        }
        try loadLimb(e, .rax, top, limb);
        try aluLimb(e, alu, .rax, second, limb);
        try e.store(R.sp, limbDisp(dest, limb), .rax);
    }
    try st.drop(2);
    try st.pushMemAt(dest);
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
    const keep_len = st.slots.items.len - 2;
    const dest = blk: {
        if (second == .mem and !st.isUsedBelow(keep_len, second.mem)) break :blk second.mem;
        if (top == .mem and !st.isUsedBelow(keep_len, top.mem)) break :blk top.mem;
        break :blk try st.allocDisp(keep_len, st.disp(1), null, null);
    };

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
            try st.drop(2);
            return st.pushMemAt(cm.mem);
        }
        if ((cm.val & (cm.val - 1)) == 0) {
            const shift: u8 = @intCast(@ctz(cm.val));
            try emitShlConst(e, dest, cm.mem, shift);
            try st.drop(2);
            return st.pushMemAt(dest);
        }
        if (std.math.cast(u64, cm.val)) |k| {
            try e.movImm(.r11, k);
            try emitMul4x1(e, dest, cm.mem, .r11);
            try st.drop(2);
            return st.pushMemAt(dest);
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
        try st.pushMemAt(dest);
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
    try st.pushMemAt(dest);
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
pub fn copySlotBetween(e: *Emitter, dst_reg: Reg, dst_at: i32, src_reg: Reg, src_at: i32) Error!void {
    try e.movdquLoad(0, src_reg, src_at);
    try e.movdquLoad(1, src_reg, src_at + 16);
    try e.movdquStore(dst_reg, dst_at, 0);
    try e.movdquStore(dst_reg, dst_at + 16, 1);
}

pub fn pushReg(st: *Stack, reg: Reg) Error!void {
    const dest = try st.allocPush();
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
    const src = (try st.operand(0)).mem;
    const keep_len = st.slots.items.len - 1;
    if (!st.isUsedBelow(keep_len, src)) {
        for (0..4) |limb| try st.e.notMem(R.sp, limbDisp(src, limb));
        return;
    }
    const dest = try st.allocDisp(keep_len, st.disp(0), src, null);
    for (0..4) |limb| {
        try st.e.load(.rax, R.sp, limbDisp(src, limb));
        try st.e.not(.rax);
        try st.e.store(R.sp, limbDisp(dest, limb), .rax);
    }
    (try st.slot(0)).* = .{ .mem = dest };
}

/// Copies the 32-byte slot at `from` to the slot at `to`.
fn copySlot(e: *Emitter, to: i32, from: i32) Error!void {
    try e.movdquLoad(0, R.sp, from);
    try e.movdquLoad(1, R.sp, from + 16);
    try e.movdquStore(R.sp, to, 0);
    try e.movdquStore(R.sp, to + 16, 1);
}

/// DUPn: zero emitted instructions (aliases the source Slot).
pub fn dup(st: *Stack, n: usize) Error!void {
    if (n == 0) return error.UnsupportedOpcode;
    const item = (try st.slot(n - 1)).*;
    try st.slots.append(st.allocator, item);
}

/// SWAPn: zero emitted instructions (swaps two virtual Slot descriptors).
pub fn swap(st: *Stack, n: usize) Error!void {
    const top = try st.slot(0);
    const other = try st.slot(n);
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
    const d0 = try st.materializeToMem(0);
    const d1 = try st.materializeToMem(1);
    const d2: ?i32 = if (count == 3) try st.materializeToMem(2) else null;
    const keep_len = st.slots.items.len - count;
    const out_d = try st.allocDisp(keep_len, st.disp(@intCast(count - 1)), null, null);
    try e.lea(.rdi, R.sp, d0);
    try e.lea(.rsi, R.sp, d1);
    if (count == 3) {
        try e.lea(.rdx, R.sp, d2.?);
        try e.lea(.rcx, R.sp, out_d);
    } else {
        try e.lea(.rdx, R.sp, out_d);
    }
    try e.callMem(R.helpers, shape.helper);
    try st.drop(count);
    try st.pushMemAt(out_d);
}

/// DIV and MOD: one hardware divide when both operands fit 64 bits and the
/// divisor is not zero, else the helper.
pub fn divMod(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, instr.op)) return;
    const top = try st.materializeToMem(0);
    const second = try st.materializeToMem(1);
    const keep_len = st.slots.items.len - 2;
    const dest = if (!st.isUsedBelow(keep_len, second))
        second
    else
        try st.allocDisp(keep_len, st.disp(1), null, null);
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
    try e.store(R.sp, dest, if (instr.op == 0x04) .rax else .rdx);
    if (dest != second) {
        for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
    }
    try cg.jmp(done);
    cg.bind(slow);
    try e.lea(.rdi, R.sp, top);
    try e.lea(.rsi, R.sp, second);
    try e.lea(.rdx, R.sp, dest);
    try e.callMem(R.helpers, instr.shape().helper);
    cg.bind(done);
    try st.drop(2);
    try st.pushMemAt(dest);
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
    const keep_len = st.slots.items.len - 2;
    if (try st.known(0)) |shift_u256| {
        if (shift_u256 == 0) {
            try st.drop(1);
            return;
        }
        if (shift_u256 >= 256) {
            if (instr.op == 0x1D) {
                const src = try st.materializeToMem(1);
                const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(1), src, null);
                try e.load(.rax, R.sp, limbDisp(src, 3));
                try e.sarImm(.rax, 63);
                for (0..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
                try st.drop(2);
                return st.pushMemAt(dest);
            }
            try st.drop(2);
            return st.pushConst(0);
        }
        const src = try st.materializeToMem(1);
        const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(1), src, null);
        const sh: u8 = @intCast(shift_u256);
        switch (instr.op) {
            0x1B => try emitShlConst(e, dest, src, sh),
            0x1C => try emitShrConst(e, dest, src, sh),
            0x1D => try emitSarConst(e, dest, src, sh),
            else => return error.UnsupportedOpcode,
        }
        try st.drop(2);
        return st.pushMemAt(dest);
    }

    const top = try st.materializeToMem(0);
    const second = try st.materializeToMem(1);
    const dest = if (!st.isUsedBelow(keep_len, second)) second else try st.allocDisp(keep_len, st.disp(1), null, null);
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
    for (0..4) |i| try e.store(R.sp, limbDisp(dest, i), regs[i]);
    try cg.jmp(done);
    cg.bind(slow);
    try e.lea(.rdi, R.sp, top);
    try e.lea(.rsi, R.sp, second);
    try e.lea(.rdx, R.sp, dest);
    try e.callMem(R.helpers, instr.shape().helper);
    cg.bind(done);
    try st.drop(2);
    try st.pushMemAt(dest);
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
        const src = try st.materializeToMem(1);
        const keep_len = st.slots.items.len - 2;
        const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(1), src, null);
        const le_byte: i32 = @intCast(31 - idx);
        try e.loadByteZero(.rax, R.sp, src + le_byte);
        try e.store(R.sp, dest, .rax);
        for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
        try st.drop(2);
        return st.pushMemAt(dest);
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
        const src = try st.materializeToMem(1);
        const keep_len = st.slots.items.len - 2;
        const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(1), src, null);
        const b: usize = @intCast(b_u256);
        const w: usize = b / 8;
        const bit_in_limb: u6 = @intCast(((b % 8) + 1) * 8);
        if (dest != src) {
            for (0..w) |limb| {
                try e.load(.rax, R.sp, limbDisp(src, limb));
                try e.store(R.sp, limbDisp(dest, limb), .rax);
            }
        }
        try e.load(.rax, R.sp, limbDisp(src, w));
        if (bit_in_limb < 64) {
            const sh: u6 = @intCast(64 - @as(u7, bit_in_limb));
            try e.shlImm(.rax, sh);
            try e.sarImm(.rax, sh);
            try e.store(R.sp, limbDisp(dest, w), .rax);
        } else if (dest != src) {
            try e.store(R.sp, limbDisp(dest, w), .rax);
        }
        try e.sarImm(.rax, 63);
        for (w + 1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
        try st.drop(2);
        return st.pushMemAt(dest);
    }
    return pureHelper(cg, instr);
}

/// SDIV (0x05) and SMOD (0x07): inline signed 64-bit hardware idiv fast path.
pub fn sdivMod(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, instr.op)) return;
    const top = try st.materializeToMem(0);
    const second = try st.materializeToMem(1);
    const keep_len = st.slots.items.len - 2;
    const dest = if (!st.isUsedBelow(keep_len, second)) second else try st.allocDisp(keep_len, st.disp(1), null, null);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();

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
    try e.store(R.sp, dest, res);
    if (res != .rax) try e.movRR(.rax, res);
    try e.sarImm(.rax, 63);
    for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
    try cg.jmp(done);

    cg.bind(slow);
    try e.lea(.rdi, R.sp, top);
    try e.lea(.rsi, R.sp, second);
    try e.lea(.rdx, R.sp, dest);
    try e.callMem(R.helpers, instr.shape().helper);
    cg.bind(done);
    try st.drop(2);
    try st.pushMemAt(dest);
}

/// CLZ with BSR, which every x86-64 CPU has (LZCNT needs ABM).
pub fn clz(cg: *Codegen) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try st.known(0)) |value| {
        try st.drop(1);
        return st.pushConst(@clz(value));
    }
    const src = (try st.operand(0)).mem;
    const keep_len = st.slots.items.len - 1;
    const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(0), src, null);
    const found = try cg.newLabel();
    const write = try cg.newLabel();
    for (0..4) |index| {
        try e.load(.rax, R.sp, limbDisp(src, 3 - index));
        try e.movImm(.rcx, 64 * index);
        try e.testRR(.rax, .rax);
        try cg.jcc(.ne, found);
    }
    try e.movImm(.rax, 256);
    try cg.jmp(write);
    cg.bind(found);
    try e.bsr(.rax, .rax);
    try e.aluRI(.xor, .rax, 63);
    try e.aluRR(.add, .rax, .rcx);
    cg.bind(write);
    try e.store(R.sp, dest, .rax);
    for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
    (try st.slot(0)).* = .{ .mem = dest };
}

/// Loads the top item into rax as a 64-bit offset, or branches to `slow`
/// when it does not fit 64 bits.
fn offsetToRax(cg: *Codegen, slow: codegen.Label) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    switch (try st.operand(0)) {
        .constant => |value| {
            const offset = std.math.cast(u64, value) orelse return cg.jmp(slow);
            return e.movImm(.rax, offset);
        },
        .mem => |at| {
            try e.load(.rax, R.sp, limbDisp(at, 1));
            try e.aluRM(.@"or", .rax, R.sp, limbDisp(at, 2));
            try e.aluRM(.@"or", .rax, R.sp, limbDisp(at, 3));
            try cg.jcc(.ne, slow);
            try e.load(.rax, R.sp, at);
        },
    }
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

/// MLOAD and CALLDATALOAD: zero-flush byte-swapped inline load when the 32 bytes
/// are in bounds, else jumps to an out-of-line MemSlowStub that invokes the
/// helper using the 64-byte scratch buffer on rsp.
pub fn loadWord(cg: *Codegen, which: WordLoad, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const off_op = try st.operand(0);
    const keep_len = st.slots.items.len - 1;
    const dest = if (off_op == .mem and !st.isUsedBelow(keep_len, off_op.mem))
        off_op.mem
    else
        try st.allocDisp(keep_len, st.disp(0), null, null);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try offsetToRax(cg, slow);
    switch (which) {
        .mload => try boundWord(cg, slow, ctxOffset("memory_len"), ctxOffset("memory_ptr")),
        .calldataload => try boundWord(cg, slow, ctxOffset("calldata_len"), ctxOffset("calldata_ptr")),
    }
    for (0..4) |index| {
        try e.load(.rcx, .rax, @intCast(8 * index));
        try e.bswap(.rcx);
        try e.store(R.sp, limbDisp(dest, 3 - index), .rcx);
    }
    cg.bind(done);
    try cg.addMemSlowStub(.{
        .entry = slow,
        .done = done,
        .kind = if (which == .mload) .mload else .calldataload,
        .helper = helper,
        .off_op = off_op,
        .val_op = .{ .constant = 0 },
        .dest = dest,
    });
    try st.drop(1);
    try st.pushMemAt(dest);
}

pub const WordStore = enum { mstore, mstore8 };

/// MSTORE and MSTORE8: zero-flush inline store when the bytes are inside active
/// memory, else jumps to an out-of-line MemSlowStub.
pub fn storeWord(cg: *Codegen, which: WordStore, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const off_op = try st.operand(0);
    const val_op = try st.operand(1);
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    try offsetToRax(cg, slow);
    switch (which) {
        .mstore => {
            try boundWord(cg, slow, ctxOffset("memory_len"), ctxOffset("memory_ptr"));
            for (0..4) |index| {
                switch (val_op) {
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
            switch (val_op) {
                .constant => |word| try e.movImm(.rcx, @as(u8, @truncate(word))),
                .mem => |at| try e.load(.rcx, R.sp, at),
            }
            try e.store8(.rax, 0, .rcx);
        },
    }
    cg.bind(done);
    try cg.addMemSlowStub(.{
        .entry = slow,
        .done = done,
        .kind = if (which == .mstore) .mstore else .mstore8,
        .helper = helper,
        .off_op = off_op,
        .val_op = val_op,
        .dest = 0,
    });
    try st.drop(2);
}

const testing = std.testing;

test "constants, DUP and SWAP of constants, and POP emit no code" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var st = Stack{ .e = &e, .allocator = testing.allocator };
    defer st.deinit();
    try st.begin(0, 8);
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
    try testing.expectEqual(@as(usize, 1), st.slots.items.len);
}

test "slot displacements follow the unsynced height" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var st = Stack{ .e = &e, .allocator = testing.allocator };
    defer st.deinit();
    try st.begin(2, 8);
    try testing.expectEqual(@as(i32, 0), st.disp(0));
    try testing.expectEqual(@as(i32, 32), st.disp(1));
    try st.pushConst(7);
    try testing.expectEqual(@as(i32, -32), st.disp(0));
    try testing.expectEqual(@as(i32, 0), st.disp(1));
    try testing.expectEqual(Operand{ .constant = 7 }, try st.operand(0));
    try testing.expectEqual(Operand{ .mem = 0 }, try st.operand(1));
    try st.flush();
    try testing.expectEqual(Operand{ .mem = -32 }, try st.operand(0));
    try testing.expectEqual(@as(?u256, null), try st.known(0));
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

test "DUP and SWAP emit zero instructions until flush" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var st = Stack{ .e = &e, .allocator = testing.allocator };
    defer st.deinit();
    try st.begin(1, 8);
    try st.pushConst(9);
    try swap(&st, 1);
    try testing.expectEqual(@as(?u256, null), try st.known(0));
    try testing.expectEqual(Operand{ .mem = 0 }, try st.operand(0));
    try testing.expectEqual(Operand{ .constant = 9 }, try st.operand(1));
    try testing.expectEqual(@as(usize, 0), e.bytes().len);
    try dup(&st, 1);
    try testing.expectEqual(Operand{ .mem = 0 }, try st.operand(0));
    try testing.expectEqual(@as(usize, 0), e.bytes().len);
}
