//! x86-64 lowering of EVM stack values and 256-bit operations.
//!
//! `Stack` models the block stack with four virtual representations:
//! - `.constant(u256)`: deferred compile-time constant (zero instructions until needed)
//! - `.reg64(Reg)`: 64-bit unsigned value in one ref-counted GPR (limbs 1..3 known 0)
//! - `.reg256([4]?Reg)`: 256-bit value in up to 4 ref-counted GPRs (`null` limb = known 0)
//! - `.mem(i32)`: 256-bit value at `[R.sp + disp]`
//!
//! Scratch registers `rax`, `rcx`, `rdx` are never allocated to stack items.
//! Allocatable GPRs: `r8..r11`, `rsi`, `rdi`, `rbx`, `r15` (plus `rbp` when `!count_budget`).
//! Loop headers carry up to 2 top stack items in fixed GPRs across backedges.
//! All flush, spill, sync, and carry-transfer sequences use only flag-preserving
//! instructions (MOV, LEA, MOVDQU).

const std = @import("std");
const root = @import("root.zig");
const x86 = @import("x86_64_emitter.zig");
const analysis = @import("analysis.zig");
const a64_lower = @import("lower.zig");
const codegen = @import("x86_64_codegen.zig");
const x86_64_fast = @import("x86_64_fast.zig");

const Codegen = codegen.Codegen;
const Emitter = x86.Emitter;
const Instr = analysis.Instr;

pub const Reg = x86.Reg;
pub const Cond = x86.Cond;
pub const Alu = x86.Alu;
pub const Error = x86.Error || error{ UnsupportedOpcode, UnboundLabel };

/// Compile-time evaluation of a pure opcode; shared with the AArch64 backend.
pub const fold = a64_lower.fold;

/// Pinned registers (callee-saved under System V ABI).
pub const R = struct {
    pub const ctx: Reg = .r12;
    pub const sp: Reg = .r13;
    pub const gas: Reg = .r14;
    pub const budget: Reg = .rbp;
    /// Scratch register for wide immediates (never in allocatable pool).
    pub const tmp: Reg = .rdx;
};

pub fn ctxOffset(comptime name: []const u8) i32 {
    return @offsetOf(root.JitContext, name);
}

pub const RegLimbs = [4]?Reg;

pub const Slot = union(enum) {
    constant: u256,
    reg64: Reg,
    reg256: RegLimbs,
    mem: i32,

    pub fn isNarrow(self: Slot) bool {
        return switch (self) {
            .constant => |v| v <= std.math.maxInt(u64),
            .reg64 => true,
            .reg256 => |l| l[1] == null and l[2] == null and l[3] == null,
            .mem => false,
        };
    }

    pub fn hasRegs(self: Slot) bool {
        return switch (self) {
            .reg64 => true,
            .reg256 => |l| l[0] != null or l[1] != null or l[2] != null or l[3] != null,
            .constant, .mem => false,
        };
    }
};

pub const Operand = Slot;

pub const alloc_mask_budget: u16 =
    (@as(u16, 1) << @backingInt(Reg.r8)) |
    (@as(u16, 1) << @backingInt(Reg.r9)) |
    (@as(u16, 1) << @backingInt(Reg.r10)) |
    (@as(u16, 1) << @backingInt(Reg.r11)) |
    (@as(u16, 1) << @backingInt(Reg.rsi)) |
    (@as(u16, 1) << @backingInt(Reg.rdi)) |
    (@as(u16, 1) << @backingInt(Reg.rbx)) |
    (@as(u16, 1) << @backingInt(Reg.r15));

pub const alloc_mask_full: u16 = alloc_mask_budget | (@as(u16, 1) << @backingInt(Reg.rbp));

/// Callee-saved allocatable GPRs (survive C helper calls with zero spill/reload).
const callee_saved_alloc_mask: u16 =
    (@as(u16, 1) << @backingInt(Reg.rbx)) |
    (@as(u16, 1) << @backingInt(Reg.r15)) |
    (@as(u16, 1) << @backingInt(Reg.rbp));

/// Caller-saved allocatable GPRs (saved/restored by cold stubs around C calls).
pub const caller_saved_alloc = [_]Reg{ .r8, .r9, .r10, .r11, .rsi, .rdi };

pub fn carryRegs(position: usize) Error![4]Reg {
    return switch (position) {
        0 => .{ .r8, .r9, .r10, .r11 },
        1 => .{ .rsi, .rdi, .rbx, .rbp },
        else => error.UnsupportedOpcode,
    };
}

pub fn maxCarry(count_budget: bool) u8 {
    return if (count_budget) 1 else 2;
}

fn regBit(r: Reg) u16 {
    return @as(u16, 1) << @backingInt(r);
}

pub fn limbOf(value: u256, limb: usize) u64 {
    return @truncate(value >> @intCast(64 * limb));
}

pub fn simm32(value: u64) ?i32 {
    return std.math.cast(i32, @as(i64, @bitCast(value)));
}

pub const Stack = struct {
    e: *Emitter,
    allocator: std.mem.Allocator,
    slots: std.ArrayList(Slot) = .empty,
    synced: usize = 0,
    min_disp: i32 = 0,
    max_disp: i32 = -32,
    refs: [16]u32 = @splat(0),
    alloc_mask: u16 = alloc_mask_budget,
    free_mask: u16 = alloc_mask_budget,
    /// Bit `i` is set when `slots.items[i]` is statically proven to be 0 or 1.
    bit_slots: u128 = 0,
    /// Optional block-entry constant table from `analysis.propagateBlockConstants`.
    entry_consts_ptr: ?*const analysis.EntryConsts = null,
    /// Bit `d` (`0..const_depth`) is set while stack memory `[R.sp + d*32]` still
    /// holds `entry_consts_ptr.?[d]` unmodified, letting `flushPrefix` skip writes.
    entry_consts_clean: u32 = 0,

    pub fn deinit(self: *Stack) void {
        self.slots.deinit(self.allocator);
    }

    pub fn setBudgetMode(self: *Stack, count_budget: bool) void {
        self.alloc_mask = if (count_budget) alloc_mask_budget else alloc_mask_full;
        self.free_mask = self.alloc_mask;
        self.refs = @splat(0);
    }

    pub fn retainReg(self: *Stack, r: Reg) void {
        const idx = @backingInt(r);
        self.refs[idx] += 1;
        self.free_mask &= ~regBit(r);
    }

    pub fn releaseReg(self: *Stack, r: Reg) void {
        const idx = @backingInt(r);
        self.refs[idx] -= 1;
        if (self.refs[idx] == 0) self.free_mask |= regBit(r) & self.alloc_mask;
    }

    pub fn retainSlot(self: *Stack, sl: Slot) void {
        switch (sl) {
            .reg64 => |r| self.retainReg(r),
            .reg256 => |l| for (l) |mr| if (mr) |r| self.retainReg(r),
            .constant, .mem => {},
        }
    }

    pub fn releaseSlot(self: *Stack, sl: Slot) void {
        switch (sl) {
            .reg64 => |r| self.releaseReg(r),
            .reg256 => |l| for (l) |mr| if (mr) |r| self.releaseReg(r),
            .constant, .mem => {},
        }
    }

    pub fn liveMask(self: *const Stack) u16 {
        return (~self.free_mask) & self.alloc_mask;
    }

    pub fn begin(self: *Stack, min_stack: usize, max_growth: usize) Error!void {
        self.slots.clearRetainingCapacity();
        self.refs = @splat(0);
        self.free_mask = self.alloc_mask;
        self.bit_slots = 0;
        self.entry_consts_ptr = null;
        self.entry_consts_clean = 0;
        for (0..min_stack) |i| {
            const d: i32 = @intCast((@as(i64, @intCast(min_stack)) - 1 - @as(i64, @intCast(i))) * 32);
            try self.slots.append(self.allocator, .{ .mem = d });
        }
        self.synced = min_stack;
        self.min_disp = -@as(i32, @intCast(max_growth)) * 32;
        self.max_disp = (@as(i32, @intCast(min_stack)) - 1) * 32;
    }

    pub fn applyEntryConsts(self: *Stack, consts_opt: ?*const analysis.EntryConsts, carry: u8) void {
        const consts = consts_opt orelse return;
        self.entry_consts_ptr = consts;
        self.entry_consts_clean = 0;
        const len = self.slots.items.len;
        const limit = @min(len, analysis.const_depth);
        for (0..limit) |d| {
            const val = consts[d] orelse continue;
            const idx = len - 1 - d;
            self.releaseSlot(self.slots.items[idx]);
            self.slots.items[idx] = .{ .constant = val };
            if (val <= 1) self.setBitAt(idx, true);
            if (d >= carry) self.entry_consts_clean |= (@as(u32, 1) << @intCast(d));
        }
    }

    fn entryConstSlotIndex(disp_val: i32) ?u5 {
        if (disp_val < 0 or @mod(disp_val, 32) != 0) return null;
        const d: i32 = @divExact(disp_val, 32);
        if (d >= analysis.const_depth) return null;
        return @intCast(d);
    }

    pub fn isCleanEntryConst(self: *const Stack, disp_val: i32, value: u256) bool {
        const d = entryConstSlotIndex(disp_val) orelse return false;
        if ((self.entry_consts_clean & (@as(u32, 1) << d)) == 0) return false;
        const consts = self.entry_consts_ptr orelse return false;
        return consts[d] == value;
    }

    pub fn isCleanEntryDisp(self: *const Stack, disp_val: i32) bool {
        const d = entryConstSlotIndex(disp_val) orelse return false;
        return (self.entry_consts_clean & (@as(u32, 1) << d)) != 0;
    }

    pub fn invalidateEntryConst(self: *Stack, disp_val: i32) void {
        const d = entryConstSlotIndex(disp_val) orelse return;
        self.entry_consts_clean &= ~(@as(u32, 1) << d);
    }

    pub fn setBitAt(self: *Stack, idx: usize, val: bool) void {
        if (idx >= 128) return;
        const mask = @as(u128, 1) << @intCast(idx);
        if (val) self.bit_slots |= mask else self.bit_slots &= ~mask;
    }

    pub fn isBitAt(self: *const Stack, idx: usize) bool {
        if (idx >= 128) return false;
        return (self.bit_slots & (@as(u128, 1) << @intCast(idx))) != 0;
    }

    pub fn markTopBit(self: *Stack) void {
        if (self.slots.items.len > 0) self.setBitAt(self.slots.items.len - 1, true);
    }

    pub fn peekIsBit(self: *const Stack, n: usize) bool {
        const len = self.slots.items.len;
        if (n >= len) return false;
        return self.isBitAt(len - 1 - n);
    }

    pub fn beginCarried(self: *Stack, min_stack: usize, max_growth: usize, carry: u8) Error!void {
        try self.begin(min_stack, max_growth);
        for (0..carry) |pos| {
            const regs = try carryRegs(pos);
            const limbs: RegLimbs = .{ regs[0], regs[1], regs[2], regs[3] };
            for (regs) |r| self.retainReg(r);
            self.slots.items[min_stack - 1 - pos] = .{ .reg256 = limbs };
        }
    }

    /// True when `transferCarry(carry)` would emit nothing: the top `carry`
    /// items already sit in their carry registers and every item below is
    /// at its home, with the stack pointer synced.
    pub fn carryInPlace(self: *const Stack, carry: u8) Error!bool {
        const len = self.slots.items.len;
        if (carry == 0 or carry > len or self.synced != len) return false;
        for (self.slots.items[0 .. len - carry], 0..) |sl, i| {
            const home = self.homeAt(i);
            switch (sl) {
                .mem => |m| if (m != home) return false,
                .constant => |v| if (!self.isCleanEntryConst(home, v)) return false,
                .reg64, .reg256 => return false,
            }
        }
        for (0..carry) |pos| {
            const want = try carryRegs(pos);
            const sl = self.slots.items[len - 1 - pos];
            if (sl != .reg256) return false;
            for (sl.reg256, want) |have, reg| {
                if (have != reg) return false;
            }
        }
        return true;
    }

    pub fn isFlushedSynced(self: *const Stack) bool {
        if (self.slots.items.len != self.synced) return false;
        for (self.slots.items, 0..) |sl, i| {
            const home = self.homeAt(i);
            switch (sl) {
                .mem => |m| if (m != home) return false,
                .constant => |v| if (!self.isCleanEntryConst(home, v)) return false,
                .reg64, .reg256 => return false,
            }
        }
        return true;
    }

    pub fn extend(self: *Stack, extra: usize) Error!void {
        if (extra == 0) return;
        self.entry_consts_clean = 0;
        const old_len = self.slots.items.len;
        try self.slots.ensureUnusedCapacity(self.allocator, extra);
        self.slots.items.len = old_len + extra;
        @memmove(self.slots.items[extra..], self.slots.items[0..old_len]);
        self.bit_slots = if (extra >= 128) 0 else self.bit_slots << @intCast(extra);
        self.synced += extra;
        for (0..extra) |i| {
            self.slots.items[i] = .{ .mem = self.homeAt(i) };
        }
        const new_max = self.homeAt(0);
        if (new_max > self.max_disp) self.max_disp = new_max;
    }

    pub fn availItemsAfterSync(self: *const Stack) i64 {
        const delta: i64 = self.disp(0);
        return @divExact(@as(i64, self.max_disp) - delta, 32) + 1;
    }

    pub fn availHeadroomAfterSync(self: *const Stack) i64 {
        const delta: i64 = self.disp(0);
        return @divExact(-(@as(i64, self.min_disp) - delta), 32);
    }

    pub fn homeAt(self: *const Stack, idx: usize) i32 {
        return @intCast((@as(i64, @intCast(self.synced)) - 1 - @as(i64, @intCast(idx))) * 32);
    }

    pub fn slot(self: *Stack, n: usize) Error!*Slot {
        const len = self.slots.items.len;
        if (n >= len) return error.UnsupportedOpcode;
        return &self.slots.items[len - 1 - n];
    }

    pub fn disp(self: *const Stack, n: i64) i32 {
        const above = @as(i64, @intCast(self.slots.items.len)) - @as(i64, @intCast(self.synced));
        return @intCast((n - above) * 32);
    }

    pub fn known(self: *Stack, n: usize) Error!?u256 {
        return switch ((try self.slot(n)).*) {
            .constant => |v| v,
            else => null,
        };
    }

    pub fn operand(self: *Stack, n: usize) Error!Operand {
        return (try self.slot(n)).*;
    }

    pub fn pushConst(self: *Stack, value: u256) Error!void {
        try self.slots.append(self.allocator, .{ .constant = value });
        self.setBitAt(self.slots.items.len - 1, false);
    }

    pub fn pushMemAt(self: *Stack, at: i32) Error!void {
        self.invalidateEntryConst(at);
        try self.slots.append(self.allocator, .{ .mem = at });
        self.setBitAt(self.slots.items.len - 1, false);
    }

    pub fn pushSlotOwned(self: *Stack, sl: Slot) Error!void {
        try self.slots.append(self.allocator, sl);
        self.setBitAt(self.slots.items.len - 1, false);
    }

    pub fn drop(self: *Stack, count: usize) Error!void {
        const len = self.slots.items.len;
        if (count > len) return error.UnsupportedOpcode;
        for (len - count..len) |i| {
            self.releaseSlot(self.slots.items[i]);
            self.setBitAt(i, false);
        }
        self.slots.shrinkRetainingCapacity(len - count);
    }

    pub fn popRaw(self: *Stack) Error!Slot {
        const len = self.slots.items.len;
        if (len == 0) return error.UnsupportedOpcode;
        const item = self.slots.items[len - 1];
        self.setBitAt(len - 1, false);
        self.slots.items.len = len - 1;
        return item;
    }

    pub fn isUsedBelow(self: *const Stack, limit: usize, d: i32) bool {
        for (self.slots.items[0..limit]) |s| {
            if (s == .mem and s.mem == d) return true;
        }
        return false;
    }

    pub fn allocDisp(self: *Stack, keep_limit: usize, preferred: i32, avoid0: ?i32, avoid1: ?i32) Error!i32 {
        if (preferred >= self.min_disp and preferred <= self.max_disp and
            (avoid0 == null or preferred != avoid0.?) and
            (avoid1 == null or preferred != avoid1.?) and
            !self.isUsedBelow(keep_limit, preferred) and
            !self.isCleanEntryDisp(preferred))
        {
            return preferred;
        }
        var d: i32 = self.max_disp;
        while (d >= self.min_disp) : (d -= 32) {
            if ((avoid0 == null or d != avoid0.?) and
                (avoid1 == null or d != avoid1.?) and
                !self.isUsedBelow(keep_limit, d) and
                !self.isCleanEntryDisp(d))
            {
                return d;
            }
        }
        // Fallback: reuse a clean entry-constant slot and mark it dirty so flush rewrites it.
        d = self.max_disp;
        while (d >= self.min_disp) : (d -= 32) {
            if ((avoid0 == null or d != avoid0.?) and
                (avoid1 == null or d != avoid1.?) and
                !self.isUsedBelow(keep_limit, d))
            {
                self.invalidateEntryConst(d);
                return d;
            }
        }
        return error.UnsupportedOpcode;
    }

    pub fn allocPush(self: *Stack) Error!i32 {
        const pref = self.disp(-1);
        const d = try self.allocDisp(self.slots.items.len, pref, null, null);
        try self.pushMemAt(d);
        return d;
    }

    /// Stores a slot's 4 limbs into `[base + at]`. Changes NO CPU flags!
    pub fn storeSlotTo(e: *Emitter, base: Reg, at: i32, sl: Slot) Error!void {
        switch (sl) {
            .constant => |v| try emitConstAtReg(e, base, at, v),
            .mem => |src| {
                if (base == R.sp and src == at) return;
                try copySlotBetween(e, base, at, R.sp, src);
            },
            .reg64 => |r| {
                try e.store(base, at, r);
                for (1..4) |limb| try e.storeImm32(base, at + @as(i32, @intCast(8 * limb)), 0);
            },
            .reg256 => |limbs| {
                for (0..4) |limb| {
                    const off = at + @as(i32, @intCast(8 * limb));
                    if (limbs[limb]) |r| {
                        try e.store(base, off, r);
                    } else {
                        try e.storeImm32(base, off, 0);
                    }
                }
            },
        }
    }

    pub fn spillOneAvoiding(self: *Stack, avoid0: ?i32, avoid1: ?i32) Error!bool {
        for (self.slots.items, 0..) |*sl, i| {
            if (!sl.hasRegs()) continue;
            const d = try self.allocDisp(self.slots.items.len, self.homeAt(i), avoid0, avoid1);
            try storeSlotTo(self.e, R.sp, d, sl.*);
            self.releaseSlot(sl.*);
            sl.* = .{ .mem = d };
            return true;
        }
        return false;
    }

    /// Moves the stack slot that shares every register of `limbs` with a popped
    /// operand to its home in memory, so the operand can be changed in place.
    /// Returns false, emitting nothing, when no single slot holds the other
    /// reference or its home is taken. Changes no CPU flags.
    pub fn unshareReg256(self: *Stack, limbs: RegLimbs) Error!bool {
        for (limbs) |mr| {
            const r = mr orelse return false;
            if (self.refs[@backingInt(r)] != 2) return false;
        }
        const len = self.slots.items.len;
        for (self.slots.items, 0..) |*sl, i| {
            if (sl.* != .reg256 or !std.meta.eql(sl.reg256, limbs)) continue;
            const home = self.homeAt(i);
            if (home < self.min_disp or home > self.max_disp) return false;
            if (self.isUsedBelow(len, home)) return false;
            try storeSlotTo(self.e, R.sp, home, sl.*);
            self.releaseSlot(sl.*);
            sl.* = .{ .mem = home };
            return true;
        }
        return false;
    }

    pub fn spillAllRegs(self: *Stack) Error!void {
        for (self.slots.items, 0..) |*sl, i| {
            if (!sl.hasRegs()) continue;
            const d = try self.allocDisp(self.slots.items.len, self.homeAt(i), null, null);
            try storeSlotTo(self.e, R.sp, d, sl.*);
            self.releaseSlot(sl.*);
            sl.* = .{ .mem = d };
        }
    }

    pub fn allocRegAvoiding(self: *Stack, avoid0: ?i32, avoid1: ?i32) Error!Reg {
        while (self.free_mask == 0) {
            if (!try self.spillOneAvoiding(avoid0, avoid1)) return error.UnsupportedOpcode;
        }
        const preferred = self.free_mask & callee_saved_alloc_mask;
        const pick = if (preferred != 0) preferred else self.free_mask;
        const bit: u4 = @intCast(@ctz(pick));
        const r: Reg = @fromBackingInt(@intCast(bit));
        self.retainReg(r);
        return r;
    }

    pub fn allocReg(self: *Stack) Error!Reg {
        return self.allocRegAvoiding(null, null);
    }

    pub fn tryAllocFreeReg(self: *Stack) ?Reg {
        if (self.free_mask == 0) return null;
        const preferred = self.free_mask & callee_saved_alloc_mask;
        const pick = if (preferred != 0) preferred else self.free_mask;
        const bit: u4 = @intCast(@ctz(pick));
        const r: Reg = @fromBackingInt(@intCast(bit));
        self.retainReg(r);
        return r;
    }

    pub fn allocOverAvoiding(self: *Stack, candidate: ?Reg, avoid0: ?i32, avoid1: ?i32) Error!Reg {
        if (candidate) |r| {
            if (self.refs[@backingInt(r)] == 1) {
                self.retainReg(r);
                return r;
            }
        }
        return self.allocRegAvoiding(avoid0, avoid1);
    }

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

    pub fn emitConstAt(self: *Stack, at: i32, value: u256) Error!void {
        return emitConstAtReg(self.e, R.sp, at, value);
    }

    pub fn materializeToMem(self: *Stack, n: usize) Error!i32 {
        const s = try self.slot(n);
        switch (s.*) {
            .mem => |d| return d,
            else => {
                const pref = self.disp(@intCast(n));
                const d = try self.allocDisp(self.slots.items.len, pref, null, null);
                try storeSlotTo(self.e, R.sp, d, s.*);
                self.releaseSlot(s.*);
                s.* = .{ .mem = d };
                return d;
            },
        }
    }

    fn flushPrefix(self: *Stack, limit: usize) Error!void {
        if (limit == 0) return;
        const e = self.e;

        while (true) {
            var any_unplaced = false;
            var moved_one = false;

            for (0..limit) |i| {
                const cur = self.slots.items[i];
                if (cur != .mem) continue;
                const dst = self.homeAt(i);
                if (cur.mem == dst) continue;
                any_unplaced = true;
                var blocked = false;
                for (0..limit) |j| {
                    if (j == i) continue;
                    const other = self.slots.items[j];
                    if (other == .mem and other.mem == dst and other.mem != self.homeAt(j)) {
                        blocked = true;
                        break;
                    }
                }
                if (!blocked) {
                    self.invalidateEntryConst(dst);
                    try copySlot(e, dst, cur.mem);
                    self.slots.items[i] = .{ .mem = dst };
                    moved_one = true;
                }
            }

            if (!any_unplaced) break;
            if (moved_one) continue;

            var start_idx: usize = 0;
            for (0..limit) |i| {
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
                self.invalidateEntryConst(dst);
                if (src == saved_disp) {
                    try e.movdquStore(R.sp, dst, 2);
                    try e.movdquStore(R.sp, dst + 16, 3);
                    self.slots.items[cur_idx] = .{ .mem = dst };
                    break;
                }
                try copySlot(e, dst, src);
                self.slots.items[cur_idx] = .{ .mem = dst };
                var found_next = false;
                for (0..limit) |j| {
                    if (self.slots.items[j] == .mem and self.homeAt(j) == src and self.slots.items[j].mem != src) {
                        cur_idx = j;
                        found_next = true;
                        break;
                    }
                }
                if (!found_next) break;
            }
        }

        for (0..limit) |i| {
            const sl = self.slots.items[i];
            if (sl == .mem) continue;
            const dst = self.homeAt(i);
            if (sl == .constant and self.isCleanEntryConst(dst, sl.constant)) {
                self.slots.items[i] = .{ .mem = dst };
                continue;
            }
            self.invalidateEntryConst(dst);
            try storeSlotTo(e, R.sp, dst, sl);
            self.releaseSlot(sl);
            self.slots.items[i] = .{ .mem = dst };
        }
    }

    pub fn flush(self: *Stack) Error!void {
        try self.flushPrefix(self.slots.items.len);
        self.refs = @splat(0);
        self.free_mask = self.alloc_mask;
    }

    pub fn transferCarry(self: *Stack, carry: u8) Error!void {
        const len = self.slots.items.len;
        if (carry == 0 or carry > len) {
            try self.flush();
            try self.sync();
            return;
        }
        const e = self.e;
        const keep_mem = len - carry;

        var carried: [2]Slot = undefined;
        var saved_in_rsp: [2]bool = .{ false, false };
        for (0..carry) |pos| {
            const sl = self.slots.items[len - 1 - pos];
            carried[pos] = sl;
            if (sl == .mem) {
                var collides = false;
                for (0..keep_mem) |i| {
                    if (self.homeAt(i) == sl.mem) {
                        collides = true;
                        break;
                    }
                }
                if (collides) {
                    try copySlotBetween(e, .rsp, @intCast(pos * 32), R.sp, sl.mem);
                    saved_in_rsp[pos] = true;
                }
            }
        }

        try self.flushPrefix(keep_mem);

        const LimbSrc = union(enum) {
            reg: Reg,
            mem: i32,
            rsp_mem: i32,
            imm: u64,
        };
        const total_moves: usize = @as(usize, carry) * 4;
        var dsts: [8]Reg = undefined;
        var srcs: [8]LimbSrc = undefined;
        var done: [8]bool = @splat(false);

        for (0..carry) |pos| {
            const regs = try carryRegs(pos);
            const sl = carried[pos];
            for (0..4) |limb| {
                const k = pos * 4 + limb;
                dsts[k] = regs[limb];
                srcs[k] = switch (sl) {
                    .constant => |v| .{ .imm = limbOf(v, limb) },
                    .reg64 => |r| if (limb == 0) .{ .reg = r } else .{ .imm = 0 },
                    .reg256 => |ls| if (ls[limb]) |r| .{ .reg = r } else .{ .imm = 0 },
                    .mem => |d| if (saved_in_rsp[pos])
                        .{ .rsp_mem = @intCast(pos * 32 + limb * 8) }
                    else
                        .{ .mem = d + @as(i32, @intCast(limb * 8)) },
                };
            }
        }

        while (true) {
            var any_reg = false;
            var moved = false;
            for (0..total_moves) |k| {
                if (done[k] or srcs[k] != .reg) continue;
                const src_r = srcs[k].reg;
                if (src_r == dsts[k]) {
                    done[k] = true;
                    continue;
                }
                any_reg = true;
                var blocked = false;
                for (0..total_moves) |j| {
                    if (j == k or done[j]) continue;
                    if (srcs[j] == .reg and srcs[j].reg == dsts[k]) {
                        blocked = true;
                        break;
                    }
                }
                if (!blocked) {
                    try e.movRR(dsts[k], src_r);
                    done[k] = true;
                    moved = true;
                }
            }
            if (!any_reg) break;
            if (moved) continue;

            var start_k: usize = 0;
            for (0..total_moves) |k| {
                if (!done[k] and srcs[k] == .reg and srcs[k].reg != dsts[k]) {
                    start_k = k;
                    break;
                }
            }
            const saved_reg = dsts[start_k];
            try e.movRR(.rax, saved_reg);
            var cur_k = start_k;
            while (true) {
                const src_r = srcs[cur_k].reg;
                if (src_r == saved_reg) {
                    try e.movRR(dsts[cur_k], .rax);
                    done[cur_k] = true;
                    break;
                }
                try e.movRR(dsts[cur_k], src_r);
                done[cur_k] = true;
                var found = false;
                for (0..total_moves) |j| {
                    if (!done[j] and srcs[j] == .reg and dsts[j] == src_r) {
                        cur_k = j;
                        found = true;
                        break;
                    }
                }
                if (!found) break;
            }
        }

        for (0..total_moves) |k| {
            if (done[k]) continue;
            switch (srcs[k]) {
                .mem => |d| try e.load(dsts[k], R.sp, d),
                .rsp_mem => |d| try e.load(dsts[k], .rsp, d),
                .imm => |v| try e.movImm(dsts[k], v),
                .reg => |r| try e.movRR(dsts[k], r),
            }
        }

        try self.sync();
    }

    pub fn sync(self: *Stack) Error!void {
        const delta = self.disp(0);
        if (delta != 0) {
            self.entry_consts_clean = 0;
            try self.e.lea(R.sp, R.sp, delta);
            for (self.slots.items) |*s| {
                if (s.* == .mem) s.mem -= delta;
            }
            self.min_disp -= delta;
            self.max_disp -= delta;
        }
        self.synced = self.slots.items.len;
    }

    pub const SavedConsts = struct {
        start: usize = 0,
        len: usize = 0,
        vals: [32]?u256 = @splat(null),
    };

    /// Snapshots known `.constant` stack slots strictly below the top `pops`
    /// items before `flush()` turns them into `.mem`. Helpers only read/write
    /// the top `pops`/`pushes` slots and never modify slots beneath them.
    pub fn saveConstsBelow(self: *const Stack, pops: usize) SavedConsts {
        var out: SavedConsts = .{};
        if (pops >= self.slots.items.len) return out;
        const keep = self.slots.items.len - pops;
        const n = @min(keep, out.vals.len);
        out.start = keep - n;
        out.len = n;
        for (0..n) |k| {
            const sl = self.slots.items[out.start + k];
            if (sl == .constant) out.vals[k] = sl.constant;
        }
        return out;
    }

    /// Restores preserved `.constant` values onto surviving `.mem` slots after
    /// `afterCall(pops, pushes)` so hoisted constants survive `CALLDATACOPY`,
    /// `MLOAD`/`MSTORE` fallbacks, and other host/helper calls.
    pub fn restoreConsts(self: *Stack, saved: SavedConsts) void {
        for (0..saved.len) |k| {
            const v = saved.vals[k] orelse continue;
            const idx = saved.start + k;
            if (idx < self.slots.items.len and self.slots.items[idx] == .mem) {
                self.slots.items[idx] = .{ .constant = v };
                if (v <= 1) self.setBitAt(idx, true);
            }
        }
    }

    pub fn afterCall(self: *Stack, pops: usize, pushes: usize) Error!void {
        self.entry_consts_clean = 0;
        try self.drop(pops);
        const net_shift: i32 = (@as(i32, @intCast(pops)) - @as(i32, @intCast(pushes))) * 32;
        for (self.slots.items) |*s| {
            if (s.* == .mem) s.mem -= net_shift;
        }
        self.min_disp -= net_shift;
        self.max_disp -= net_shift;
        for (0..pushes) |p| {
            const d: i32 = @intCast((@as(i64, @intCast(pushes)) - 1 - @as(i64, @intCast(p))) * 32);
            try self.slots.append(self.allocator, .{ .mem = d });
            self.setBitAt(self.slots.items.len - 1, false);
        }
        self.synced = self.slots.items.len;
    }
};

pub fn limbDisp(base: i32, limb: usize) i32 {
    return base + @as(i32, @intCast(8 * limb));
}

pub fn loadLimb(e: *Emitter, dst: Reg, op: Operand, limb: usize) Error!void {
    switch (op) {
        .mem => |base| return e.load(dst, R.sp, limbDisp(base, limb)),
        .constant => |value| return e.movImm(dst, limbOf(value, limb)),
        .reg64 => |r| {
            if (limb == 0) {
                if (dst != r) try e.movRR(dst, r);
            } else {
                try e.movImm(dst, 0);
            }
        },
        .reg256 => |limbs| {
            if (limbs[limb]) |r| {
                if (dst != r) try e.movRR(dst, r);
            } else {
                try e.movImm(dst, 0);
            }
        },
    }
}

pub fn aluLimb(e: *Emitter, alu: Alu, dst: Reg, op: Operand, limb: usize) Error!void {
    switch (op) {
        .mem => |base| return e.aluRM(alu, dst, R.sp, limbDisp(base, limb)),
        .constant => |value| {
            const word = limbOf(value, limb);
            if (simm32(word)) |imm| return e.aluRI(alu, dst, imm);
            try e.movImm(R.tmp, word);
            return e.aluRR(alu, dst, R.tmp);
        },
        .reg64 => |r| {
            if (limb == 0) return e.aluRR(alu, dst, r);
            return e.aluRI(alu, dst, 0);
        },
        .reg256 => |limbs| {
            if (limbs[limb]) |r| return e.aluRR(alu, dst, r);
            return e.aluRI(alu, dst, 0);
        },
    }
}

pub fn foldTop(st: *Stack, op: u8) Error!bool {
    const top = (try st.known(0)) orelse return false;
    const second = (try st.known(1)) orelse return false;
    const result = fold(op, top, second) orelse return false;
    try st.drop(2);
    try st.pushConst(result);
    return true;
}

fn canMutatePartialReg256(st: *const Stack, limbs: RegLimbs, other: Operand) bool {
    var other_mask: u16 = 0;
    switch (other) {
        .reg64 => |r| other_mask |= regBit(r),
        .reg256 => |ls| for (ls) |mr| if (mr) |r| {
            other_mask |= regBit(r);
        },
        .constant, .mem => {},
    }
    var seen_mask: u16 = 0;
    for (limbs) |mr| {
        const r = mr orelse continue;
        const bit = regBit(r);
        if ((other_mask & bit) != 0) return false;
        if ((seen_mask & bit) != 0) return false;
        if (st.refs[@backingInt(r)] != 1) return false;
        seen_mask |= bit;
    }
    return seen_mask != 0;
}

fn canMutateReg256(st: *const Stack, limbs: RegLimbs, other: Operand) bool {
    var other_mask: u16 = 0;
    switch (other) {
        .reg64 => |r| other_mask |= regBit(r),
        .reg256 => |ls| for (ls) |mr| if (mr) |r| {
            other_mask |= regBit(r);
        },
        .constant, .mem => {},
    }
    var seen_mask: u16 = 0;
    for (limbs) |mr| {
        const r = mr orelse return false;
        const bit = regBit(r);
        if ((other_mask & bit) != 0) return false;
        if ((seen_mask & bit) != 0) return false;
        if (st.refs[@backingInt(r)] != 1) return false;
        seen_mask |= bit;
    }
    return true;
}

pub fn binaryCg(cg: *Codegen, op: u8) Error!void {
    const st = &cg.st;
    if (try foldTop(st, op)) return;
    const e = st.e;
    const top = try st.popRaw();
    const second = try st.popRaw();
    errdefer {
        st.releaseSlot(top);
        st.releaseSlot(second);
    }

    const chain: [2]Alu = switch (op) {
        0x01 => .{ .add, .adc },
        0x03 => .{ .sub, .sbb },
        0x16 => .{ .@"and", .@"and" },
        0x17 => .{ .@"or", .@"or" },
        0x18 => .{ .xor, .xor },
        else => return error.UnsupportedOpcode,
    };

    if (op == 0x03) {
        if ((top == .mem and second == .mem and top.mem == second.mem) or
            (top == .reg64 and second == .reg64 and top.reg64 == second.reg64))
        {
            st.releaseSlot(top);
            st.releaseSlot(second);
            return st.pushConst(0);
        }
    }

    // Algebraic identities with 0 or max_u256.
    if (top == .constant or second == .constant) {
        const c = if (top == .constant) top.constant else second.constant;
        const other = if (top == .constant) second else top;
        if (c == 0) switch (op) {
            0x01, 0x17, 0x18 => {
                st.releaseSlot(if (top == .constant) top else second);
                return st.pushSlotOwned(other);
            },
            0x03 => if (second == .constant) {
                st.releaseSlot(second);
                return st.pushSlotOwned(top);
            },
            0x16 => {
                st.releaseSlot(top);
                st.releaseSlot(second);
                return st.pushConst(0);
            },
            else => {},
        };
        if (c == std.math.maxInt(u256)) switch (op) {
            0x16 => {
                st.releaseSlot(if (top == .constant) top else second);
                return st.pushSlotOwned(other);
            },
            0x17 => {
                st.releaseSlot(top);
                st.releaseSlot(second);
                return st.pushConst(std.math.maxInt(u256));
            },
            else => {},
        };
    }

    // Fast AND with a <=64-bit constant -> stays in ONE .reg64 GPR!
    if (op == 0x16 and ((top == .constant and top.constant <= std.math.maxInt(u64)) or
        (second == .constant and second.constant <= std.math.maxInt(u64))))
    {
        const mask_u256 = if (top == .constant) top.constant else second.constant;
        const other = if (top == .constant) second else top;
        if (mask_u256 == 0) {
            st.releaseSlot(top);
            st.releaseSlot(second);
            return st.pushConst(0);
        }
        const mask: u64 = @intCast(mask_u256);
        const cand: ?Reg = switch (other) {
            .reg64 => |r| r,
            .reg256 => |l| l[0],
            else => null,
        };
        const dst_r = try st.allocOverAvoiding(
            cand,
            if (top == .mem) top.mem else null,
            if (second == .mem) second.mem else null,
        );
        try loadLimb(e, dst_r, other, 0);
        if (mask != std.math.maxInt(u64)) {
            if (simm32(mask)) |imm| {
                try e.aluRI(.@"and", dst_r, imm);
            } else {
                try e.movImm(R.tmp, mask);
                try e.aluRR(.@"and", dst_r, R.tmp);
            }
        }
        st.releaseSlot(top);
        st.releaseSlot(second);
        try st.pushSlotOwned(.{ .reg64 = dst_r });
        if (mask_u256 == 1) st.markTopBit();
        return;
    }

    // Fast bitwise AND/OR/XOR of two narrow operands -> .reg64!
    if ((op == 0x16 or op == 0x17 or op == 0x18) and top.isNarrow() and second.isNarrow()) {
        const cand: ?Reg = if (second == .reg64) second.reg64 else if (top == .reg64) top.reg64 else null;
        const dst_r = try st.allocOverAvoiding(
            cand,
            if (top == .mem) top.mem else null,
            if (second == .mem) second.mem else null,
        );
        if (second == .reg64 and dst_r == second.reg64) {
            try aluLimb(e, chain[0], dst_r, top, 0);
        } else if (top == .reg64 and dst_r == top.reg64) {
            try aluLimb(e, chain[0], dst_r, second, 0);
        } else {
            try loadLimb(e, dst_r, top, 0);
            try aluLimb(e, chain[0], dst_r, second, 0);
        }
        st.releaseSlot(top);
        st.releaseSlot(second);
        return st.pushSlotOwned(.{ .reg64 = dst_r });
    }

    // Fast ADD/SUB of .reg256 updated IN-PLACE in its 4 GPRs!
    if (op == 0x01 and top == .constant and second == .reg256) {
        if (top.constant == 0) {
            st.releaseSlot(top);
            return st.pushSlotOwned(second);
        }
        if (top.constant <= 0x7fff_ffff and canMutateReg256(st, second.reg256, top)) {
            const d = second.reg256;
            const imm: i32 = @intCast(top.constant);
            const done = try cg.newLabel();
            try e.aluRI(.add, d[0].?, imm);
            try cg.jcc(.ae, done);
            try e.aluRI(.adc, d[1].?, 0);
            try e.aluRI(.adc, d[2].?, 0);
            try e.aluRI(.adc, d[3].?, 0);
            cg.bind(done);
            st.releaseSlot(top);
            return st.pushSlotOwned(second);
        }
    }
    if (op == 0x01 and second == .constant and top == .reg256) {
        if (second.constant == 0) {
            st.releaseSlot(second);
            return st.pushSlotOwned(top);
        }
        if (second.constant <= 0x7fff_ffff and canMutateReg256(st, top.reg256, second)) {
            const d = top.reg256;
            const imm: i32 = @intCast(second.constant);
            const done = try cg.newLabel();
            try e.aluRI(.add, d[0].?, imm);
            try cg.jcc(.ae, done);
            try e.aluRI(.adc, d[1].?, 0);
            try e.aluRI(.adc, d[2].?, 0);
            try e.aluRI(.adc, d[3].?, 0);
            cg.bind(done);
            st.releaseSlot(second);
            return st.pushSlotOwned(top);
        }
    }
    if (op == 0x03 and second == .constant and top == .reg256) {
        if (second.constant == 0) {
            st.releaseSlot(second);
            return st.pushSlotOwned(top);
        }
        if (second.constant <= 0x7fff_ffff and canMutateReg256(st, top.reg256, second)) {
            const d = top.reg256;
            const imm: i32 = @intCast(second.constant);
            const done = try cg.newLabel();
            try e.aluRI(.sub, d[0].?, imm);
            try cg.jcc(.ae, done);
            try e.aluRI(.sbb, d[1].?, 0);
            try e.aluRI(.sbb, d[2].?, 0);
            try e.aluRI(.sbb, d[3].?, 0);
            cg.bind(done);
            st.releaseSlot(second);
            return st.pushSlotOwned(top);
        }
    }

    if (op == 0x03 and top == .reg256 and canMutateReg256(st, top.reg256, second)) {
        const d = top.reg256;
        for (0..4) |limb| {
            try aluLimb(e, chain[@intFromBool(limb > 0)], d[limb].?, second, limb);
        }
        st.releaseSlot(second);
        return st.pushSlotOwned(top);
    }
    if (op == 0x16 and second == .reg256 and canMutatePartialReg256(st, second.reg256, top)) {
        for (second.reg256, 0..) |mr, limb| {
            if (mr) |r| try aluLimb(e, .@"and", r, top, limb);
        }
        st.releaseSlot(top);
        return st.pushSlotOwned(second);
    }
    if (op == 0x16 and top == .reg256 and canMutatePartialReg256(st, top.reg256, second)) {
        for (top.reg256, 0..) |mr, limb| {
            if (mr) |r| try aluLimb(e, .@"and", r, second, limb);
        }
        st.releaseSlot(second);
        return st.pushSlotOwned(top);
    }
    if (op != 0x03 and second == .reg256 and canMutateReg256(st, second.reg256, top)) {
        const d = second.reg256;
        for (0..4) |limb| {
            try aluLimb(e, chain[@intFromBool(limb > 0)], d[limb].?, top, limb);
        }
        st.releaseSlot(top);
        return st.pushSlotOwned(second);
    }
    if (op != 0x03 and top == .reg256 and canMutateReg256(st, top.reg256, second)) {
        const d = top.reg256;
        for (0..4) |limb| {
            try aluLimb(e, chain[@intFromBool(limb > 0)], d[limb].?, second, limb);
        }
        st.releaseSlot(second);
        return st.pushSlotOwned(top);
    }

    // Fast narrow ADD/SUB into 2 GPRs when free regs exist.
    if ((op == 0x01 or op == 0x03) and top.isNarrow() and second.isNarrow()) {
        const reuse_cand: ?Reg = if (op == 0x03)
            (if (top == .reg64 and st.refs[@backingInt(top.reg64)] == 1) top.reg64 else null)
        else if (second == .reg64 and st.refs[@backingInt(second.reg64)] == 1)
            second.reg64
        else if (top == .reg64 and st.refs[@backingInt(top.reg64)] == 1)
            top.reg64
        else
            null;
        const need_free: usize = if (reuse_cand != null) 1 else 2;
        if (@popCount(st.free_mask) >= need_free) {
            const r0 = if (reuse_cand) |r| blk: {
                st.retainReg(r);
                break :blk r;
            } else st.tryAllocFreeReg().?;
            const r1 = st.tryAllocFreeReg().?;
            if (op == 0x01) {
                if (second == .reg64 and r0 == second.reg64) {
                    try aluLimb(e, .add, r0, top, 0);
                } else if (top == .reg64 and r0 == top.reg64) {
                    try aluLimb(e, .add, r0, second, 0);
                } else {
                    try loadLimb(e, r0, top, 0);
                    try aluLimb(e, .add, r0, second, 0);
                }
                try e.setcc(.b, .rax);
                try e.movzxByte(r1, .rax);
                st.releaseSlot(top);
                st.releaseSlot(second);
                return st.pushSlotOwned(.{ .reg256 = .{ r0, r1, null, null } });
            } else {
                if (top == .reg64 and r0 == top.reg64) {
                    try aluLimb(e, .sub, r0, second, 0);
                } else {
                    try loadLimb(e, r0, top, 0);
                    try aluLimb(e, .sub, r0, second, 0);
                }
                try e.aluRR(.sbb, r1, r1);
                st.retainReg(r1);
                st.retainReg(r1);
                st.releaseSlot(top);
                st.releaseSlot(second);
                return st.pushSlotOwned(.{ .reg256 = .{ r0, r1, r1, r1 } });
            }
        }
    }

    // 2-limb narrow reg256{r0, r1, null, null} in-place fast path for ADD/AND/OR/XOR
    // against a narrow operand (reg64 or u64 constant) or another 2-limb reg256.
    if (op == 0x01 or op == 0x16 or op == 0x17 or op == 0x18) {
        const is_two_limb = struct {
            fn check(s: *const Stack, operand: Operand, other: Operand) ?struct { r0: Reg, r1: Reg } {
                if (operand != .reg256) return null;
                const ls = operand.reg256;
                if (ls[2] != null or ls[3] != null) return null;
                const r0 = ls[0] orelse return null;
                const r1 = ls[1] orelse return null;
                if (r0 == r1) return null;
                if (s.refs[@backingInt(r0)] != 1 or s.refs[@backingInt(r1)] != 1) return null;
                var other_mask: u16 = 0;
                switch (other) {
                    .reg64 => |r| other_mask |= regBit(r),
                    .reg256 => |ols| for (ols) |mr| if (mr) |r| {
                        other_mask |= regBit(r);
                    },
                    .constant, .mem => {},
                }
                if (((regBit(r0) | regBit(r1)) & other_mask) != 0) return null;
                return .{ .r0 = r0, .r1 = r1 };
            }
        }.check;
        const other_fits_two = struct {
            fn check(operand: Operand) bool {
                return switch (operand) {
                    .reg64 => true,
                    .constant => |v| (v >> 128) == 0,
                    .reg256 => |ls| ls[2] == null and ls[3] == null,
                    .mem => false,
                };
            }
        }.check;
        const pair: ?struct { r0: Reg, r1: Reg, other: Operand } =
            if (other_fits_two(second))
                (if (is_two_limb(st, top, second)) |p| .{ .r0 = p.r0, .r1 = p.r1, .other = second } else null)
            else if (other_fits_two(top))
                (if (is_two_limb(st, second, top)) |p| .{ .r0 = p.r0, .r1 = p.r1, .other = top } else null)
            else
                null;
        if (pair) |p| {
            if (op == 0x01) {
                if (@popCount(st.free_mask) >= 1) {
                    const r2 = st.tryAllocFreeReg().?;
                    st.retainReg(p.r0);
                    st.retainReg(p.r1);
                    try aluLimb(e, .add, p.r0, p.other, 0);
                    try aluLimb(e, .adc, p.r1, p.other, 1);
                    try e.setcc(.b, .rax);
                    try e.movzxByte(r2, .rax);
                    st.releaseSlot(top);
                    st.releaseSlot(second);
                    return st.pushSlotOwned(.{ .reg256 = .{ p.r0, p.r1, r2, null } });
                }
            } else {
                st.retainReg(p.r0);
                st.retainReg(p.r1);
                try aluLimb(e, chain[0], p.r0, p.other, 0);
                try aluLimb(e, chain[1], p.r1, p.other, 1);
                st.releaseSlot(top);
                st.releaseSlot(second);
                return st.pushSlotOwned(.{ .reg256 = .{ p.r0, p.r1, null, null } });
            }
        }
    }

    const keep_len = st.slots.items.len;
    const pref = st.disp(-1);
    const dest = blk: {
        if (second == .mem and !st.isUsedBelow(keep_len, second.mem)) break :blk second.mem;
        if (top == .mem and !st.isUsedBelow(keep_len, top.mem)) break :blk top.mem;
        break :blk try st.allocDisp(keep_len, pref, null, null);
    };

    if (op == 0x16 or op == 0x17 or op == 0x18) {
        const cm: ?struct { val: u256, mem: i32 } = if (top == .constant and second == .mem)
            .{ .val = top.constant, .mem = second.mem }
        else if (second == .constant and top == .mem)
            .{ .val = second.constant, .mem = top.mem }
        else
            null;
        if (cm) |p| {
            const in_place_cm = dest == p.mem;
            for (0..4) |limb| {
                const w = limbOf(p.val, limb);
                const d_off = limbDisp(dest, limb);
                const s_off = limbDisp(p.mem, limb);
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
                try aluLimb(e, chain[0], .rax, .{ .constant = p.val }, limb);
                try e.store(R.sp, d_off, .rax);
            }
            st.releaseSlot(top);
            st.releaseSlot(second);
            return st.pushMemAt(dest);
        }
    }

    if (op == 0x01 and ((top == .constant and second == .mem) or (second == .constant and top == .mem))) {
        const c = if (top == .constant) top.constant else second.constant;
        const src_m = if (top == .mem) top.mem else second.mem;
        if (c == 0) {
            st.releaseSlot(top);
            st.releaseSlot(second);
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
            st.releaseSlot(top);
            st.releaseSlot(second);
            return st.pushMemAt(dest);
        }
    }
    if (op == 0x03 and second == .constant and top == .mem) {
        const c = second.constant;
        if (c == 0) {
            st.releaseSlot(top);
            st.releaseSlot(second);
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
            st.releaseSlot(top);
            st.releaseSlot(second);
            return st.pushMemAt(dest);
        }
    }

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
    st.releaseSlot(top);
    st.releaseSlot(second);
    try st.pushMemAt(dest);
}

fn mulAdd(e: *Emitter, x: Reg, y: Reg, lo: Reg, hi: Reg, carry: ?Reg) Error!void {
    try e.movRR(.rax, x);
    try e.mul(y);
    try e.aluRR(.add, lo, .rax);
    try e.aluRR(.adc, hi, .rdx);
    if (carry) |reg| try e.aluRI(.adc, reg, 0);
}

fn mulLowAdd(e: *Emitter, acc: Reg, x: Reg, y: Reg) Error!void {
    try e.movRR(.rcx, x);
    try e.imulRR(.rcx, y);
    try e.aluRR(.add, acc, .rcx);
}

fn emitMul4x1Scratch(e: *Emitter, dest: i32, src: Operand, k_reg: Reg) Error!void {
    try loadLimb(e, .rax, src, 0);
    try e.mul(k_reg);
    try e.store(R.sp, dest, .rax);
    try e.movRR(.rcx, .rdx);
    try loadLimb(e, .rax, src, 1);
    try e.mul(k_reg);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.store(R.sp, limbDisp(dest, 1), .rax);
    try e.movRR(.rcx, .rdx);
    try loadLimb(e, .rax, src, 2);
    try e.mul(k_reg);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.store(R.sp, limbDisp(dest, 2), .rax);
    try e.movRR(.rcx, .rdx);
    try loadLimb(e, .rax, src, 3);
    try e.imulRR(.rax, k_reg);
    try e.aluRR(.add, .rax, .rcx);
    try e.store(R.sp, limbDisp(dest, 3), .rax);
}

fn emitMul4x1InPlaceRegs(e: *Emitter, dst: [4]Reg, k_reg: Reg) Error!void {
    try e.movRR(.rax, dst[0]);
    try e.mul(k_reg);
    try e.movRR(dst[0], .rax);
    try e.movRR(.rcx, .rdx);
    try e.movRR(.rax, dst[1]);
    try e.mul(k_reg);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.movRR(dst[1], .rax);
    try e.movRR(.rcx, .rdx);
    try e.movRR(.rax, dst[2]);
    try e.mul(k_reg);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.movRR(dst[2], .rax);
    try e.movRR(.rcx, .rdx);
    try e.movRR(.rax, dst[3]);
    try e.imulRR(.rax, k_reg);
    try e.aluRR(.add, .rax, .rcx);
    try e.movRR(dst[3], .rax);
}

fn emitMul4x1Rsp(e: *Emitter, src_off: i32, k_off: i32) Error!void {
    try e.store(.rsp, 80, .r8);
    try e.store(.rsp, 88, .r9);
    try e.load(.r9, .rsp, 0);
    try e.load(.r8, .rsp, k_off);
    try e.load(.rax, .rsp, src_off);
    try e.mul(.r8);
    try e.store(.r9, 0, .rax);
    try e.movRR(.rcx, .rdx);
    try e.load(.rax, .rsp, src_off + 8);
    try e.mul(.r8);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.store(.r9, 8, .rax);
    try e.movRR(.rcx, .rdx);
    try e.load(.rax, .rsp, src_off + 16);
    try e.mul(.r8);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.store(.r9, 16, .rax);
    try e.movRR(.rcx, .rdx);
    try e.load(.rax, .rsp, src_off + 24);
    try e.imulRR(.rax, .r8);
    try e.aluRR(.add, .rax, .rcx);
    try e.store(.r9, 24, .rax);
    try e.load(.r8, .rsp, 80);
    try e.load(.r9, .rsp, 88);
    try e.pop(.rax);
    try e.ret();
}

/// Shared out-of-line 256-bit multiply routine with fast u64 x u64, 1x4, and 4x1
/// paths before full 4x4. On entry (`call rel32`): `rax` = `&dest`,
/// `[rsp + 8]` = `top`, `[rsp + 40]` = `second`, `[rsp + 72..128]` = 7-reg save area.
pub fn emitMul4x4Routine(cg: *Codegen) Error!void {
    const e = &cg.e;
    const save_regs = [_]Reg{ .r8, .r9, .r10, .r11, .rsi, .rdi, .rbx };
    const try_b_narrow = try cg.newLabel();
    const case_1x4 = try cg.newLabel();
    const full_4x4 = try cg.newLabel();
    try e.push(.rax);
    // Check whether a ([rsp+16..48]) fits in u64.
    try e.load(.rax, .rsp, 24);
    try e.aluRM(.@"or", .rax, .rsp, 32);
    try e.aluRM(.@"or", .rax, .rsp, 40);
    try cg.jcc(.ne, try_b_narrow);
    // a fits in u64; check b ([rsp+48..80]).
    try e.load(.rax, .rsp, 56);
    try e.aluRM(.@"or", .rax, .rsp, 64);
    try e.aluRM(.@"or", .rax, .rsp, 72);
    try cg.jcc(.ne, case_1x4);
    // Fast u64 x u64: zero callee-saved register spills.
    try e.load(.rax, .rsp, 16);
    try e.load(.rcx, .rsp, 48);
    try e.mul(.rcx);
    try e.pop(.rcx);
    try e.store(.rcx, 0, .rax);
    try e.store(.rcx, 8, .rdx);
    try e.storeImm32(.rcx, 16, 0);
    try e.storeImm32(.rcx, 24, 0);
    try e.ret();

    cg.bind(case_1x4);
    try emitMul4x1Rsp(e, 48, 16);

    cg.bind(try_b_narrow);
    try e.load(.rax, .rsp, 56);
    try e.aluRM(.@"or", .rax, .rsp, 64);
    try e.aluRM(.@"or", .rax, .rsp, 72);
    try cg.jcc(.ne, full_4x4);
    try emitMul4x1Rsp(e, 16, 48);

    cg.bind(full_4x4);
    for (save_regs, 0..) |r, idx| try e.store(.rsp, @intCast(80 + idx * 8), r);
    const a = [4]Reg{ .r8, .r9, .r10, .r11 };
    const b = [4]Reg{ .rsi, .rdi, .rbx, .rcx };
    for (0..4) |limb| {
        try e.load(a[limb], .rsp, @intCast(16 + limb * 8));
        try e.load(b[limb], .rsp, @intCast(48 + limb * 8));
    }
    try e.imulRR(a[3], b[0]);
    try e.imulRR(b[3], a[0]);
    try e.aluRR(.add, a[3], b[3]);
    try mulLowAdd(e, a[3], a[2], b[1]);
    try mulLowAdd(e, a[3], a[1], b[2]);
    try e.movRR(.rax, a[0]);
    try e.mul(b[0]);
    try e.store(.rsp, 16, .rax);
    try e.movRR(.rcx, .rdx);
    try e.movRR(.rax, a[0]);
    try e.mul(b[2]);
    try e.aluRR(.add, a[3], .rdx);
    try e.movRR(.rbx, .rax);
    try mulAdd(e, a[0], b[1], .rcx, .rbx, a[3]);
    try mulAdd(e, a[1], b[0], .rcx, .rbx, a[3]);
    try e.store(.rsp, 24, .rcx);
    try mulAdd(e, a[1], b[1], .rbx, a[3], null);
    try mulAdd(e, a[2], b[0], .rbx, a[3], null);
    try e.store(.rsp, 32, .rbx);
    try e.store(.rsp, 40, a[3]);
    try e.pop(.rax);
    try copySlotBetween(e, .rax, 0, .rsp, 8);
    for (save_regs, 0..) |r, idx| try e.load(r, .rsp, @intCast(72 + idx * 8));
    try e.ret();
}

/// Branches to `fail` unless `op` fits in a signed 64-bit integer
/// (limbs 1..3 all equal the sign extension of limb 0). Uses only rax, rcx, rdx.
fn checkFitsI64(cg: *Codegen, op: Operand, fail: codegen.Label) Error!void {
    const e = &cg.e;
    try loadLimb(e, .rax, op, 0);
    try e.cqo();
    try e.movRR(.rcx, .rdx);
    try aluLimb(e, .xor, .rcx, op, 1);
    try e.movRR(.rax, .rdx);
    try aluLimb(e, .xor, .rax, op, 2);
    try e.aluRR(.@"or", .rcx, .rax);
    try e.movRR(.rax, .rdx);
    try aluLimb(e, .xor, .rax, op, 3);
    try e.aluRR(.@"or", .rcx, .rax);
    try cg.jcc(.ne, fail);
}

/// Branchless `bit * other` when `bit` is statically proven to be 0 or 1.
/// Emits `mask = -bit` (`0` or all-ones) and ANDs every limb of `other` with `mask`.
fn emitMulByBit(st: *Stack, bit_slot: Slot, other_slot: Slot, both_bits: bool) Error!void {
    const e = st.e;
    try loadLimb(e, .rcx, bit_slot, 0);
    try e.neg(.rcx);
    if (other_slot == .reg64) {
        const dst_r = try st.allocOverAvoiding(other_slot.reg64, null, null);
        if (dst_r != other_slot.reg64) try e.movRR(dst_r, other_slot.reg64);
        try e.aluRR(.@"and", dst_r, .rcx);
        st.releaseSlot(bit_slot);
        st.releaseSlot(other_slot);
        try st.pushSlotOwned(.{ .reg64 = dst_r });
        if (both_bits) st.markTopBit();
        return;
    }
    if (other_slot == .reg256 and canMutatePartialReg256(st, other_slot.reg256, bit_slot)) {
        for (other_slot.reg256) |mr| {
            if (mr) |r| try e.aluRR(.@"and", r, .rcx);
        }
        st.releaseSlot(bit_slot);
        try st.pushSlotOwned(other_slot);
        if (both_bits) st.markTopBit();
        return;
    }
    const keep_len = st.slots.items.len;
    const dest = blk: {
        if (other_slot == .mem and !st.isUsedBelow(keep_len, other_slot.mem)) break :blk other_slot.mem;
        if (bit_slot == .mem and !st.isUsedBelow(keep_len, bit_slot.mem)) break :blk bit_slot.mem;
        break :blk try st.allocDisp(keep_len, st.disp(-1), null, null);
    };
    for (0..4) |limb| {
        try loadLimb(e, .rax, other_slot, limb);
        try e.aluRR(.@"and", .rax, .rcx);
        try e.store(R.sp, limbDisp(dest, limb), .rax);
    }
    st.releaseSlot(bit_slot);
    st.releaseSlot(other_slot);
    try st.pushMemAt(dest);
    if (both_bits) st.markTopBit();
}

fn pickBorrowReg(other: Operand) Reg {
    var used: u16 = 0;
    switch (other) {
        .reg64 => |r| used |= regBit(r),
        .reg256 => |ls| for (ls) |mr| if (mr) |r| {
            used |= regBit(r);
        },
        .constant, .mem => {},
    }
    for ([_]Reg{ .r8, .r9, .r10, .r11, .rsi, .rdi, .rbx }) |r| {
        if ((used & regBit(r)) == 0) return r;
    }
    return .r8;
}

fn emitMulConstU64(cg: *Codegen, k: u64) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const top = try st.popRaw();
    const second = try st.popRaw();
    const other = if (top == .constant) second else top;
    // A DUP of the multiplicand goes to its home so the product stays in registers.
    if (other == .reg256 and !canMutateReg256(st, other.reg256, .{ .constant = 0 })) {
        _ = try st.unshareReg256(other.reg256);
    }
    const keep_len = st.slots.items.len;
    const dest = if (other == .mem and !st.isUsedBelow(keep_len, other.mem))
        other.mem
    else
        try st.allocDisp(keep_len, st.disp(-1), null, null);
    const free_reg = st.tryAllocFreeReg();
    const kreg = free_reg orelse pickBorrowReg(other);
    if (free_reg == null) try e.store(.rsp, 64, kreg);
    try e.movImm(kreg, k);
    if (other == .reg256 and canMutateReg256(st, other.reg256, .{ .reg64 = kreg })) {
        const d = [4]Reg{ other.reg256[0].?, other.reg256[1].?, other.reg256[2].?, other.reg256[3].? };
        try emitMul4x1InPlaceRegs(e, d, kreg);
        if (free_reg) |r| st.releaseReg(r) else try e.load(kreg, .rsp, 64);
        st.releaseSlot(if (top == .constant) top else second);
        return st.pushSlotOwned(other);
    }
    try emitMul4x1Scratch(e, dest, other, kreg);
    if (free_reg) |r| st.releaseReg(r) else try e.load(kreg, .rsp, 64);
    st.releaseSlot(top);
    st.releaseSlot(second);
    return st.pushMemAt(dest);
}

/// Branches to `fail` unless `op` fits in an unsigned 64-bit integer
/// (limbs 1..3 are all zero). Uses only `rax` and sets flags.
fn checkFitsU64(cg: *Codegen, op: Operand, fail: codegen.Label) Error!void {
    const e = &cg.e;
    switch (op) {
        .reg256 => |limbs| {
            var seen: u16 = 0;
            var count: usize = 0;
            var only: Reg = .rax;
            for (limbs[1..4]) |mr| {
                const r = mr orelse continue;
                const bit = regBit(r);
                if ((seen & bit) != 0) continue;
                seen |= bit;
                if (count == 0) {
                    only = r;
                } else if (count == 1) {
                    try e.movRR(.rax, only);
                    try e.aluRR(.@"or", .rax, r);
                } else {
                    try e.aluRR(.@"or", .rax, r);
                }
                count += 1;
            }
            if (count == 0) return;
            if (count == 1) try e.testRR(only, only);
            try cg.jcc(.ne, fail);
        },
        else => {
            try loadLimb(e, .rax, op, 1);
            try aluLimb(e, .@"or", .rax, op, 2);
            try aluLimb(e, .@"or", .rax, op, 3);
            try cg.jcc(.ne, fail);
        },
    }
}

/// Multiplies 256-bit `src` by 64-bit `k_op[0]` into four freshly allocated
/// distinct registers `dst` (disjoint from `src` and `k_op`). Uses `dst[3]`
/// to hold `k` until the final limb write, requiring zero stack spills.
fn emitMul4x1ToRegs(e: *Emitter, dst: [4]Reg, src: Operand, k_op: Operand) Error!void {
    try loadLimb(e, dst[3], k_op, 0);
    try loadLimb(e, .rax, src, 0);
    try e.mul(dst[3]);
    try e.movRR(dst[0], .rax);
    try e.movRR(.rcx, .rdx);
    try loadLimb(e, .rax, src, 1);
    try e.mul(dst[3]);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.movRR(dst[1], .rax);
    try e.movRR(.rcx, .rdx);
    try loadLimb(e, .rax, src, 2);
    try e.mul(dst[3]);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRI(.adc, .rdx, 0);
    try e.movRR(dst[2], .rax);
    try e.movRR(.rcx, .rdx);
    try loadLimb(e, .rax, src, 3);
    try e.imulRR(.rax, dst[3]);
    try e.aluRR(.add, .rax, .rcx);
    try e.movRR(dst[3], .rax);
}

fn emitMul4x1Target(e: *Emitter, dest_regs: ?[4]Reg, dest: i32, wide: Operand, k_op: Operand) Error!void {
    if (dest_regs) |regs| {
        var aliases_wide = false;
        if (wide == .reg256) {
            for (wide.reg256) |mr| {
                const wr = mr orelse continue;
                for (regs) |dr| {
                    if (wr == dr) aliases_wide = true;
                }
            }
        }
        if (!aliases_wide) return emitMul4x1ToRegs(e, regs, wide, k_op);
        // `regs` reuses `wide.reg256`'s live limb registers in place; zero any statically
        // null upper limbs so `emitMul4x1InPlaceRegs` sees the full 4-limb value.
        for (wide.reg256, 0..) |mr, idx| {
            if (mr == null) try e.aluRR(.xor, regs[idx], regs[idx]);
        }
        if (k_op == .reg64) return emitMul4x1InPlaceRegs(e, regs, k_op.reg64);
        if (k_op == .reg256 and k_op.reg256[0] != null) return emitMul4x1InPlaceRegs(e, regs, k_op.reg256[0].?);
        const kreg = pickBorrowReg(.{ .reg256 = .{ regs[0], regs[1], regs[2], regs[3] } });
        try e.store(.rsp, 64, kreg);
        try loadLimb(e, kreg, k_op, 0);
        try emitMul4x1InPlaceRegs(e, regs, kreg);
        try e.load(kreg, .rsp, 64);
        return;
    }
    if (k_op == .reg256 and k_op.reg256[0] != null) {
        return emitMul4x1Scratch(e, dest, wide, k_op.reg256[0].?);
    }
    const kreg = pickBorrowReg(wide);
    try e.store(.rsp, 64, kreg);
    try loadLimb(e, kreg, k_op, 0);
    try emitMul4x1Scratch(e, dest, wide, kreg);
    try e.load(kreg, .rsp, 64);
}

/// Allocates 4 destination registers by reusing uniquely-owned limbs of `src`
/// (disjoint from `other`) plus free registers for any statically-null limbs.
fn tryReuseReg256Dest(st: *Stack, src: Operand, other: Operand) ?[4]Reg {
    if (src != .reg256) return null;
    const limbs = src.reg256;
    var other_mask: u16 = 0;
    switch (other) {
        .reg64 => |r| other_mask |= regBit(r),
        .reg256 => |ls| for (ls) |mr| if (mr) |r| {
            other_mask |= regBit(r);
        },
        .constant, .mem => {},
    }
    var seen_mask: u16 = 0;
    var missing: usize = 0;
    for (limbs) |mr| {
        const r = mr orelse {
            missing += 1;
            continue;
        };
        const bit = regBit(r);
        if ((other_mask & bit) != 0) return null;
        if ((seen_mask & bit) != 0) return null;
        if (st.refs[@backingInt(r)] != 1) return null;
        seen_mask |= bit;
    }
    if (missing > @popCount(st.free_mask)) return null;
    var out: [4]Reg = undefined;
    for (limbs, 0..) |mr, i| {
        if (mr) |r| {
            st.retainReg(r);
            out[i] = r;
        } else {
            out[i] = st.tryAllocFreeReg().?;
        }
    }
    return out;
}

fn emitMulWideFast(cg: *Codegen) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const top = try st.popRaw();
    const second = try st.popRaw();
    const dest_regs: ?[4]Reg = if (@popCount(st.free_mask) >= 4) blk: {
        var rs: [4]Reg = undefined;
        for (&rs) |*r| r.* = st.tryAllocFreeReg().?;
        break :blk rs;
    } else tryReuseReg256Dest(st, second, top) orelse tryReuseReg256Dest(st, top, second);
    const use_regs = dest_regs != null;
    const keep_len = st.slots.items.len;
    const dest: i32 = if (use_regs) 0 else blk: {
        if (second == .mem and !st.isUsedBelow(keep_len, second.mem)) break :blk second.mem;
        if (top == .mem and !st.isUsedBelow(keep_len, top.mem)) break :blk top.mem;
        break :blk try st.allocDisp(keep_len, st.disp(-1), null, null);
    };
    const slow = try cg.newLabel();
    const top_u64 = try cg.newLabel();
    const done = try cg.newLabel();
    // Hot unsigned u64 x u64 -> u128 fast path falls straight through (also covers
    // positive i64 x i64 with 3x fewer guard instructions); 1x4, 4x1, signed
    // i64 x i64, and full 4x4 run out-of-line without bloating hot loop bodies.
    try checkFitsU64(cg, top, slow);
    try checkFitsU64(cg, second, top_u64);
    try loadLimb(e, .rax, top, 0);
    try loadLimb(e, .rcx, second, 0);
    try e.mul(.rcx);
    if (dest_regs) |regs| {
        try e.movRR(regs[0], .rax);
        try e.movRR(regs[1], .rdx);
        try e.aluRR(.xor, regs[2], regs[2]);
        try e.aluRR(.xor, regs[3], regs[3]);
    } else {
        try e.store(R.sp, dest, .rax);
        try e.store(R.sp, limbDisp(dest, 1), .rdx);
        try e.storeImm32(R.sp, limbDisp(dest, 2), 0);
        try e.storeImm32(R.sp, limbDisp(dest, 3), 0);
    }
    cg.bind(done);
    try cg.addMulSlowStub(.{
        .entry = slow,
        .top_u64 = top_u64,
        .done = done,
        .top = top,
        .second = second,
        .dest = dest,
        .dest_regs = dest_regs,
    });
    st.releaseSlot(top);
    st.releaseSlot(second);
    if (dest_regs) |regs| {
        return st.pushSlotOwned(.{ .reg256 = .{ regs[0], regs[1], regs[2], regs[3] } });
    }
    return st.pushMemAt(dest);
}

/// Out-of-line slow stub for wide `MUL`: handles direct 1x4 and 4x1 without
/// spilling to `routine_mul4x4`, signed `i64 x i64 -> i128` sign-extended
/// (for negative fixed-point workloads), and finally `routine_mul4x4`.
pub fn emitMulSlowStub(cg: *Codegen, stub: codegen.MulSlowStub) Error!void {
    const e = &cg.e;
    const try_u128 = try cg.newLabel();
    const try_signed = try cg.newLabel();
    const call_4x4 = try cg.newLabel();

    // `top` fits in u64, `second` is wide -> direct 4x1 without mul4x4 spill/call.
    cg.bind(stub.top_u64);
    try emitMul4x1Target(e, stub.dest_regs, stub.dest, stub.second, stub.top);
    try cg.jmp(stub.done);

    // `top` is wide; check whether `second` fits in u64 for direct 4x1.
    cg.bind(stub.entry);
    try checkFitsU64(cg, stub.second, try_u128);
    try emitMul4x1Target(e, stub.dest_regs, stub.dest, stub.top, stub.second);
    try cg.jmp(stub.done);

    // Neither operand fits in u64; fast inline 128x128 -> 256 (4 muls, zero call)
    // covers DeFi Q96/WAD/RAY fixed-point multiplies without spilling to routine_mul4x4.
    cg.bind(try_u128);
    try loadLimb(e, .rax, stub.top, 2);
    try aluLimb(e, .@"or", .rax, stub.top, 3);
    try aluLimb(e, .@"or", .rax, stub.second, 2);
    try aluLimb(e, .@"or", .rax, stub.second, 3);
    try e.testRR(.rax, .rax);
    try cg.jcc(.ne, try_signed);
    try loadLimb(e, .rax, stub.top, 0);
    try e.store(.rsp, 0, .rax);
    try loadLimb(e, .rax, stub.top, 1);
    try e.store(.rsp, 8, .rax);
    try loadLimb(e, .rax, stub.second, 0);
    try e.store(.rsp, 16, .rax);
    try loadLimb(e, .rax, stub.second, 1);
    try e.store(.rsp, 24, .rax);
    const save_regs = [_]Reg{ .r8, .r9, .r10, .r11 };
    for (save_regs, 0..) |r, idx| try e.store(.rsp, @intCast(64 + idx * 8), r);
    try e.load(.r8, .rsp, 0); // a0
    try e.load(.r9, .rsp, 8); // a1
    try e.load(.r10, .rsp, 16); // b0
    try e.load(.rcx, .rsp, 24); // b1
    // p0 = (a0 * b0).lo, c1 = (a0 * b0).hi
    try e.movRR(.rax, .r8);
    try e.mul(.r10);
    if (stub.dest_regs != null) {
        try e.store(.rsp, 0, .rax);
    } else {
        try e.store(R.sp, stub.dest, .rax);
    }
    try e.movRR(.r11, .rdx);
    // m = a1 * b0 + c1 -> r10 = m.lo, r11 = m.hi (b0 dead)
    try e.movRR(.rax, .r9);
    try e.mul(.r10);
    try e.aluRR(.add, .rax, .r11);
    try e.aluRI(.adc, .rdx, 0);
    try e.movRR(.r10, .rax);
    try e.movRR(.r11, .rdx);
    // m + a0 * b1 -> p1 = r10, s2 = r11, k2 = r8 (a0 dead)
    try e.movRR(.rax, .r8);
    try e.mul(.rcx);
    try e.aluRR(.xor, .r8, .r8);
    try e.aluRR(.add, .r10, .rax);
    try e.aluRR(.adc, .r11, .rdx);
    try e.aluRI(.adc, .r8, 0);
    if (stub.dest_regs != null) {
        try e.store(.rsp, 8, .r10);
    } else {
        try e.store(R.sp, limbDisp(stub.dest, 1), .r10);
    }
    // (p3:p2) = a1 * b1 + s2 + k2*2^64
    try e.movRR(.rax, .r9);
    try e.mul(.rcx);
    try e.aluRR(.add, .rax, .r11);
    try e.aluRR(.adc, .rdx, .r8);
    if (stub.dest_regs != null) {
        try e.store(.rsp, 16, .rax);
        try e.store(.rsp, 24, .rdx);
    } else {
        try e.store(R.sp, limbDisp(stub.dest, 2), .rax);
        try e.store(R.sp, limbDisp(stub.dest, 3), .rdx);
    }
    for (save_regs, 0..) |r, idx| try e.load(r, .rsp, @intCast(64 + idx * 8));
    if (stub.dest_regs) |regs| {
        for (regs, 0..) |r, limb| try e.load(r, .rsp, @intCast(limb * 8));
    }
    try cg.jmp(stub.done);

    // Neither operand fits in u128; try signed i64 x i64 -> 128-bit sign-extended.
    cg.bind(try_signed);
    try checkFitsI64(cg, stub.top, call_4x4);
    try checkFitsI64(cg, stub.second, call_4x4);
    try loadLimb(e, .rax, stub.top, 0);
    try loadLimb(e, .rcx, stub.second, 0);
    try e.imul1(.rcx);
    if (stub.dest_regs) |regs| {
        try e.movRR(regs[0], .rax);
        try e.movRR(regs[1], .rdx);
        try e.movRR(regs[2], .rdx);
        try e.sarImm(regs[2], 63);
        try e.movRR(regs[3], regs[2]);
    } else {
        try e.store(R.sp, stub.dest, .rax);
        try e.store(R.sp, limbDisp(stub.dest, 1), .rdx);
        try e.sarImm(.rdx, 63);
        try e.store(R.sp, limbDisp(stub.dest, 2), .rdx);
        try e.store(R.sp, limbDisp(stub.dest, 3), .rdx);
    }
    try cg.jmp(stub.done);

    // Full 256 x 256 fallback.
    cg.bind(call_4x4);
    try Stack.storeSlotTo(e, .rsp, 0, stub.top);
    try Stack.storeSlotTo(e, .rsp, 32, stub.second);
    if (stub.dest_regs) |regs| {
        try e.movRR(.rax, .rsp);
        try cg.callRoutine(.mul4x4);
        for (regs, 0..) |r, limb| try e.load(r, .rsp, @intCast(8 * limb));
    } else {
        try e.lea(.rax, R.sp, stub.dest);
        try cg.callRoutine(.mul4x4);
    }
    try cg.jmp(stub.done);
}

fn emitMulAddShl64(st: *Stack) Error!void {
    const e = st.e;
    const top = try st.popRaw();
    const second = try st.popRaw();
    const other = if (top == .constant) second else top;
    const const_slot = if (top == .constant) top else second;
    const dest_regs: ?[4]Reg = if (@popCount(st.free_mask) >= 4) blk: {
        var rs: [4]Reg = undefined;
        for (&rs) |*r| r.* = st.tryAllocFreeReg().?;
        break :blk rs;
    } else null;
    const keep_len = st.slots.items.len;
    const dest: i32 = if (dest_regs != null) 0 else if (other == .mem and !st.isUsedBelow(keep_len, other.mem))
        other.mem
    else
        try st.allocDisp(keep_len, st.disp(-1), null, null);
    try loadLimb(e, .rax, other, 0);
    try loadLimb(e, .rcx, other, 1);
    try loadLimb(e, .rdx, other, 2);
    if (dest_regs) |regs| {
        try e.movRR(regs[0], .rax);
    } else {
        st.invalidateEntryConst(dest);
        try e.store(R.sp, dest, .rax);
    }
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRR(.adc, .rcx, .rdx);
    switch (other) {
        .mem => |base| try e.aluRM(.adc, .rdx, R.sp, limbDisp(base, 3)),
        .reg256 => |ls| if (ls[3]) |r| try e.aluRR(.adc, .rdx, r) else try e.aluRI(.adc, .rdx, 0),
        .reg64, .constant => try e.aluRI(.adc, .rdx, 0),
    }
    if (dest_regs) |regs| {
        try e.movRR(regs[1], .rax);
        try e.movRR(regs[2], .rcx);
        try e.movRR(regs[3], .rdx);
    } else {
        try e.store(R.sp, limbDisp(dest, 1), .rax);
        try e.store(R.sp, limbDisp(dest, 2), .rcx);
        try e.store(R.sp, limbDisp(dest, 3), .rdx);
    }
    st.releaseSlot(const_slot);
    st.releaseSlot(other);
    if (dest_regs) |regs| {
        return st.pushSlotOwned(.{ .reg256 = .{ regs[0], regs[1], regs[2], regs[3] } });
    }
    return st.pushMemAt(dest);
}

pub fn mul(cg: *Codegen) Error!void {
    const st = &cg.st;
    if (try foldTop(st, 0x02)) return;
    const e = st.e;

    const top_bit = st.peekIsBit(0);
    const sec_bit = st.peekIsBit(1);
    const top_peek = try st.operand(0);
    const sec_peek = try st.operand(1);
    if ((top_bit or sec_bit) and top_peek != .constant and sec_peek != .constant) {
        const top = try st.popRaw();
        const second = try st.popRaw();
        return emitMulByBit(
            st,
            if (top_bit) top else second,
            if (top_bit) second else top,
            top_bit and sec_bit,
        );
    }
    if (top_peek == .constant or sec_peek == .constant) {
        const val = if (top_peek == .constant) top_peek.constant else sec_peek.constant;
        if (val == 0) {
            try st.drop(2);
            return st.pushConst(0);
        }
        if (val == 1) {
            const other_bit = if (top_peek == .constant) sec_bit else top_bit;
            const top = try st.popRaw();
            const second = try st.popRaw();
            if (top == .constant) {
                st.releaseSlot(top);
                try st.pushSlotOwned(second);
            } else {
                st.releaseSlot(second);
                try st.pushSlotOwned(top);
            }
            if (other_bit) st.markTopBit();
            return;
        }
        if ((val & (val - 1)) == 0) {
            const shift: u8 = @intCast(@ctz(val));
            const top = try st.popRaw();
            const second = try st.popRaw();
            const other = if (top == .constant) second else top;
            st.releaseSlot(if (top == .constant) top else second);
            try st.pushSlotOwned(other);
            try st.pushConst(shift);
            return shiftOp(cg, .{ .pc = 0, .op = 0x1B, .kind = .binary_helper });
        }
        if (val == ((@as(u256, 1) << 64) + 1)) {
            return emitMulAddShl64(st);
        }
    }
    if (top_peek.isNarrow() and sec_peek.isNarrow()) {
        const top = try st.popRaw();
        const second = try st.popRaw();
        try loadLimb(e, .rax, top, 0);
        try loadLimb(e, .rcx, second, 0);
        try e.mul(.rcx);
        if (@popCount(st.free_mask) >= 2) {
            const r0 = st.tryAllocFreeReg().?;
            const r1 = st.tryAllocFreeReg().?;
            try e.movRR(r0, .rax);
            try e.movRR(r1, .rdx);
            st.releaseSlot(top);
            st.releaseSlot(second);
            return st.pushSlotOwned(.{ .reg256 = .{ r0, r1, null, null } });
        }
        const keep_len = st.slots.items.len;
        const dest = try st.allocDisp(keep_len, st.disp(-1), null, null);
        try e.store(R.sp, dest, .rax);
        try e.store(R.sp, limbDisp(dest, 1), .rdx);
        try e.storeImm32(R.sp, limbDisp(dest, 2), 0);
        try e.storeImm32(R.sp, limbDisp(dest, 3), 0);
        st.releaseSlot(top);
        st.releaseSlot(second);
        return st.pushMemAt(dest);
    }

    if (top_peek == .constant or sec_peek == .constant) {
        const val = if (top_peek == .constant) top_peek.constant else sec_peek.constant;
        if (std.math.cast(u64, val)) |k| return emitMulConstU64(cg, k);
    }

    // Fast path 2b: .reg64 x (.mem | .reg256) via inline 4x1 multiply (no mul4x4 call).
    if ((top_peek == .reg64 and (sec_peek == .mem or sec_peek == .reg256)) or
        (sec_peek == .reg64 and (top_peek == .mem or top_peek == .reg256)))
    {
        const top = try st.popRaw();
        const second = try st.popRaw();
        const k_slot = if (top == .reg64) top else second;
        const wide_slot = if (top == .reg64) second else top;
        const kreg = k_slot.reg64;
        if (wide_slot == .reg256 and canMutateReg256(st, wide_slot.reg256, k_slot)) {
            const d = [4]Reg{ wide_slot.reg256[0].?, wide_slot.reg256[1].?, wide_slot.reg256[2].?, wide_slot.reg256[3].? };
            try emitMul4x1InPlaceRegs(e, d, kreg);
            st.releaseSlot(k_slot);
            return st.pushSlotOwned(wide_slot);
        }
        const keep_len = st.slots.items.len;
        const dest = if (wide_slot == .mem and !st.isUsedBelow(keep_len, wide_slot.mem))
            wide_slot.mem
        else
            try st.allocDisp(keep_len, st.disp(-1), null, null);
        try emitMul4x1Scratch(e, dest, wide_slot, kreg);
        st.releaseSlot(top);
        st.releaseSlot(second);
        return st.pushMemAt(dest);
    }

    if ((top_peek == .reg256 or top_peek == .mem) and (sec_peek == .reg256 or sec_peek == .mem)) {
        return emitMulWideFast(cg);
    }

    const top = try st.popRaw();
    const second = try st.popRaw();
    const keep_len = st.slots.items.len;
    const dest = blk: {
        if (second == .mem and !st.isUsedBelow(keep_len, second.mem)) break :blk second.mem;
        if (top == .mem and !st.isUsedBelow(keep_len, top.mem)) break :blk top.mem;
        break :blk try st.allocDisp(keep_len, st.disp(-1), null, null);
    };
    try Stack.storeSlotTo(e, .rsp, 0, top);
    try Stack.storeSlotTo(e, .rsp, 32, second);
    try e.lea(.rax, R.sp, dest);
    try cg.callRoutine(.mul4x4);
    st.releaseSlot(top);
    st.releaseSlot(second);
    try st.pushMemAt(dest);
}

fn emitTestZero(e: *Emitter, item: Slot) Error!void {
    switch (item) {
        .reg64 => |r| try e.testRR(r, r),
        .reg256 => |limbs| {
            var first = true;
            for (limbs) |mr| {
                if (mr) |r| {
                    if (first) {
                        try e.movRR(.rax, r);
                        first = false;
                    } else {
                        try e.aluRR(.@"or", .rax, r);
                    }
                }
            }
            if (first) {
                try e.aluRR(.xor, .rax, .rax);
            } else {
                try e.testRR(.rax, .rax);
            }
        },
        .mem => {
            try loadLimb(e, .rax, item, 0);
            for (1..4) |limb| try aluLimb(e, .@"or", .rax, item, limb);
        },
        .constant => |v| {
            if (v == 0) {
                try e.aluRR(.xor, .rax, .rax);
            } else {
                try e.movImm(.rax, 1);
                try e.testRR(.rax, .rax);
            }
        },
    }
}

pub fn compare(st: *Stack, op: u8) Error!?Cond {
    const e = st.e;
    if (op == 0x15) {
        if (try st.known(0)) |value| {
            try st.drop(1);
            try st.pushConst(@intFromBool(value == 0));
            return null;
        }
        const item = try st.operand(0);
        switch (item) {
            .reg64 => |r| try e.testRR(r, r),
            .reg256 => |limbs| {
                var first = true;
                for (limbs) |mr| {
                    if (mr) |r| {
                        if (first) {
                            try e.movRR(.rax, r);
                            first = false;
                        } else {
                            try e.aluRR(.@"or", .rax, r);
                        }
                    }
                }
                if (first) {
                    try st.drop(1);
                    try st.pushConst(1);
                    return null;
                }
                try e.testRR(.rax, .rax);
            },
            .mem => {
                try loadLimb(e, .rax, item, 0);
                for (1..4) |limb| try aluLimb(e, .@"or", .rax, item, limb);
            },
            .constant => |v| {
                try st.drop(1);
                try st.pushConst(if (v == 0) 1 else 0);
                return null;
            },
        }
        try st.drop(1);
        return .e;
    }
    if (try foldTop(st, op)) return null;
    const top = try st.operand(0);
    const second = try st.operand(1);

    if (top.isNarrow() and second.isNarrow()) {
        if (op == 0x14) {
            if (top == .reg64) {
                try aluLimb(e, .cmp, top.reg64, second, 0);
            } else if (second == .reg64) {
                try aluLimb(e, .cmp, second.reg64, top, 0);
            } else {
                try loadLimb(e, .rax, top, 0);
                try aluLimb(e, .cmp, .rax, second, 0);
            }
            try st.drop(2);
            return .e;
        }
        const swapped = op == 0x11 or op == 0x13;
        const x = if (swapped) second else top;
        const y = if (swapped) top else second;
        if (x == .reg64) {
            try aluLimb(e, .cmp, x.reg64, y, 0);
            try st.drop(2);
            return .b;
        }
        if (y == .reg64) {
            try aluLimb(e, .cmp, y.reg64, x, 0);
            try st.drop(2);
            return .a;
        }
        try loadLimb(e, .rax, x, 0);
        try aluLimb(e, .cmp, .rax, y, 0);
        try st.drop(2);
        return .b;
    }

    // Unsigned compare with 0: LT(x, 0) / GT(0, x) -> 0; GT(x, 0) / LT(0, x) -> x != 0.
    if (op == 0x10 or op == 0x11) {
        const swapped = op == 0x11;
        const x = if (swapped) second else top;
        const y = if (swapped) top else second;
        if (y == .constant and y.constant == 0) {
            try st.drop(2);
            try st.pushConst(0);
            return null;
        }
        if (x == .constant and x.constant == 0) {
            try emitTestZero(e, y);
            try st.drop(2);
            return .ne;
        }
    }

    // Signed compare against 0 or -1: single sign-bit test on limb 3.
    if (op == 0x12 or op == 0x13) {
        const swapped = op == 0x13;
        const x = if (swapped) second else top;
        const y = if (swapped) top else second;
        if (y == .constant and y.constant == 0) {
            try loadLimb(e, .rax, x, 3);
            try e.testRR(.rax, .rax);
            try st.drop(2);
            return .s;
        }
        if (x == .constant and x.constant == std.math.maxInt(u256)) {
            try loadLimb(e, .rax, y, 3);
            try e.testRR(.rax, .rax);
            try st.drop(2);
            return .ns;
        }
    }

    if (op == 0x14) {
        if ((top == .constant and top.constant == 0) or (second == .constant and second.constant == 0)) {
            const other = if (top == .constant and top.constant == 0) second else top;
            try emitTestZero(e, other);
            try st.drop(2);
            return .e;
        }
        try loadLimb(e, .rax, top, 0);
        try aluLimb(e, .xor, .rax, second, 0);
        for (1..4) |limb| {
            const top_zero = (top == .constant and limbOf(top.constant, limb) == 0) or
                (top == .reg64) or (top == .reg256 and top.reg256[limb] == null);
            const sec_zero = (second == .constant and limbOf(second.constant, limb) == 0) or
                (second == .reg64) or (second == .reg256 and second.reg256[limb] == null);
            if (top_zero and sec_zero) continue;
            if (top_zero) {
                try aluLimb(e, .@"or", .rax, second, limb);
            } else if (sec_zero) {
                try aluLimb(e, .@"or", .rax, top, limb);
            } else {
                try loadLimb(e, .rcx, top, limb);
                try aluLimb(e, .xor, .rcx, second, limb);
                try e.aluRR(.@"or", .rax, .rcx);
            }
        }
        try st.drop(2);
        return .e;
    }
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

pub fn copySlotBetween(e: *Emitter, dst_reg: Reg, dst_at: i32, src_reg: Reg, src_at: i32) Error!void {
    try e.movdquLoad(0, src_reg, src_at);
    try e.movdquLoad(1, src_reg, src_at + 16);
    try e.movdquStore(dst_reg, dst_at, 0);
    try e.movdquStore(dst_reg, dst_at + 16, 1);
}

pub fn pushReg(st: *Stack, reg: Reg) Error!void {
    const r = try st.allocReg();
    if (r != reg) try st.e.movRR(r, reg);
    try st.pushSlotOwned(.{ .reg64 = r });
}

pub fn pushBool(st: *Stack, cond: Cond) Error!void {
    const r = try st.allocReg();
    try st.e.setcc(cond, .rax);
    try st.e.movzxByte(r, .rax);
    try st.pushSlotOwned(.{ .reg64 = r });
    st.markTopBit();
}

pub fn not(st: *Stack) Error!void {
    if (try st.known(0)) |value| {
        try st.drop(1);
        return st.pushConst(~value);
    }
    st.setBitAt(st.slots.items.len - 1, false);
    const top = try st.operand(0);
    if (top == .reg256 and canMutateReg256(st, top.reg256, .{ .constant = 0 })) {
        for (top.reg256) |mr| try st.e.not(mr.?);
        return;
    }
    const src = try st.materializeToMem(0);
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

fn copySlot(e: *Emitter, to: i32, from: i32) Error!void {
    try e.movdquLoad(0, R.sp, from);
    try e.movdquLoad(1, R.sp, from + 16);
    try e.movdquStore(R.sp, to, 0);
    try e.movdquStore(R.sp, to + 16, 1);
}

pub fn dup(st: *Stack, n: usize) Error!void {
    if (n == 0) return error.UnsupportedOpcode;
    const is_bit = st.peekIsBit(n - 1);
    const item = (try st.slot(n - 1)).*;
    st.retainSlot(item);
    try st.slots.append(st.allocator, item);
    st.setBitAt(st.slots.items.len - 1, is_bit);
}

pub fn swap(st: *Stack, n: usize) Error!void {
    const top = try st.slot(0);
    const other = try st.slot(n);
    std.mem.swap(Slot, top, other);
    const top_idx = st.slots.items.len - 1;
    const other_idx = top_idx - n;
    const top_bit = st.isBitAt(top_idx);
    const other_bit = st.isBitAt(other_idx);
    st.setBitAt(top_idx, other_bit);
    st.setBitAt(other_idx, top_bit);
}

pub fn pureHelper(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const shape = instr.shape();
    const count: usize = shape.pops;
    if (count == 2 and try foldTop(st, instr.op)) return;
    try st.spillAllRegs();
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
    try e.load(.rax, R.ctx, ctxOffset("helpers"));
    try e.callMem(.rax, shape.helper);
    try st.drop(count);
    try st.pushMemAt(out_d);
}

fn powerOfTwo(value: u256) ?u8 {
    if (value == 0 or value & (value - 1) != 0) return null;
    return @intCast(@ctz(value));
}

/// Core Granlund-Montgomery unsigned 64-bit `rcx / d` or `rcx % d` (`d >= 3`,
/// non-power-of-two). Leaves the result in `.rax`. Clobbers `.rax`, `.rdx`, `.rcx`.
fn emitDivModConst64Core(e: *Emitter, d: u64, modulo: bool) Error!void {
    const l: u7 = @intCast(64 - @clz(d - 1));
    const s_simple: u8 = @as(u8, 64) + @as(u8, l) - 1;
    const pow_s: u128 = @as(u128, 1) << @intCast(s_simple);
    const rem_s: u128 = pow_s % d;
    const err_s: u128 = @as(u128, d) - rem_s;
    const m_simple: u128 = (pow_s + err_s) / d;
    const max_n: u128 = std.math.maxInt(u64);
    const fits_simple = m_simple <= max_n and err_s * max_n < pow_s;
    const shift: u6 = @intCast(l - 1);
    if (fits_simple) {
        try e.movImm(.rax, @intCast(m_simple));
        try e.mul(.rcx);
        if (shift != 0) try e.shrImm(.rdx, shift);
    } else {
        const hi_val: u128 = @as(u128, 1) << @intCast(l);
        const q_hi = hi_val / d;
        const r_hi = hi_val % d;
        const q_lo = (r_hi << 64) / d;
        const m_prime: u64 = @truncate(((q_hi << 64) + q_lo + 1) -% (@as(u128, 1) << 64));
        try e.movImm(.rax, m_prime);
        try e.mul(.rcx);
        try e.movRR(.rax, .rcx);
        try e.aluRR(.sub, .rax, .rdx);
        try e.shrImm(.rax, 1);
        try e.aluRR(.add, .rdx, .rax);
        if (shift != 0) try e.shrImm(.rdx, shift);
    }
    if (modulo) {
        try e.movImm(.rax, d);
        try e.imulRR(.rax, .rdx);
        try e.aluRR(.sub, .rcx, .rax);
        try e.movRR(.rax, .rcx);
    } else {
        try e.movRR(.rax, .rdx);
    }
}

/// Unsigned 64-bit `dividend / d` or `dividend % d` for non-power-of-two `d >= 3`
/// using Granlund-Montgomery reciprocal multiplication; keeps result in `.reg64`.
fn divModConst64(cg: *Codegen, dividend: Operand, d: u64, modulo: bool) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const cand: ?Reg = switch (dividend) {
        .reg64 => |r| r,
        .reg256 => |ls| ls[0],
        else => null,
    };
    const out = try st.allocOverAvoiding(cand, if (dividend == .mem) dividend.mem else null, null);
    try loadLimb(e, .rcx, dividend, 0);
    try emitDivModConst64Core(e, d, modulo);
    try e.movRR(out, .rax);
    st.releaseSlot(dividend);
    try st.pushSlotOwned(.{ .reg64 = out });
}

fn regMaskOf(op: Operand) u16 {
    var mask: u16 = 0;
    switch (op) {
        .reg64 => |r| mask |= regBit(r),
        .reg256 => |ls| for (ls) |mr| if (mr) |r| {
            mask |= regBit(r);
        },
        .constant, .mem => {},
    }
    return mask;
}

/// Registers of the inline 256-by-64 division: the normalized divisor, its
/// reciprocal, the running remainder and a quotient limb on its way to memory.
/// `saved` lists the live registers borrowed for them, which the wide path
/// keeps at `[rsp + 64 + 8 * index]`.
const DivWork = struct {
    d: Reg,
    inv: Reg,
    rem: Reg,
    q: Reg,
    saved: [4]?Reg = @splat(null),

    /// Picks `count` registers outside `busy`: free ones first, then live
    /// ones, which `save` and `restore` preserve.
    fn pick(st: *const Stack, busy: u16, count: usize) Error!DivWork {
        var regs: [4]Reg = @splat(.rax);
        var saved: [4]?Reg = @splat(null);
        var taken = busy;
        for (0..count) |idx| {
            const free = st.free_mask & ~taken;
            const pool = if (free != 0) free else st.alloc_mask & ~taken;
            if (pool == 0) return error.UnsupportedOpcode;
            const r: Reg = @fromBackingInt(@intCast(@ctz(pool)));
            if (free == 0) saved[idx] = r;
            regs[idx] = r;
            taken |= regBit(r);
        }
        return .{ .d = regs[0], .inv = regs[1], .rem = regs[2], .q = regs[3], .saved = saved };
    }

    fn save(self: DivWork, e: *Emitter) Error!void {
        for (self.saved, 0..) |mr, idx| {
            if (mr) |r| try e.store(.rsp, @intCast(64 + idx * 8), r);
        }
    }

    fn restore(self: DivWork, e: *Emitter) Error!void {
        for (self.saved, 0..) |mr, idx| {
            if (mr) |r| try e.load(r, .rsp, @intCast(64 + idx * 8));
        }
    }
};

/// Loads the divisor `constant << s`, its reciprocal and the initial
/// remainder (the bits of limb `highest` that normalization shifts out).
fn emitPreinvSetup(e: *Emitter, work: DivWork, dividend: Operand, constant: u64, highest: usize) Error!void {
    const s: u6 = @intCast(@clz(constant));
    const d: u64 = constant << s;
    const d_inv: u64 = @intCast(((@as(u128, ~d) << 64) | std.math.maxInt(u64)) / d);
    try e.movImm(work.d, d);
    try e.movImm(work.inv, d_inv);
    if (s == 0) return e.movImm(work.rem, 0);
    try loadLimb(e, work.rem, dividend, highest);
    try e.shrImm(work.rem, @intCast(64 - @as(u7, s)));
}

/// Loads limb `step` of `dividend << s` into `rcx`. Clobbers `rax`.
fn emitPreinvLimb(e: *Emitter, dividend: Operand, s: u6, step: usize) Error!void {
    try loadLimb(e, .rcx, dividend, step);
    if (s == 0) return;
    if (step == 0) return e.shlImm(.rcx, s);
    try loadLimb(e, .rax, dividend, step - 1);
    try e.shldImm(.rcx, .rax, s);
}

/// One branchless Möller-Granlund 2-by-1 step on x86-64 with the limb in
/// `rcx`: updates `work.rem` and leaves the quotient limb in `quot` when one
/// is given. Clobbers `rax`, `rcx`, `rdx`.
fn emitPreinvStepX86(e: *Emitter, work: DivWork, quot: ?Reg) Error!void {
    try e.movRR(.rax, work.rem);
    try e.mul(work.inv);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRR(.adc, .rdx, work.rem);
    try e.aluRI(.add, .rdx, 1);
    if (quot) |q| try e.movRR(q, .rdx);
    try e.imulRR(.rdx, work.d);
    try e.aluRR(.sub, .rcx, .rdx);
    // If r > q0: r += d; q1 -= 1.
    try e.movRR(.rdx, .rcx);
    try e.aluRR(.add, .rdx, work.d);
    try e.aluRR(.cmp, .rcx, .rax);
    try e.cmov(.a, .rcx, .rdx);
    if (quot) |q| {
        try e.lea(.rdx, q, -1);
        try e.cmov(.a, q, .rdx);
    }
    // If r >= d: r -= d; q1 += 1.
    try e.movRR(.rdx, .rcx);
    try e.aluRR(.sub, .rdx, work.d);
    try e.cmov(.ae, .rcx, .rdx);
    if (quot) |q| {
        try e.lea(.rdx, q, 1);
        try e.cmov(.ae, q, .rdx);
    }
    try e.movRR(work.rem, .rcx);
}

/// Branches to `wide` unless limbs `1..highest` of `dividend` are all zero.
fn emitDivWideCheck(cg: *Codegen, dividend: Operand, highest: usize, wide: codegen.Label) Error!void {
    const e = &cg.e;
    try loadLimb(e, .rax, dividend, 1);
    for (2..highest + 1) |limb| try aluLimb(e, .@"or", .rax, dividend, limb);
    try e.testRR(.rax, .rax);
    try cg.jcc(.ne, wide);
}

/// Where the quotient of `divConstU64` goes: registers (limbs above the
/// dividend's highest are null, known zero) or `[R.sp + mem]`.
const QuotDest = union(enum) {
    regs: RegLimbs,
    mem: i32,
    /// The registers are the dividend's own: the quotient replaces it.
    in_place: RegLimbs,

    fn limbs(self: QuotDest) ?RegLimbs {
        return switch (self) {
            .regs, .in_place => |l| l,
            .mem => null,
        };
    }
};

/// Prefers the dividend's own registers (after moving a DUP of it to its home
/// in memory), then free registers, then memory.
fn pickQuotDest(st: *Stack, dividend: Operand, highest: usize) Error!QuotDest {
    const none: Operand = .{ .constant = 0 };
    if (dividend == .reg256) {
        const own = dividend.reg256;
        if (!canMutatePartialReg256(st, own, none)) _ = try st.unshareReg256(own);
        var dense = true;
        for (own[0 .. highest + 1]) |mr| dense = dense and mr != null;
        if (dense and canMutatePartialReg256(st, own, none)) return .{ .in_place = own };
    }
    // Fresh registers must leave three more for the divisor, reciprocal and remainder.
    const need = highest + 1;
    const others = @popCount(st.alloc_mask & ~regMaskOf(dividend));
    if (@popCount(st.free_mask) >= need and others >= need + 3) {
        var fresh: RegLimbs = @splat(null);
        for (fresh[0..need]) |*r| r.* = st.tryAllocFreeReg() orelse return error.UnsupportedOpcode;
        return .{ .regs = fresh };
    }
    const keep_len = st.slots.items.len;
    if (dividend == .mem and !st.isUsedBelow(keep_len, dividend.mem)) return .{ .mem = dividend.mem };
    return .{ .mem = try st.allocDisp(keep_len, st.disp(-1), null, null) };
}

/// Stores the 64-bit quotient in `rax` as the whole 256-bit result.
fn storeNarrowQuot(e: *Emitter, dest: QuotDest, highest: usize) Error!void {
    const regs = dest.limbs() orelse {
        try e.store(R.sp, dest.mem, .rax);
        for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest.mem, limb), 0);
        return;
    };
    for (regs[0 .. highest + 1], 0..) |mr, limb| {
        const r = mr orelse return error.UnsupportedOpcode;
        if (limb == 0) try e.movRR(r, .rax) else try e.movImm(r, 0);
    }
}

/// Fast 128÷64 path: when limbs `2..highest` are zero and `limb1 < constant`,
/// a single hardware `div` leaves the exact 64-bit quotient in `rax` and
/// remainder in `rdx` with zero spills (covers WAD/RAY `(a * 1e18) / 1e18`).
/// Branches to `wide` otherwise.
fn emitDiv128Fast(
    cg: *Codegen,
    dividend: Operand,
    constant: u64,
    highest: usize,
    wide: codegen.Label,
) Error!void {
    const e = &cg.e;
    if (highest >= 2) {
        try loadLimb(e, .rax, dividend, 2);
        if (highest >= 3) try aluLimb(e, .@"or", .rax, dividend, 3);
        try e.testRR(.rax, .rax);
        try cg.jcc(.ne, wide);
    }
    try loadLimb(e, .rdx, dividend, 1);
    try e.movImm(.rcx, constant);
    try e.aluRR(.cmp, .rdx, .rcx);
    try cg.jcc(.ae, wide);
    try loadLimb(e, .rax, dividend, 0);
    try e.div(.rcx);
}

/// Inline 256-bit DIV by a constant `u64` that is not a power of two. A
/// dividend that fits 64 bits at run time takes one reciprocal multiply; a
/// 128-bit dividend with `limb1 < constant` takes one hardware `div`; a wider
/// one takes a Möller-Granlund step per limb, reading the dividend where it
/// lives and writing the quotient over it when nothing else uses it.
fn divConstU64(cg: *Codegen, dividend: Operand, constant: u64, highest: usize) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const dest = try pickQuotDest(st, dividend, highest);
    const wide_128 = try cg.newLabel();
    const wide = try cg.newLabel();
    const done = try cg.newLabel();
    try emitDivWideCheck(cg, dividend, highest, wide_128);
    try loadLimb(e, .rcx, dividend, 0);
    try emitDivModConst64Core(e, constant, false);
    try storeNarrowQuot(e, dest, highest);
    try cg.jmp(done);

    cg.bind(wide_128);
    try emitDiv128Fast(cg, dividend, constant, highest, wide);
    try storeNarrowQuot(e, dest, highest);
    try cg.jmp(done);

    cg.bind(wide);
    const quot_regs = dest.limbs();
    const busy = regMaskOf(dividend) | (if (quot_regs) |l| regMaskOf(.{ .reg256 = l }) else 0);
    const work = try DivWork.pick(st, busy, if (quot_regs == null) 4 else 3);
    try work.save(e);
    try emitPreinvSetup(e, work, dividend, constant, highest);
    if (dest == .mem) {
        for (highest + 1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest.mem, limb), 0);
    }
    var step: usize = highest + 1;
    while (step > 0) {
        step -= 1;
        try emitPreinvLimb(e, dividend, @intCast(@clz(constant)), step);
        const quot = if (quot_regs) |l| l[step] orelse return error.UnsupportedOpcode else work.q;
        try emitPreinvStepX86(e, work, quot);
        if (dest == .mem) try e.store(R.sp, limbDisp(dest.mem, step), quot);
    }
    try work.restore(e);
    cg.bind(done);

    switch (dest) {
        .in_place => |l| return st.pushSlotOwned(.{ .reg256 = l }),
        .regs => |l| {
            st.releaseSlot(dividend);
            return st.pushSlotOwned(.{ .reg256 = l });
        },
        .mem => |at| {
            st.releaseSlot(dividend);
            return st.pushMemAt(at);
        },
    }
}

/// Inline 256-bit MOD by a constant `u64` that is not a power of two; the
/// remainder stays in one register.
fn modConstU64(cg: *Codegen, dividend: Operand, constant: u64, highest: usize) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const out = try st.allocRegAvoiding(if (dividend == .mem) dividend.mem else null, null);
    const wide_128 = try cg.newLabel();
    const wide = try cg.newLabel();
    const done = try cg.newLabel();
    try emitDivWideCheck(cg, dividend, highest, wide_128);
    try loadLimb(e, .rcx, dividend, 0);
    try emitDivModConst64Core(e, constant, true);
    try e.movRR(out, .rax);
    try cg.jmp(done);

    cg.bind(wide_128);
    try emitDiv128Fast(cg, dividend, constant, highest, wide);
    try e.movRR(out, .rdx);
    try cg.jmp(done);

    cg.bind(wide);
    var work = try DivWork.pick(st, regMaskOf(dividend) | regBit(out), 2);
    work.rem = out;
    try work.save(e);
    try emitPreinvSetup(e, work, dividend, constant, highest);
    const s: u6 = @intCast(@clz(constant));
    var step: usize = highest + 1;
    while (step > 0) {
        step -= 1;
        try emitPreinvLimb(e, dividend, s, step);
        try emitPreinvStepX86(e, work, null);
    }
    if (s > 0) try e.shrImm(out, s);
    try work.restore(e);
    cg.bind(done);

    st.releaseSlot(dividend);
    return st.pushSlotOwned(.{ .reg64 = out });
}

/// Inline 256-bit ÷ constant `u64` (DIV or MOD) for a dividend not known to
/// fit 64 bits; statically zero upper limbs are skipped.
fn divModConstU64(cg: *Codegen, dividend: Operand, constant: u64, modulo: bool) Error!void {
    var highest: usize = 3;
    if (dividend == .reg256) {
        while (highest > 0 and dividend.reg256[highest] == null) highest -= 1;
        if (highest == 0) return divModConst64(cg, dividend, constant, modulo);
    }
    if (modulo) return modConstU64(cg, dividend, constant, highest);
    return divConstU64(cg, dividend, constant, highest);
}

pub fn divMod(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const modulo = instr.op == 0x06;
    if (try foldTop(st, instr.op)) return;
    if (try st.known(1)) |constant| {
        if (constant == 0) {
            try st.drop(2);
            return st.pushConst(0);
        }
        if (constant == 1) {
            const top = try st.popRaw();
            try st.drop(1);
            if (modulo) {
                st.releaseSlot(top);
                return st.pushConst(0);
            }
            return st.pushSlotOwned(top);
        }
        if (powerOfTwo(constant)) |shift| {
            if (modulo) {
                const top = try st.popRaw();
                try st.drop(1);
                try st.pushConst(constant - 1);
                try st.pushSlotOwned(top);
                return binaryCg(cg, 0x16);
            }
            // DIV by 2^shift == SHR(shift, dividend).
            const top = try st.popRaw();
            try st.drop(1);
            try st.pushSlotOwned(top);
            try st.pushConst(shift);
            return shiftOp(cg, .{ .pc = instr.pc, .op = 0x1C, .kind = .binary_helper });
        }
        if (constant <= std.math.maxInt(u64)) {
            const top = try st.popRaw();
            try st.drop(1);
            if (top.isNarrow()) {
                return divModConst64(cg, top, @intCast(constant), modulo);
            }
            return divModConstU64(cg, top, @intCast(constant), modulo);
        }
    }
    const top = try st.popRaw();
    const second = try st.popRaw();
    if (top.isNarrow()) {
        const zero_lbl = try cg.newLabel();
        const wide_div = try cg.newLabel();
        const done = try cg.newLabel();
        const out = try st.allocRegAvoiding(
            if (top == .mem) top.mem else null,
            if (second == .mem) second.mem else null,
        );
        if (!second.isNarrow()) {
            try loadLimb(e, .rax, second, 1);
            try aluLimb(e, .@"or", .rax, second, 2);
            try aluLimb(e, .@"or", .rax, second, 3);
            try e.testRR(.rax, .rax);
            try cg.jcc(.ne, wide_div);
        }
        try loadLimb(e, .rcx, second, 0);
        try e.testRR(.rcx, .rcx);
        try cg.jcc(.e, zero_lbl);
        try loadLimb(e, .rax, top, 0);
        try e.movImm(.rdx, 0);
        try e.div(.rcx);
        try e.movRR(out, if (!modulo) .rax else .rdx);
        try cg.jmp(done);
        if (!second.isNarrow()) {
            cg.bind(wide_div);
            if (modulo) {
                try loadLimb(e, out, top, 0);
            } else {
                try e.movImm(out, 0);
            }
            try cg.jmp(done);
        }
        cg.bind(zero_lbl);
        try e.movImm(out, 0);
        cg.bind(done);
        st.releaseSlot(top);
        st.releaseSlot(second);
        return st.pushSlotOwned(.{ .reg64 = out });
    }
    const keep_len = st.slots.items.len;
    const dest = blk: {
        if (second == .mem and !st.isUsedBelow(keep_len, second.mem)) break :blk second.mem;
        if (top == .mem and !st.isUsedBelow(keep_len, top.mem)) break :blk top.mem;
        break :blk try st.allocDisp(keep_len, st.disp(-1), null, null);
    };
    const slow = try cg.newLabel();
    const done = try cg.newLabel();

    try loadLimb(e, .rax, top, 1);
    try aluLimb(e, .@"or", .rax, top, 2);
    try aluLimb(e, .@"or", .rax, top, 3);
    try aluLimb(e, .@"or", .rax, second, 1);
    try aluLimb(e, .@"or", .rax, second, 2);
    try aluLimb(e, .@"or", .rax, second, 3);
    try cg.jcc(.ne, slow);
    try loadLimb(e, .rcx, second, 0);
    try e.testRR(.rcx, .rcx);
    try cg.jcc(.e, slow);
    try loadLimb(e, .rax, top, 0);
    try e.movImm(.rdx, 0);
    try e.div(.rcx);
    try e.store(R.sp, dest, if (!modulo) .rax else .rdx);
    for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
    cg.bind(done);
    try cg.addBinarySlowStub(.{
        .entry = slow,
        .done = done,
        .helper = instr.shape().helper,
        .top = top,
        .second = second,
        .dest = dest,
    });
    st.releaseSlot(top);
    st.releaseSlot(second);
    try st.pushMemAt(dest);
}

fn emitShlConst(e: *Emitter, dest: i32, src: i32, shift: u8) Error!void {
    const w: usize = shift / 64;
    const b: u6 = @intCast(shift % 64);
    var d_idx: usize = 4;
    while (d_idx > 0) {
        d_idx -= 1;
        if (d_idx < w) {
            try e.storeImm32(R.sp, limbDisp(dest, d_idx), 0);
            continue;
        }
        const s_hi = d_idx - w;
        try e.load(.rax, R.sp, limbDisp(src, s_hi));
        if (b != 0) {
            if (s_hi > 0) {
                try e.load(.rcx, R.sp, limbDisp(src, s_hi - 1));
                try e.shldImm(.rax, .rcx, b);
            } else {
                try e.shlImm(.rax, b);
            }
        }
        try e.store(R.sp, limbDisp(dest, d_idx), .rax);
    }
}

fn emitShrConst(e: *Emitter, dest: i32, src: i32, shift: u8) Error!void {
    const w: usize = shift / 64;
    const b: u6 = @intCast(shift % 64);
    for (0..4) |d_idx| {
        const s_lo = d_idx + w;
        if (s_lo >= 4) {
            try e.storeImm32(R.sp, limbDisp(dest, d_idx), 0);
            continue;
        }
        try e.load(.rax, R.sp, limbDisp(src, s_lo));
        if (b != 0) {
            if (s_lo + 1 < 4) {
                try e.load(.rcx, R.sp, limbDisp(src, s_lo + 1));
                try e.shrdImm(.rax, .rcx, b);
            } else {
                try e.shrImm(.rax, b);
            }
        }
        try e.store(R.sp, limbDisp(dest, d_idx), .rax);
    }
}

fn emitSarConst(e: *Emitter, dest: i32, src: i32, shift: u8) Error!void {
    const w: usize = shift / 64;
    const b: u6 = @intCast(shift % 64);
    try e.load(.rdx, R.sp, limbDisp(src, 3));
    try e.sarImm(.rdx, 63);
    for (0..4) |d_idx| {
        const s_lo = d_idx + w;
        if (s_lo >= 4) {
            try e.store(R.sp, limbDisp(dest, d_idx), .rdx);
            continue;
        }
        try e.load(.rax, R.sp, limbDisp(src, s_lo));
        if (b != 0) {
            if (s_lo + 1 < 4) {
                try e.load(.rcx, R.sp, limbDisp(src, s_lo + 1));
                try e.shrdImm(.rax, .rcx, b);
            } else {
                try e.sarImm(.rax, b);
            }
        }
        try e.store(R.sp, limbDisp(dest, d_idx), .rax);
    }
}

pub fn shiftOp(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, instr.op)) return;
    if (try st.known(0)) |shift_u256| {
        if (shift_u256 == 0) {
            try st.drop(1);
            return;
        }
        if (shift_u256 >= 256) {
            if (instr.op == 0x1D) {
                const src = try st.materializeToMem(1);
                const keep_len = st.slots.items.len - 2;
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
        if (instr.op == 0x1C and shift_u256 >= 192) {
            const top = try st.popRaw();
            const val = try st.popRaw();
            const r = try st.allocRegAvoiding(if (val == .mem) val.mem else null, null);
            try loadLimb(e, r, val, 3);
            const b: u6 = @intCast(shift_u256 - 192);
            if (b != 0) try e.shrImm(r, b);
            st.releaseSlot(top);
            st.releaseSlot(val);
            try st.pushSlotOwned(.{ .reg64 = r });
            if (shift_u256 == 255) st.markTopBit();
            return;
        }
        if (instr.op == 0x1D and shift_u256 >= 192) {
            const top = try st.popRaw();
            const val = try st.popRaw();
            const b: u6 = @intCast(shift_u256 - 192);
            if (@popCount(st.free_mask) >= 2) {
                const r0 = st.tryAllocFreeReg().?;
                const r1 = st.tryAllocFreeReg().?;
                try loadLimb(e, r0, val, 3);
                if (b != 0) try e.sarImm(r0, b);
                try e.movRR(r1, r0);
                try e.sarImm(r1, 63);
                st.retainReg(r1);
                st.retainReg(r1);
                st.releaseSlot(top);
                st.releaseSlot(val);
                return st.pushSlotOwned(.{ .reg256 = .{ r0, r1, r1, r1 } });
            }
            const keep_len = st.slots.items.len;
            const dest = if (val == .mem and !st.isUsedBelow(keep_len, val.mem))
                val.mem
            else
                try st.allocDisp(keep_len, st.disp(-1), null, null);
            try loadLimb(e, .rax, val, 3);
            if (b != 0) try e.sarImm(.rax, b);
            try e.store(R.sp, dest, .rax);
            try e.sarImm(.rax, 63);
            for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
            st.releaseSlot(top);
            st.releaseSlot(val);
            return st.pushMemAt(dest);
        }
        // Fast register paths when the shifted value is known 64-bit (.reg64):
        // upper 3 limbs are statically zero (so bit 255 == 0, making SAR == SHR).
        if (st.slots.items.len >= 2 and st.slots.items[st.slots.items.len - 2] == .reg64) {
            if (instr.op == 0x1C or instr.op == 0x1D) {
                if (shift_u256 >= 64) {
                    try st.drop(2);
                    return st.pushConst(0);
                }
                const top = try st.popRaw();
                const val = try st.popRaw();
                const b: u6 = @intCast(shift_u256);
                const r = if (st.refs[@backingInt(val.reg64)] == 1) blk: {
                    st.retainReg(val.reg64);
                    break :blk val.reg64;
                } else try st.allocRegAvoiding(null, null);
                if (r != val.reg64) try e.movRR(r, val.reg64);
                try e.shrImm(r, b);
                st.releaseSlot(top);
                st.releaseSlot(val);
                return st.pushSlotOwned(.{ .reg64 = r });
            }
            if (instr.op == 0x1B) {
                if (shift_u256 == 64 or shift_u256 == 128 or shift_u256 == 192) {
                    const top = try st.popRaw();
                    const val = try st.popRaw();
                    const r = val.reg64;
                    st.retainReg(r);
                    st.releaseSlot(top);
                    st.releaseSlot(val);
                    var limbs: RegLimbs = .{ null, null, null, null };
                    limbs[@intCast(shift_u256 / 64)] = r;
                    return st.pushSlotOwned(.{ .reg256 = limbs });
                }
                if (shift_u256 < 64) {
                    const top = try st.popRaw();
                    const val = try st.popRaw();
                    const cand: ?Reg = if (st.refs[@backingInt(val.reg64)] == 1) val.reg64 else null;
                    const need_free: usize = if (cand != null) 1 else 2;
                    if (@popCount(st.free_mask) >= need_free) {
                        const r0 = if (cand) |r| blk: {
                            st.retainReg(r);
                            break :blk r;
                        } else st.tryAllocFreeReg().?;
                        const r1 = st.tryAllocFreeReg().?;
                        const b: u6 = @intCast(shift_u256);
                        try e.movRR(r1, val.reg64);
                        try e.shrImm(r1, @intCast(64 - @as(u7, b)));
                        if (r0 != val.reg64) try e.movRR(r0, val.reg64);
                        try e.shlImm(r0, b);
                        st.releaseSlot(top);
                        st.releaseSlot(val);
                        return st.pushSlotOwned(.{ .reg256 = .{ r0, r1, null, null } });
                    }
                    // Restore popped slots so fallback below sees them.
                    try st.pushSlotOwned(val);
                    try st.pushSlotOwned(top);
                }
            }
        }
        if (try x86_64_fast.tryShiftReg256WholeLimbs(st, instr.op, shift_u256)) return;
        if (try x86_64_fast.tryShiftReg256General(st, instr.op, shift_u256)) return;
        const src = try st.materializeToMem(1);
        const keep_len = st.slots.items.len - 2;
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

    if (try x86_64_fast.tryNarrowDynShr(cg, instr.op)) return;
    return emitDynamicShift(cg, instr.op);
}

fn emitDynamicShiftCase(e: *Emitter, op: u8, dest: i32, src: i32, comptime w: usize) Error!void {
    if (op == 0x1B) {
        var d: usize = 3;
        while (true) {
            if (d > w) {
                try e.load(.rax, R.sp, limbDisp(src, d - w));
                try e.load(.rdx, R.sp, limbDisp(src, d - w - 1));
                try e.shldCl(.rax, .rdx);
                try e.store(R.sp, limbDisp(dest, d), .rax);
            } else if (d == w) {
                try e.load(.rax, R.sp, limbDisp(src, 0));
                try e.shlCl(.rax);
                try e.store(R.sp, limbDisp(dest, d), .rax);
            } else {
                try e.storeImm32(R.sp, limbDisp(dest, d), 0);
            }
            if (d == 0) break;
            d -= 1;
        }
        return;
    }
    for (0..4) |d| {
        const s_lo = d + w;
        if (s_lo < 3) {
            try e.load(.rax, R.sp, limbDisp(src, s_lo));
            try e.load(.rdx, R.sp, limbDisp(src, s_lo + 1));
            try e.shrdCl(.rax, .rdx);
            try e.store(R.sp, limbDisp(dest, d), .rax);
        } else if (s_lo == 3) {
            try e.load(.rax, R.sp, limbDisp(src, 3));
            if (op == 0x1D) try e.sarCl(.rax) else try e.shrCl(.rax);
            try e.store(R.sp, limbDisp(dest, d), .rax);
            if (op == 0x1D and w > 0) try e.sarImm(.rax, 63);
        } else if (op == 0x1D) {
            try e.store(R.sp, limbDisp(dest, d), .rax);
        } else {
            try e.storeImm32(R.sp, limbDisp(dest, d), 0);
        }
    }
}

/// Full zero-spill inline dynamic SHL/SHR/SAR over all 256-bit shift amounts.
fn emitDynamicShift(cg: *Codegen, op: u8) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const src = try st.materializeToMem(1);
    const top = try st.popRaw();
    const val = try st.popRaw();
    const keep_len = st.slots.items.len;
    const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(-1), src, null);
    const overflow = try cg.newLabel();
    const done = try cg.newLabel();
    const w1 = try cg.newLabel();
    const w2 = try cg.newLabel();
    const w3 = try cg.newLabel();
    if (!top.isNarrow()) {
        try loadLimb(e, .rax, top, 1);
        try aluLimb(e, .@"or", .rax, top, 2);
        try aluLimb(e, .@"or", .rax, top, 3);
        try cg.jcc(.ne, overflow);
    }
    try loadLimb(e, .rcx, top, 0);
    try e.aluRI(.cmp, .rcx, 256);
    try cg.jcc(.ae, overflow);
    try e.aluRI(.cmp, .rcx, 64);
    try cg.jcc(.ae, w1);
    try emitDynamicShiftCase(e, op, dest, src, 0);
    try cg.jmp(done);
    inline for (.{
        .{ w1, @as(?codegen.Label, w2), 1 },
        .{ w2, @as(?codegen.Label, w3), 2 },
        .{ w3, @as(?codegen.Label, null), 3 },
    }) |cfg| {
        cg.bind(cfg[0]);
        if (cfg[1]) |next_lbl| {
            try e.aluRI(.cmp, .rcx, @intCast((cfg[2] + 1) * 64));
            try cg.jcc(.ae, next_lbl);
        }
        try emitDynamicShiftCase(e, op, dest, src, cfg[2]);
        try cg.jmp(done);
    }
    cg.bind(overflow);
    if (op == 0x1D) {
        try e.load(.rax, R.sp, limbDisp(src, 3));
        try e.sarImm(.rax, 63);
        for (0..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
    } else {
        for (0..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
    }
    cg.bind(done);
    st.releaseSlot(top);
    st.releaseSlot(val);
    return st.pushMemAt(dest);
}

fn byteReg64Dyn(st: *Stack, e: *Emitter) Error!void {
    const val_reg = st.slots.items[st.slots.items.len - 2].reg64;
    const reuse = st.refs[@backingInt(val_reg)] == 1;
    const r: Reg = if (reuse) blk: {
        st.retainReg(val_reg);
        break :blk val_reg;
    } else try st.allocReg();
    const top = try st.popRaw();
    const val = try st.popRaw();
    try loadLimb(e, r, val, 0);
    try loadLimb(e, .rcx, top, 0);
    try e.movImm(.rax, 31);
    try e.aluRR(.sub, .rax, .rcx);
    try e.movRR(.rcx, .rax);
    try e.shlImm(.rcx, 3);
    try e.shrCl(r);
    try e.aluRI(.@"and", r, 0xff);
    try e.movImm(.rdx, 0);
    try e.aluRI(.cmp, .rax, 8);
    try e.cmov(.ae, r, .rdx);
    if (!top.isNarrow()) {
        try loadLimb(e, .rax, top, 1);
        try aluLimb(e, .@"or", .rax, top, 2);
        try aluLimb(e, .@"or", .rax, top, 3);
        try e.movImm(.rdx, 0);
        try e.testRR(.rax, .rax);
        try e.cmov(.ne, r, .rdx);
    }
    st.releaseSlot(top);
    st.releaseSlot(val);
    return st.pushSlotOwned(.{ .reg64 = r });
}

pub fn byteOp(cg: *Codegen, instr: Instr) Error!void {
    _ = instr;
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, 0x1A)) return;
    if (try st.known(0)) |idx| {
        if (idx >= 32) {
            try st.drop(2);
            return st.pushConst(0);
        }
        const top = try st.popRaw();
        const val = try st.popRaw();
        const le_byte: usize = @intCast(31 - idx);
        const r = try st.allocRegAvoiding(if (val == .mem) val.mem else null, null);
        switch (val) {
            .mem => |src| try e.loadByteZero(r, R.sp, src + @as(i32, @intCast(le_byte))),
            .reg64, .reg256 => {
                const w = le_byte / 8;
                const sh: u6 = @intCast((le_byte % 8) * 8);
                try loadLimb(e, r, val, w);
                if (sh != 0) try e.shrImm(r, sh);
                try e.aluRI(.@"and", r, 0xff);
            },
            .constant => |v| {
                const shift: u8 = @intCast(le_byte * 8);
                try e.movImm(r, @as(u8, @truncate(v >> shift)));
            },
        }
        st.releaseSlot(top);
        st.releaseSlot(val);
        return st.pushSlotOwned(.{ .reg64 = r });
    }
    if (st.slots.items.len >= 2 and st.slots.items[st.slots.items.len - 2] == .reg64) {
        return byteReg64Dyn(st, e);
    }
    // Inline dynamic BYTE: zero C helper call, stays in .reg64.
    const src = try st.materializeToMem(1);
    const top = try st.popRaw();
    const val = try st.popRaw();
    const r = try st.allocRegAvoiding(src, null);
    const done = try cg.newLabel();
    try e.movImm(r, 0);
    if (!top.isNarrow()) {
        try loadLimb(e, .rax, top, 1);
        try aluLimb(e, .@"or", .rax, top, 2);
        try aluLimb(e, .@"or", .rax, top, 3);
        try cg.jcc(.ne, done);
    }
    try loadLimb(e, .rcx, top, 0);
    try e.aluRI(.cmp, .rcx, 32);
    try cg.jcc(.ae, done);
    try e.movImm(.rax, 31);
    try e.aluRR(.sub, .rax, .rcx);
    try e.lea(.rdx, R.sp, src);
    try e.aluRR(.add, .rax, .rdx);
    try e.loadByteZero(r, .rax, 0);
    cg.bind(done);
    st.releaseSlot(top);
    st.releaseSlot(val);
    return st.pushSlotOwned(.{ .reg64 = r });
}

pub fn signExtendOp(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try foldTop(st, 0x0B)) return;
    if (try st.known(0)) |b_u256| {
        if (b_u256 >= 31) {
            try st.drop(1);
            return;
        }
        const b: usize = @intCast(b_u256);
        const w: usize = b / 8;
        const bit_in_limb: u7 = @intCast(((b % 8) + 1) * 8);
        // Fast register path for SIGNEXTEND(0..7) (int8..int64 -> i256, huge for onchain_lm_v2!)
        if (w == 0) {
            const top = try st.popRaw();
            const val = try st.popRaw();
            const cand: ?Reg = switch (val) {
                .reg64 => |r| if (st.refs[@backingInt(r)] == 1) r else null,
                else => null,
            };
            const need_free: usize = if (cand != null) 1 else 2;
            if (@popCount(st.free_mask) >= need_free) {
                const r0 = if (cand) |r| blk: {
                    st.retainReg(r);
                    break :blk r;
                } else st.tryAllocFreeReg().?;
                const r1 = st.tryAllocFreeReg().?;
                try loadLimb(e, r0, val, 0);
                if (bit_in_limb < 64) {
                    const sh: u6 = @intCast(64 - bit_in_limb);
                    try e.shlImm(r0, sh);
                    try e.sarImm(r0, sh);
                }
                try e.movRR(r1, r0);
                try e.sarImm(r1, 63);
                st.retainReg(r1);
                st.retainReg(r1);
                st.releaseSlot(top);
                st.releaseSlot(val);
                return st.pushSlotOwned(.{ .reg256 = .{ r0, r1, r1, r1 } });
            }
            const keep_len = st.slots.items.len;
            const dest = if (val == .mem and !st.isUsedBelow(keep_len, val.mem))
                val.mem
            else
                try st.allocDisp(keep_len, st.disp(-1), null, null);
            try loadLimb(e, .rax, val, 0);
            if (bit_in_limb < 64) {
                const sh: u6 = @intCast(64 - bit_in_limb);
                try e.shlImm(.rax, sh);
                try e.sarImm(.rax, sh);
            }
            try e.store(R.sp, dest, .rax);
            try e.sarImm(.rax, 63);
            for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
            st.releaseSlot(top);
            st.releaseSlot(val);
            return st.pushMemAt(dest);
        }
        const src = try st.materializeToMem(1);
        const keep_len = st.slots.items.len - 2;
        const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(1), src, null);
        if (dest != src) {
            for (0..w) |limb| {
                try e.load(.rax, R.sp, limbDisp(src, limb));
                try e.store(R.sp, limbDisp(dest, limb), .rax);
            }
        }
        try e.load(.rax, R.sp, limbDisp(src, w));
        if (bit_in_limb < 64) {
            const sh: u6 = @intCast(64 - bit_in_limb);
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
    // Full inline dynamic SIGNEXTEND for all 0 <= b <= 30 (and no-op for b >= 31):
    // zero spillAllRegs(), zero C helper calls.
    _ = instr;
    const src = try st.materializeToMem(1);
    const top = try st.popRaw();
    const val = try st.popRaw();
    const keep_len = st.slots.items.len;
    const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(-1), src, null);
    const unchanged = try cg.newLabel();
    const done = try cg.newLabel();
    const limb1 = try cg.newLabel();
    const limb2 = try cg.newLabel();
    const limb3 = try cg.newLabel();
    if (!top.isNarrow()) {
        try loadLimb(e, .rax, top, 1);
        try aluLimb(e, .@"or", .rax, top, 2);
        try aluLimb(e, .@"or", .rax, top, 3);
        try cg.jcc(.ne, unchanged);
    }
    try loadLimb(e, .rcx, top, 0);
    try e.aluRI(.cmp, .rcx, 31);
    try cg.jcc(.ae, unchanged);
    try e.aluRI(.cmp, .rcx, 8);
    try cg.jcc(.ae, limb1);
    // Limb 0 (0 <= b <= 7)
    try e.shlImm(.rcx, 3);
    try e.movImm(.rdx, 56);
    try e.aluRR(.sub, .rdx, .rcx);
    try e.movRR(.rcx, .rdx);
    try e.load(.rax, R.sp, src);
    try e.shlCl(.rax);
    try e.sarCl(.rax);
    try e.store(R.sp, dest, .rax);
    try e.sarImm(.rax, 63);
    for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
    try cg.jmp(done);

    inline for (.{
        .{ limb1, @as(?codegen.Label, limb2), 1 },
        .{ limb2, @as(?codegen.Label, limb3), 2 },
        .{ limb3, @as(?codegen.Label, null), 3 },
    }) |cfg| {
        cg.bind(cfg[0]);
        const w: usize = cfg[2];
        if (cfg[1]) |next_lbl| {
            try e.aluRI(.cmp, .rcx, @intCast((w + 1) * 8));
            try cg.jcc(.ae, next_lbl);
        }
        try e.aluRI(.sub, .rcx, @intCast(w * 8));
        try e.shlImm(.rcx, 3);
        try e.movImm(.rdx, 56);
        try e.aluRR(.sub, .rdx, .rcx);
        try e.movRR(.rcx, .rdx);
        if (dest != src) {
            for (0..w) |limb| {
                try e.load(.rax, R.sp, limbDisp(src, limb));
                try e.store(R.sp, limbDisp(dest, limb), .rax);
            }
        }
        try e.load(.rax, R.sp, limbDisp(src, w));
        try e.shlCl(.rax);
        try e.sarCl(.rax);
        try e.store(R.sp, limbDisp(dest, w), .rax);
        if (w < 3) {
            try e.sarImm(.rax, 63);
            for (w + 1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
        }
        try cg.jmp(done);
    }

    cg.bind(unchanged);
    if (dest != src) {
        for (0..4) |limb| {
            try e.load(.rax, R.sp, limbDisp(src, limb));
            try e.store(R.sp, limbDisp(dest, limb), .rax);
        }
    }
    cg.bind(done);
    st.releaseSlot(top);
    st.releaseSlot(val);
    return st.pushMemAt(dest);
}

/// Emits signed 64-bit division or remainder of `rcx` by positive constant `d`
/// (`2 <= d <= maxInt(i64)`) into `rax` without hardware `idiv`.
fn emitSdivConst64(e: *Emitter, d: u64, modulo: bool) Error!void {
    if ((d & (d - 1)) == 0) {
        const shift: u6 = @intCast(@ctz(d));
        try e.movRR(.rax, .rcx);
        if (shift == 1) {
            try e.shrImm(.rax, 63);
        } else {
            try e.sarImm(.rax, 63);
            try e.shrImm(.rax, @intCast(64 - @as(u7, shift)));
        }
        try e.aluRR(.add, .rax, .rcx);
        try e.sarImm(.rax, shift);
    } else {
        const m = a64_lower.signedMagic64(d);
        try e.movImm(.rax, m.magic);
        try e.imul1(.rcx);
        if (m.add_dividend) try e.aluRR(.add, .rdx, .rcx);
        if (m.shift != 0) try e.sarImm(.rdx, m.shift);
        try e.movRR(.rax, .rcx);
        try e.shrImm(.rax, 63);
        try e.aluRR(.add, .rdx, .rax);
        try e.movRR(.rax, .rdx);
    }
    if (modulo) {
        try e.movImm(.rdx, d);
        try e.imulRR(.rax, .rdx);
        try e.aluRR(.sub, .rcx, .rax);
        try e.movRR(.rax, .rcx);
    }
}

/// SDIV (0x05) and SMOD (0x07): ZERO-SPILL signed 64-bit reciprocal-multiply
/// (for constant divisors) or hardware idiv fast path with out-of-line slow stub.
pub fn sdivMod(cg: *Codegen, instr: Instr) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const modulo = instr.op == 0x07;
    if (try foldTop(st, instr.op)) return;
    if (try st.known(1)) |constant| {
        if (constant == 0) {
            try st.drop(2);
            return st.pushConst(0);
        }
        if (constant == 1) {
            const top = try st.popRaw();
            try st.drop(1);
            if (modulo) {
                st.releaseSlot(top);
                return st.pushConst(0);
            }
            return st.pushSlotOwned(top);
        }
    }
    const top = try st.popRaw();
    const second = try st.popRaw();
    const keep_len = st.slots.items.len;
    const dest = blk: {
        if (second == .mem and !st.isUsedBelow(keep_len, second.mem)) break :blk second.mem;
        if (top == .mem and !st.isUsedBelow(keep_len, top.mem)) break :blk top.mem;
        break :blk try st.allocDisp(keep_len, st.disp(-1), null, null);
    };
    const slow = try cg.newLabel();
    const done = try cg.newLabel();

    try checkFitsI64(cg, top, slow);
    const pos_const_d: ?u64 = if (second == .constant and second.constant >= 2 and
        second.constant <= std.math.maxInt(i64))
        @intCast(second.constant)
    else
        null;
    if (pos_const_d) |d| {
        try loadLimb(e, .rcx, top, 0);
        try emitSdivConst64(e, d, modulo);
        try e.store(R.sp, dest, .rax);
    } else {
        try loadLimb(e, .rax, second, 0);
        try e.testRR(.rax, .rax);
        try cg.jcc(.e, slow);
        try e.aluRI(.cmp, .rax, -1);
        try cg.jcc(.e, slow);
        try checkFitsI64(cg, second, slow);
        try loadLimb(e, .rcx, second, 0);
        try loadLimb(e, .rax, top, 0);
        try e.cqo();
        try e.idiv(.rcx);
        const res: Reg = if (!modulo) .rax else .rdx;
        try e.store(R.sp, dest, res);
        if (res != .rax) try e.movRR(.rax, res);
    }
    try e.sarImm(.rax, 63);
    for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
    cg.bind(done);
    try cg.addBinarySlowStub(.{
        .entry = slow,
        .done = done,
        .helper = instr.shape().helper,
        .top = top,
        .second = second,
        .dest = dest,
    });
    st.releaseSlot(top);
    st.releaseSlot(second);
    try st.pushMemAt(dest);
}

pub fn clz(cg: *Codegen) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    if (try st.known(0)) |value| {
        try st.drop(1);
        return st.pushConst(@clz(value));
    }
    const val = try st.popRaw();
    if (cg.use_lzcnt and val == .reg64) {
        const r = try st.allocOverAvoiding(val.reg64, null, null);
        try e.lzcnt(r, val.reg64);
        try e.aluRI(.add, r, 192);
        st.releaseSlot(val);
        return st.pushSlotOwned(.{ .reg64 = r });
    }
    const r = try st.allocRegAvoiding(if (val == .mem) val.mem else null, null);
    const found = try cg.newLabel();
    const write = try cg.newLabel();
    for (0..4) |index| {
        try loadLimb(e, .rax, val, 3 - index);
        try e.movImm(.rcx, 64 * index);
        try e.testRR(.rax, .rax);
        try cg.jcc(.ne, found);
    }
    try e.movImm(r, 256);
    try cg.jmp(write);
    cg.bind(found);
    if (cg.use_lzcnt) {
        try e.lzcnt(r, .rax);
        try e.aluRR(.add, r, .rcx);
    } else {
        try e.bsr(.rax, .rax);
        try e.aluRI(.xor, .rax, 63);
        try e.aluRR(.add, .rax, .rcx);
        try e.movRR(r, .rax);
    }
    cg.bind(write);
    st.releaseSlot(val);
    try st.pushSlotOwned(.{ .reg64 = r });
}

pub fn offsetOpToRax(cg: *Codegen, op: Operand, slow: codegen.Label) Error!void {
    const e = &cg.e;
    switch (op) {
        .constant => |value| {
            const offset = std.math.cast(u64, value) orelse return cg.jmp(slow);
            return e.movImm(.rax, offset);
        },
        .reg64 => |r| return e.movRR(.rax, r),
        .reg256 => |limbs| {
            var any_hi = false;
            for (1..4) |limb| {
                if (limbs[limb]) |r| {
                    if (!any_hi) {
                        try e.movRR(.rax, r);
                        any_hi = true;
                    } else {
                        try e.aluRR(.@"or", .rax, r);
                    }
                }
            }
            if (any_hi) {
                try e.testRR(.rax, .rax);
                try cg.jcc(.ne, slow);
            }
            if (limbs[0]) |r| try e.movRR(.rax, r) else try e.movImm(.rax, 0);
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

pub fn boundRange(cg: *Codegen, op: Operand, width: u32, slow: codegen.Label, len_field: i32) Error!void {
    const e = &cg.e;
    if (op == .constant) {
        if (op.constant <= std.math.maxInt(u32)) {
            const end_u64: u64 = @as(u64, @intCast(op.constant)) + width;
            if (std.math.cast(i32, end_u64)) |imm| {
                try e.aluMI(.cmp, R.ctx, len_field, imm);
                return cg.jcc(.b, slow);
            }
            try e.movImm(.rcx, end_u64);
            try e.aluRM(.cmp, .rcx, R.ctx, len_field);
            return cg.jcc(.a, slow);
        }
        return cg.jmp(slow);
    }
    try offsetOpToRax(cg, op, slow);
    if (width == 1) {
        try e.aluRM(.cmp, .rax, R.ctx, len_field);
        return cg.jcc(.ae, slow);
    }
    try e.load(.rcx, R.ctx, len_field);
    try e.aluRI(.sub, .rcx, @intCast(width));
    try cg.jcc(.b, slow);
    try e.aluRR(.cmp, .rax, .rcx);
    try cg.jcc(.a, slow);
}

/// Loads `ptr_field` into `rax` and returns a displacement that can be folded directly
/// into `[rax + disp + ...]`, or adds the offset to `rax` and returns 0.
pub fn addressForMem(cg: *Codegen, op: Operand, max_extra: u32, ptr_field: i32, rax_has_offset: bool) Error!i32 {
    const e = &cg.e;
    switch (op) {
        .constant => |v| {
            if (v > std.math.maxInt(u32)) return 0; // Already jumped unconditionally to `slow`.
            const off_u64: u64 = @intCast(v);
            if (off_u64 + max_extra <= std.math.maxInt(i32)) {
                try e.load(.rax, R.ctx, ptr_field);
                return @intCast(off_u64);
            }
            try e.movImm(.rax, off_u64);
            try e.aluRM(.add, .rax, R.ctx, ptr_field);
            return 0;
        },
        .reg64 => |r| if (!rax_has_offset) try e.movRR(.rax, r),
        .reg256 => |ls| if (!rax_has_offset) {
            if (ls[0]) |r| try e.movRR(.rax, r) else try e.movImm(.rax, 0);
        },
        .mem => |at| if (!rax_has_offset) try e.load(.rax, R.sp, at),
    }
    try e.aluRM(.add, .rax, R.ctx, ptr_field);
    return 0;
}

pub const WordLoad = enum { mload, calldataload };

pub fn loadWord(cg: *Codegen, which: WordLoad, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const memory = which == .mload;
    const off_op = try st.operand(0);
    const use_regs = @popCount(st.free_mask) >= 4;
    const dest_regs: ?[4]Reg = if (use_regs) blk: {
        var rs: [4]Reg = undefined;
        for (&rs) |*r| r.* = st.tryAllocFreeReg().?;
        break :blk rs;
    } else null;
    const keep_len = st.slots.items.len - 1;
    const dest: i32 = if (use_regs) 0 else if (off_op == .mem and !st.isUsedBelow(keep_len, off_op.mem))
        off_op.mem
    else
        try st.allocDisp(keep_len, st.disp(0), null, null);
    const checked = memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32) and
        @as(u64, @intCast(off_op.constant)) + 32 <= cg.known_mem_bound;
    const slow: ?codegen.Label = if (checked) null else try cg.newLabel();
    const done: ?codegen.Label = if (checked) null else try cg.newLabel();
    const do_load: ?codegen.Label = if (!checked and memory) try cg.newLabel() else null;
    if (slow) |s| {
        try boundRange(cg, off_op, 32, s, if (memory) ctxOffset("memory_len") else ctxOffset("calldata_len"));
    }
    if (do_load) |lbl| cg.bind(lbl);
    const disp = try addressForMem(
        cg,
        off_op,
        32,
        if (memory) ctxOffset("memory_ptr") else ctxOffset("calldata_ptr"),
        slow != null and do_load == null and off_op != .constant,
    );
    if (dest_regs) |regs| {
        for (0..4) |index| {
            const r = regs[3 - index];
            const byte_off = disp + @as(i32, @intCast(8 * index));
            if (cg.use_movbe) {
                try e.movbeLoad(r, .rax, byte_off);
            } else {
                try e.load(r, .rax, byte_off);
                try e.bswap(r);
            }
        }
    } else {
        for (0..4) |index| {
            const byte_off = disp + @as(i32, @intCast(8 * index));
            if (cg.use_movbe) {
                try e.movbeLoad(.rcx, .rax, byte_off);
            } else {
                try e.load(.rcx, .rax, byte_off);
                try e.bswap(.rcx);
            }
            try e.store(R.sp, limbDisp(dest, 3 - index), .rcx);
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
            .dest = dest,
            .dest_regs = dest_regs,
            .rem_gas = if (memory) cg.seg_remaining_gas else 0,
            .rejoin_op = do_load,
        });
        if (memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32)) {
            const end32 = (@as(u64, @intCast(off_op.constant)) + 32 + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    try st.drop(1);
    if (dest_regs) |regs| {
        return st.pushSlotOwned(.{ .reg256 = .{ regs[0], regs[1], regs[2], regs[3] } });
    }
    try st.pushMemAt(dest);
}

fn emitProjectedFastLoad(
    e: *Emitter,
    use_movbe: bool,
    disp: i32,
    dest: i32,
    narrow32: bool,
    signed: bool,
    amount: u6,
    r0: ?Reg,
    r1: ?Reg,
) Error!void {
    const dst_reg: Reg = r0 orelse .rcx;
    if (narrow32) {
        if (use_movbe) {
            try e.movbeLoad32(dst_reg, .rax, disp);
        } else {
            try e.load32(dst_reg, .rax, disp);
            try e.bswap32(dst_reg);
        }
        const rem: u6 = amount - 32;
        if (rem != 0) try e.shrImm(dst_reg, rem);
    } else {
        if (use_movbe) {
            try e.movbeLoad(dst_reg, .rax, disp);
        } else {
            try e.load(dst_reg, .rax, disp);
            try e.bswap(dst_reg);
        }
        if (amount != 0) {
            if (signed) try e.sarImm(dst_reg, amount) else try e.shrImm(dst_reg, amount);
        }
    }
    if (signed) {
        if (r1) |sign_reg| {
            try e.movRR(sign_reg, dst_reg);
            try e.sarImm(sign_reg, 63);
        } else {
            try e.store(R.sp, dest, dst_reg);
            try e.sarImm(dst_reg, 63);
            for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), dst_reg);
        }
    } else if (r0 == null) {
        try e.store(R.sp, dest, dst_reg);
        for (1..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
    }
}

/// Fused `MLOAD; PUSH (192..255); SHR/SAR` or `CALLDATALOAD; PUSH (192..255); SHR/SAR`.
/// Loads only 4 or 8 bytes into registers on the fast path while preserving full `off + 32`
/// memory-expansion checks for `MLOAD` and zero-padded short-calldata via the slow stub.
pub fn loadWordProjected(
    cg: *Codegen,
    which: WordLoad,
    helper: u16,
    signed: bool,
    amount: u6,
) Error!void {
    const st = &cg.st;
    const memory = which == .mload;
    const narrow32 = !memory and !signed and amount >= 32;
    const check_width: u32 = if (memory) 32 else if (narrow32) 4 else 8;
    const off_op = try st.operand(0);
    const use_regs = @popCount(st.free_mask) >= (if (signed) @as(usize, 2) else 1);
    const r0: ?Reg = if (use_regs) st.tryAllocFreeReg().? else null;
    const r1: ?Reg = if (use_regs and signed) st.tryAllocFreeReg().? else null;
    const keep_len = st.slots.items.len - 1;
    const dest: i32 = if (use_regs) 0 else if (off_op == .mem and !st.isUsedBelow(keep_len, off_op.mem))
        off_op.mem
    else
        try st.allocDisp(keep_len, st.disp(0), null, null);
    const checked = memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32) and
        @as(u64, @intCast(off_op.constant)) + 32 <= cg.known_mem_bound;
    const slow: ?codegen.Label = if (checked) null else try cg.newLabel();
    const done: ?codegen.Label = if (checked) null else try cg.newLabel();
    if (slow) |s| {
        try boundRange(cg, off_op, check_width, s, if (memory) ctxOffset("memory_len") else ctxOffset("calldata_len"));
    }
    const disp = try addressForMem(
        cg,
        off_op,
        if (narrow32) 4 else 8,
        if (memory) ctxOffset("memory_ptr") else ctxOffset("calldata_ptr"),
        slow != null and off_op != .constant,
    );
    try emitProjectedFastLoad(&cg.e, cg.use_movbe, disp, dest, narrow32, signed, amount, r0, r1);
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
            .post_shift = .{ .signed = signed, .amount = amount, .dest_r0 = r0, .dest_r1 = r1 },
        });
        if (memory and off_op == .constant and off_op.constant <= std.math.maxInt(u32)) {
            const end32 = (@as(u64, @intCast(off_op.constant)) + 32 + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    try st.drop(1);
    if (r0) |lo| {
        if (r1) |hi| {
            st.retainReg(hi);
            st.retainReg(hi);
            return st.pushSlotOwned(.{ .reg256 = .{ lo, hi, hi, hi } });
        }
        try st.pushSlotOwned(.{ .reg64 = lo });
        if (!signed and amount == 63) st.markTopBit();
        return;
    }
    try st.pushMemAt(dest);
    if (!signed and amount == 63) st.markTopBit();
}

pub const WordStore = enum { mstore, mstore8 };

pub fn storeWord(cg: *Codegen, which: WordStore, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const word = which == .mstore;
    const width: u32 = if (word) 32 else 1;
    const off_op = try st.operand(0);
    const val_op = try st.operand(1);
    const checked = off_op == .constant and off_op.constant <= std.math.maxInt(u32) and
        @as(u64, @intCast(off_op.constant)) + width <= cg.known_mem_bound;
    const slow: ?codegen.Label = if (checked) null else try cg.newLabel();
    const done: ?codegen.Label = if (checked) null else try cg.newLabel();
    const do_store: ?codegen.Label = if (!checked) try cg.newLabel() else null;
    if (slow) |s| {
        try boundRange(cg, off_op, width, s, ctxOffset("memory_len"));
    }
    if (do_store) |lbl| cg.bind(lbl);
    const disp = try addressForMem(
        cg,
        off_op,
        width,
        ctxOffset("memory_ptr"),
        slow != null and do_store == null and off_op != .constant,
    );
    if (word) {
        for (0..4) |index| {
            const limb = 3 - index;
            const at = disp + @as(i32, @intCast(8 * index));
            switch (val_op) {
                .constant => |v| {
                    const swapped = @byteSwap(limbOf(v, limb));
                    if (simm32(swapped)) |imm| {
                        try e.storeImm32(.rax, at, imm);
                        continue;
                    }
                    try e.movImm(.rcx, swapped);
                    try e.store(.rax, at, .rcx);
                },
                .reg64 => |r| {
                    if (limb > 0) {
                        try e.storeImm32(.rax, at, 0);
                    } else if (cg.use_movbe) {
                        try e.movbeStore(.rax, at, r);
                    } else {
                        try e.movRR(.rcx, r);
                        try e.bswap(.rcx);
                        try e.store(.rax, at, .rcx);
                    }
                },
                .reg256 => |ls| {
                    if (ls[limb]) |r| {
                        if (cg.use_movbe) {
                            try e.movbeStore(.rax, at, r);
                        } else {
                            try e.movRR(.rcx, r);
                            try e.bswap(.rcx);
                            try e.store(.rax, at, .rcx);
                        }
                    } else {
                        try e.storeImm32(.rax, at, 0);
                    }
                },
                .mem => {
                    try loadLimb(e, .rcx, val_op, limb);
                    if (cg.use_movbe) {
                        try e.movbeStore(.rax, at, .rcx);
                    } else {
                        try e.bswap(.rcx);
                        try e.store(.rax, at, .rcx);
                    }
                },
            }
        }
    } else {
        switch (val_op) {
            .constant => |v| try e.movImm(.rcx, @as(u8, @truncate(v))),
            else => try loadLimb(e, .rcx, val_op, 0),
        }
        try e.store8(.rax, disp, .rcx);
    }
    if (slow) |s| {
        cg.bind(done.?);
        try cg.addMemSlowStub(.{
            .entry = s,
            .done = done.?,
            .kind = if (word) .mstore else .mstore8,
            .helper = helper,
            .off_op = off_op,
            .val_op = val_op,
            .dest = 0,
            .rem_gas = cg.seg_remaining_gas,
            .rejoin_op = do_store,
        });
        if (off_op == .constant and off_op.constant <= std.math.maxInt(u32)) {
            const end32 = (@as(u64, @intCast(off_op.constant)) + width + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    try st.drop(2);
}

/// Inline MCOPY for constant size 0 (no-op) and 8..128 bytes via xmm0..xmm7
/// (or rcx/rdx for 8..15), with `known_mem_bound` elision and slow stub fallback.
pub fn mcopy(cg: *Codegen, helper: u16) Error!void {
    const st = &cg.st;
    const e = &cg.e;
    const size = (try st.known(2)) orelse return cg.ctxCall(helper, null, 3, 0);
    if (size == 0) {
        try st.drop(3);
        return;
    }
    if (size < 8 or size > 128) return cg.ctxCall(helper, null, 3, 0);
    const bytes: u32 = @intCast(size);
    const dest_op = try st.operand(0);
    const src_op = try st.operand(1);
    const dest_checked = dest_op == .constant and dest_op.constant <= std.math.maxInt(u32) and
        @as(u64, @intCast(dest_op.constant)) + bytes <= cg.known_mem_bound;
    const src_checked = src_op == .constant and src_op.constant <= std.math.maxInt(u32) and
        @as(u64, @intCast(src_op.constant)) + bytes <= cg.known_mem_bound;
    const all_checked = dest_checked and src_checked;
    const slow: ?codegen.Label = if (all_checked) null else try cg.newLabel();
    const done: ?codegen.Label = if (all_checked) null else try cg.newLabel();
    const both_const = dest_op == .constant and src_op == .constant and
        dest_op.constant <= std.math.maxInt(u32) and src_op.constant <= std.math.maxInt(u32);
    if (!all_checked) {
        if (both_const) {
            try boundRange(
                cg,
                .{ .constant = @max(dest_op.constant, src_op.constant) },
                bytes,
                slow.?,
                ctxOffset("memory_len"),
            );
        } else {
            if (!dest_checked) try boundRange(cg, dest_op, bytes, slow.?, ctxOffset("memory_len"));
            if (!src_checked) try boundRange(cg, src_op, bytes, slow.?, ctxOffset("memory_len"));
        }
    }
    try cg.chargeGas(3 * ((bytes + 31) / 32));
    const src_disp = try addressForMem(
        cg,
        src_op,
        bytes,
        ctxOffset("memory_ptr"),
        !src_checked and src_op != .constant,
    );
    const share_ptr = both_const and
        std.math.cast(i32, src_op.constant + bytes) != null and
        std.math.cast(i32, dest_op.constant + bytes) != null;
    if (bytes < 16) {
        try e.load(.rcx, .rax, src_disp);
        if (bytes > 8) try e.load(.rdx, .rax, src_disp + @as(i32, @intCast(bytes - 8)));
        const dest_disp: i32 = if (share_ptr) @intCast(dest_op.constant) else try addressForMem(
            cg,
            dest_op,
            bytes,
            ctxOffset("memory_ptr"),
            false,
        );
        try e.store(.rax, dest_disp, .rcx);
        if (bytes > 8) try e.store(.rax, dest_disp + @as(i32, @intCast(bytes - 8)), .rdx);
    } else {
        const chunks: usize = bytes / 16;
        const tail = (bytes % 16) != 0;
        for (0..chunks) |k| try e.movdquLoad(@intCast(k), .rax, src_disp + @as(i32, @intCast(16 * k)));
        if (tail) try e.movdquLoad(@intCast(chunks), .rax, src_disp + @as(i32, @intCast(bytes - 16)));
        const dest_disp: i32 = if (share_ptr) @intCast(dest_op.constant) else try addressForMem(
            cg,
            dest_op,
            bytes,
            ctxOffset("memory_ptr"),
            false,
        );
        for (0..chunks) |k| try e.movdquStore(.rax, dest_disp + @as(i32, @intCast(16 * k)), @intCast(k));
        if (tail) try e.movdquStore(.rax, dest_disp + @as(i32, @intCast(bytes - 16)), @intCast(chunks));
    }
    if (slow) |s| {
        cg.bind(done.?);
        try cg.addMcopySlowStub(.{
            .entry = s,
            .done = done.?,
            .helper = helper,
            .dest_op = dest_op,
            .src_op = src_op,
            .bytes = bytes,
        });
        if (dest_op == .constant and dest_op.constant <= std.math.maxInt(u32)) {
            cg.known_mem_bound = @max(cg.known_mem_bound, (@as(u64, @intCast(dest_op.constant)) + bytes + 31) & ~@as(u64, 31));
        }
        if (src_op == .constant and src_op.constant <= std.math.maxInt(u32)) {
            cg.known_mem_bound = @max(cg.known_mem_bound, (@as(u64, @intCast(src_op.constant)) + bytes + 31) & ~@as(u64, 31));
        }
    }
    try st.drop(3);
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
    try testing.expectEqual(@as(usize, 32), e.bytes().len);
    try st.sync();
    try testing.expectEqual(@as(i32, 0), st.disp(0));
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
