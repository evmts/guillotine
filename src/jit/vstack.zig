//! Compile-time virtual stack and register allocator for one basic block.
//!
//! Inside a block the top of the EVM stack lives in a list of virtual values
//! instead of memory. PUSH, DUP, SWAP and POP only edit that list; arithmetic
//! reads its operands from registers and leaves its result in registers. The
//! list is written back to the in-memory stack (`flush`) at block boundaries
//! and before any call that reads the stack through `R.sp`.
//!
//! Layout. `R.sp` keeps the value it had when the block was entered (or last
//! flushed). The window covers `depth` slots that were on the stack at that
//! point plus everything pushed since. Entry `i`, counted from the deepest,
//! has the home slot `home(i) = 32 * (depth - 1 - i)` bytes from `R.sp`;
//! pushes above the entry height have negative homes. A `.mem_slot` value
//! only ever sits in its own home, so a flush never reads a slot that another
//! store of the same flush overwrites.
//!
//! Registers. x0..x13 and x26..x28 are allocatable and reference counted, so
//! DUP shares registers instead of copying them. An operation whose operand
//! register has no other reference computes its result in that register
//! (`allocOver`), so `i = i - 1` needs no register beyond the ones `i` holds. A limb known to be zero is the zero
//! register and needs none. When every register is taken, the deepest entry
//! that holds registers is stored to its home and released. Values popped by
//! an instruction are not in the window, so they are never spilled while that
//! instruction uses them. Spill and flush code changes no condition flag.
//!
//! Across blocks. A block normally starts with its whole window in memory
//! (`begin`). Two cases keep registers alive instead:
//! - A JUMPI can keep a short window for fallthrough while its taken edge
//!   uses `emitEdge` on a snapshot. Larger windows are materialized before
//!   the branch, so both edges continue from memory.
//! - A loop header takes its top `carry` items in fixed registers
//!   (`carryRegs`, `beginCarried`). An edge that passes them (`transfer`)
//!   stores every other value, moves those items to their registers and
//!   leaves their home slots stale. Every other way into the header loads
//!   them from memory first.
//!
//! x14..x17 are scratch for instruction selection (`T`); x19..x22, x24 and
//! (when instruction budgeting is enabled) x25 hold run state (`R`). x23 is
//! reclaimed into the callee-saved allocatable pool by deriving stack bounds
//! from `R.base - R.sp` and `root.stack_capacity`.

const std = @import("std");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const invariant = @import("invariant.zig");

const Emitter = a64.Emitter;

pub const Reg = a64.Reg;
pub const zr: Reg = a64.xzr;

pub const Error = a64.Error || error{OutOfRegisters};

/// Registers that hold run state inside a compiled function.
pub const R = struct {
    pub const ctx: Reg = 19;
    pub const sp: Reg = 20;
    pub const gas: Reg = 21;
    pub const base: Reg = 22;
    pub const helpers: Reg = 24;
    pub const budget: Reg = 25;
    pub const call: Reg = a64.ip0;
};

/// Scratch registers. Never hold a virtual value. `c` addresses stack slots
/// that `stp`/`ldp` cannot reach from `R.sp`.
pub const T = struct {
    pub const a: Reg = 16;
    pub const b: Reg = 17;
    pub const c: Reg = 15;
    pub const d: Reg = 14;
};

/// Allocatable registers a C call does not preserve: x0..x13. A slow-path
/// routine parks them in the native frame around its helper call.
pub const parked_count = 14;
/// Allocatable registers a C call preserves; the prologue saves them.
pub const preserved = [_]Reg{ 23, 26, 27, 28 };
/// Number of allocatable registers.
pub const alloc_count = parked_count + preserved.len;
/// Bit `r` is set when register `r` is allocatable.
pub const alloc_mask: u32 = (1 << parked_count) - 1 | 1 << 23 | 1 << 26 | 1 << 27 | 1 << 28;

/// The four 64-bit limbs of a value, least significant first. `zr` is a limb
/// known to be zero.
pub const Limbs = [4]Reg;
pub const zero_limbs: Limbs = @splat(zr);

pub const VVal = union(enum) {
    /// A constant that has cost no instruction yet.
    const_u256: u256,
    /// A value whose limbs 1..3 are known to be zero.
    reg64: Reg,
    /// A full value; any limb may be `zr`.
    reg256: Limbs,
    /// The value is in the stack slot at this byte offset from `R.sp`.
    mem_slot: i32,

    /// The narrowest variant that holds `limbs`.
    pub fn fromLimbs(limbs: Limbs) VVal {
        if (limbs[1] == zr and limbs[2] == zr and limbs[3] == zr) {
            return if (limbs[0] == zr) .{ .const_u256 = 0 } else .{ .reg64 = limbs[0] };
        }
        return .{ .reg256 = limbs };
    }

    /// True when the value is statically known to fit 64 bits.
    pub fn isNarrow(self: VVal) bool {
        return switch (self) {
            .const_u256 => |value| value <= std.math.maxInt(u64),
            .reg64 => true,
            .reg256 => |limbs| limbs[1] == zr and limbs[2] == zr and limbs[3] == zr,
            .mem_slot => false,
        };
    }
};

pub const Entry = struct {
    val: VVal,
    /// The home slot already holds this value.
    synced: bool,
    /// Statically proven to be 0 or 1 (SHR 255, comparisons, ISZERO, AND 1).
    is_bit: bool = false,
};

pub fn limbOf(value: u256, index: usize) u64 {
    return @truncate(value >> @intCast(index * 64));
}

/// Most items an edge passes in registers.
pub const max_carry = analysis.max_carry;

/// The registers of carried item `position`, counted from the top (0).
pub fn carryRegs(position: usize) Limbs {
    invariant.assert(position < max_carry, "VStack carryRegs: position exceeds max_carry");
    const first: Reg = @intCast(4 * position);
    return .{ first, first + 1, first + 2, first + 3 };
}

comptime {
    if (4 * max_carry > alloc_count) @compileError("carried items must fit the allocatable registers");
}

pub const VStack = struct {
    e: *Emitter,
    allocator: std.mem.Allocator,
    items: std.ArrayList(Entry) = .empty,
    /// Slots below `R.sp`'s item that the window covers; see `home`.
    depth: i32 = 0,
    /// Values that share each register. DUP and limb sharing can pile many
    /// references on one register, so the count is wide.
    refs: [32]u32 = @splat(0),
    /// Bit `r` is set when register `r` is allocatable under the active budget mode.
    /// When `instruction_budget` is disabled, x25 (`R.budget`, callee-saved) joins the pool.
    alloc_mask_val: u32 = alloc_mask,
    /// Bit `r` is set when register `r` holds no value (`refs[r] == 0`).
    free: u32 = alloc_mask,
    /// Bit `r` is set if register `r` was ever allocated in this compiled function.
    /// Used by `Codegen` to trim unused callee-saved prologue/epilogue spills.
    used_mask: u32 = 0,
    /// Where the search for a free register starts, to spread reuse.
    next: u8 = 0,
    /// No entry below this index holds a register, so a spill starts its
    /// search here instead of at the bottom of a deep window.
    first_reg: usize = 0,

    /// Registers with zero extra prologue/epilogue spill cost: caller-saved
    /// `x0..x13` plus `x23` (already paired with `R.helpers`).
    const preferred_mask: u32 = ((@as(u32, 1) << parked_count) - 1) | (@as(u32, 1) << 23);

    pub fn setBudgetMode(self: *VStack, count_budget: bool) void {
        self.alloc_mask_val = if (count_budget) alloc_mask else (alloc_mask | (@as(u32, 1) << R.budget));
        self.free = self.alloc_mask_val;
    }

    pub fn init(allocator: std.mem.Allocator, e: *Emitter) VStack {
        return .{ .e = e, .allocator = allocator };
    }

    pub fn deinit(self: *VStack) void {
        self.items.deinit(self.allocator);
    }

    /// Starts a block that reads at most `min_stack` items of its entry stack.
    pub fn begin(self: *VStack, min_stack: u16) Error!void {
        self.items.clearRetainingCapacity();
        self.refs = @splat(0);
        self.free = self.alloc_mask_val;
        try self.items.ensureTotalCapacity(self.allocator, min_stack);
        self.items.items.len = min_stack;
        self.rebase();
    }

    /// Starts a loop header entered with its top `carry` items in their
    /// `carryRegs`; their home slots are stale.
    pub fn beginCarried(self: *VStack, min_stack: u16, carry: u8) Error!void {
        invariant.assert(carry <= min_stack, "VStack beginCarried: carry exceeds min_stack");
        invariant.assert(carry <= max_carry, "VStack beginCarried: carry exceeds max_carry");
        try self.begin(min_stack);
        for (0..carry) |position| {
            const limbs = carryRegs(position);
            for (limbs) |reg| {
                const bit = @as(u32, 1) << @intCast(reg);
                self.refs[reg] = 1;
                self.free &= ~bit;
                self.used_mask |= bit;
            }
            self.items.items[min_stack - 1 - position] = .{ .val = .{ .reg256 = limbs }, .synced = false };
        }
        self.first_reg = min_stack - carry;
    }

    /// Grows the window by `extra` in-memory items below its deepest entry.
    /// The entries above keep their homes.
    pub fn extend(self: *VStack, extra: usize) Error!void {
        if (extra == 0) return;
        const old = self.items.items.len;
        try self.items.ensureUnusedCapacity(self.allocator, extra);
        self.items.items.len = old + extra;
        const items = self.items.items;
        @memmove(items[extra..], items[0..old]);
        self.depth += @intCast(extra);
        for (items[0..extra], 0..) |*entry, index| {
            entry.* = .{ .val = .{ .mem_slot = self.home(index) }, .synced = true };
        }
        self.first_reg += extra;
    }

    /// True when memory holds every entry and `R.sp` is on the top item, so
    /// leaving the block needs no code.
    pub fn isFlushed(self: *const VStack) bool {
        if (self.depth != self.items.items.len) return false;
        for (self.items.items) |entry| {
            if (!entry.synced) return false;
        }
        return true;
    }

    /// Makes every entry a synced `.mem_slot` of the current height.
    fn rebase(self: *VStack) void {
        self.depth = @intCast(self.items.items.len);
        self.first_reg = self.items.items.len;
        for (self.items.items, 0..) |*entry, index| {
            entry.* = .{ .val = .{ .mem_slot = self.home(index) }, .synced = true };
        }
    }

    pub fn len(self: *const VStack) usize {
        return self.items.items.len;
    }

    /// Byte offset from `R.sp` of the home slot of entry `index`.
    pub fn home(self: *const VStack, index: usize) i32 {
        return 32 * (self.depth - 1 - @as(i32, @intCast(index)));
    }

    // ------------------------------------------------------------ registers

    pub fn alloc(self: *VStack) Error!Reg {
        while (self.free == 0) try self.spillDeepest();
        // Prefer zero-spill-cost registers (`x0..x13`, `x23`) before touching `x25..x28`.
        const pool = self.free & preferred_mask;
        const avail = if (pool != 0) pool else self.free;
        // The lowest free register in `avail` at or after `next`, wrapping around.
        const from_next = avail & ~((@as(u32, 1) << @intCast(self.next)) - 1);
        const reg: u8 = @ctz(if (from_next != 0) from_next else avail);
        invariant.assert(self.refs[reg] == 0, "VStack alloc: free register has nonzero refcount");
        invariant.assert((self.alloc_mask_val & (@as(u32, 1) << @intCast(reg))) != 0, "VStack alloc: non-alloc reg");
        const bit = @as(u32, 1) << @intCast(reg);
        self.free &= ~bit;
        self.used_mask |= bit;
        self.refs[reg] = 1;
        self.next = (reg + 1) % 32;
        return @intCast(reg);
    }

    /// A register for a result that one instruction computes from `x` and
    /// `y`: one of them when the caller holds its only reference, else a
    /// fresh one. The caller still releases its operands afterwards, which
    /// leaves the result as the only owner of a reused register.
    pub fn allocOver(self: *VStack, x: Reg, y: Reg) Error!Reg {
        for ([_]Reg{ x, y }) |reg| {
            if (reg != zr and self.refs[reg] == 1) return self.retain(reg);
        }
        return self.alloc();
    }

    pub fn retain(self: *VStack, reg: Reg) Reg {
        if (reg != zr) {
            invariant.assert(self.refs[reg] > 0, "VStack retain: retaining unallocated register");
            self.refs[reg] += 1;
        }
        return reg;
    }

    pub fn releaseReg(self: *VStack, reg: Reg) void {
        if (reg == zr) return;
        invariant.assert(self.refs[reg] > 0, "VStack releaseReg: refcount underflow");
        invariant.assert((self.free & (@as(u32, 1) << @intCast(reg))) == 0, "VStack releaseReg: already free");
        self.refs[reg] -= 1;
        if (self.refs[reg] == 0) self.free |= @as(u32, 1) << @intCast(reg);
    }

    pub fn release(self: *VStack, limbs: Limbs) void {
        for (limbs) |reg| self.releaseReg(reg);
    }

    pub fn releaseVal(self: *VStack, val: VVal) void {
        switch (val) {
            .reg64 => |reg| self.releaseReg(reg),
            .reg256 => |limbs| self.release(limbs),
            .const_u256, .mem_slot => {},
        }
    }

    /// Bit `r` is set when register `r` holds a value.
    pub fn liveMask(self: *const VStack) u32 {
        return ~self.free & self.alloc_mask_val;
    }

    fn holdsRegister(val: VVal) bool {
        return switch (val) {
            .reg64 => true,
            .reg256 => |limbs| for (limbs) |reg| {
                if (reg != zr) break true;
            } else false,
            .const_u256, .mem_slot => false,
        };
    }

    fn spillDeepest(self: *VStack) Error!void {
        var index = self.first_reg;
        while (index < self.items.items.len) : (index += 1) {
            if (!holdsRegister(self.items.items[index].val)) continue;
            self.first_reg = index + 1;
            return self.spill(index);
        }
        self.first_reg = self.items.items.len;
        return error.OutOfRegisters;
    }

    /// Records that entry `index` may hold a register now.
    fn noteRegister(self: *VStack, index: usize) void {
        self.first_reg = @min(self.first_reg, index);
    }

    /// Moves entry `index` to its home slot and releases its registers.
    fn spill(self: *VStack, index: usize) Error!void {
        const entry = &self.items.items[index];
        if (!entry.synced) try self.store(entry.val, self.home(index));
        self.releaseVal(entry.val);
        entry.* = .{ .val = .{ .mem_slot = self.home(index) }, .synced = true, .is_bit = entry.is_bit };
    }

    // --------------------------------------------------------------- memory

    /// `rd = rn + delta` without touching the flags. `|delta|` is below 2^24.
    pub fn addOffset(self: *VStack, rd: Reg, rn: Reg, delta: i64) Error!void {
        const e = self.e;
        if (delta == 0) {
            if (rd != rn) try e.mov(rd, rn);
            return;
        }
        const magnitude: u32 = std.math.cast(u32, @abs(delta)) orelse return error.ImmediateOutOfRange;
        if (magnitude >> 24 != 0) return error.ImmediateOutOfRange;
        var source = rn;
        for ([_]u32{ magnitude & 0xFFF000, magnitude & 0xFFF }) |part| {
            if (part == 0) continue;
            if (delta > 0) try e.addImm(rd, source, part) else try e.subImm(rd, source, part);
            source = rd;
        }
    }

    const Slot = struct { base: Reg, offset: i32 };

    /// An addressing base for the 32-byte slot at `offset` from `R.sp`.
    fn slot(self: *VStack, offset: i32) Error!Slot {
        if (offset >= -512 and offset + 16 <= 504) return .{ .base = R.sp, .offset = offset };
        try self.addOffset(T.c, R.sp, offset);
        return .{ .base = T.c, .offset = 0 };
    }

    /// Writes `limbs` to the slot at `offset` from `R.sp`.
    pub fn storeLimbs(self: *VStack, limbs: Limbs, offset: i32) Error!void {
        const at = try self.slot(offset);
        try self.e.stp(limbs[0], limbs[1], at.base, at.offset, .offset);
        try self.e.stp(limbs[2], limbs[3], at.base, at.offset + 16, .offset);
    }

    /// Writes a constant to the slot at `offset` from `R.sp` through `T.a`
    /// and `T.b`.
    pub fn storeConst(self: *VStack, value: u256, offset: i32) Error!void {
        const at = try self.slot(offset);
        for (0..2) |half| {
            var regs = [2]Reg{ zr, zr };
            for (0..2) |k| {
                const limb = limbOf(value, half * 2 + k);
                if (limb == 0) continue;
                regs[k] = if (k == 0) T.a else T.b;
                try self.e.movImm64(regs[k], limb);
            }
            try self.e.stp(regs[0], regs[1], at.base, at.offset + @as(i32, @intCast(half * 16)), .offset);
        }
    }

    /// Writes `val` to the slot at `offset` from `R.sp`.
    pub fn store(self: *VStack, val: VVal, offset: i32) Error!void {
        switch (val) {
            .const_u256 => |value| try self.storeConst(value, offset),
            .reg64 => |reg| try self.storeLimbs(.{ reg, zr, zr, zr }, offset),
            .reg256 => |limbs| try self.storeLimbs(limbs, offset),
            .mem_slot => {},
        }
    }

    /// Loads the slot at `offset` from `R.sp` into `limbs`.
    pub fn loadInto(self: *VStack, limbs: Limbs, offset: i32) Error!void {
        const at = try self.slot(offset);
        try self.e.ldp(limbs[0], limbs[1], at.base, at.offset, .offset);
        try self.e.ldp(limbs[2], limbs[3], at.base, at.offset + 16, .offset);
    }

    /// Loads limb 0 (the least significant 64 bits) of the slot at `offset` into `reg`.
    /// Clobbers `T.a`.
    pub fn loadLimb0Into(self: *VStack, reg: Reg, offset: i32) Error!void {
        const at = try self.slot(offset);
        try self.e.ldp(reg, T.a, at.base, at.offset, .offset);
    }

    /// Loads limb 3 (the most significant 64 bits) of the slot at `offset` into `reg`.
    /// Clobbers `T.a`.
    pub fn loadLimb3Into(self: *VStack, reg: Reg, offset: i32) Error!void {
        const at = try self.slot(offset);
        try self.e.ldp(T.a, reg, at.base, at.offset + 16, .offset);
    }

    pub fn alloc4(self: *VStack) Error!Limbs {
        var limbs: Limbs = zero_limbs;
        errdefer self.release(limbs);
        for (&limbs) |*reg| reg.* = try self.alloc();
        return limbs;
    }

    /// Puts `val` in registers the caller owns. Consumes `val`.
    pub fn toRegs(self: *VStack, val: VVal) Error!Limbs {
        switch (val) {
            .const_u256 => |value| {
                var limbs: Limbs = zero_limbs;
                errdefer self.release(limbs);
                for (&limbs, 0..) |*reg, index| {
                    const limb = limbOf(value, index);
                    if (limb == 0) continue;
                    reg.* = try self.alloc();
                    try self.e.movImm64(reg.*, limb);
                }
                return limbs;
            },
            .reg64 => |reg| return .{ reg, zr, zr, zr },
            .reg256 => |limbs| return limbs,
            .mem_slot => |offset| {
                const limbs = try self.alloc4();
                errdefer self.release(limbs);
                try self.loadInto(limbs, offset);
                return limbs;
            },
        }
    }

    // ------------------------------------------------------- stack contents

    /// A memory value only ever sits in its own home slot, so one pushed at
    /// another height (the operand `x + 0` hands back after popping the
    /// constant below it) is loaded into registers first.
    pub fn push(self: *VStack, val: VVal) Error!void {
        const normal: VVal = switch (val) {
            .reg256 => |limbs| VVal.fromLimbs(limbs),
            .mem_slot => |offset| if (offset == self.home(self.items.items.len))
                val
            else
                VVal.fromLimbs(try self.toRegs(val)),
            else => val,
        };
        try self.items.append(self.allocator, .{ .val = normal, .synced = false });
        self.noteRegister(self.items.items.len - 1);
    }

    pub fn pushLimbs(self: *VStack, limbs: Limbs) Error!void {
        try self.push(VVal.fromLimbs(limbs));
    }

    pub fn pushConst(self: *VStack, value: u256) Error!void {
        try self.push(.{ .const_u256 = value });
    }

    pub fn markTopBit(self: *VStack) void {
        if (self.items.items.len > 0) self.items.items[self.items.items.len - 1].is_bit = true;
    }

    /// Removes the top entry (value + static metadata); caller owns its registers.
    pub fn popEntry(self: *VStack) ?Entry {
        return self.items.pop();
    }

    /// Removes the top value; the caller owns its registers. Null when the
    /// window is empty, which the block analysis rules out.
    pub fn pop(self: *VStack) ?VVal {
        const entry = self.items.pop() orelse return null;
        return entry.val;
    }

    /// The value `n` items below the top (0 is the top), without removing it.
    pub fn peek(self: *const VStack, n: usize) ?VVal {
        const count = self.items.items.len;
        if (n >= count) return null;
        return self.items.items[count - 1 - n].val;
    }

    /// Loads entry `index` into registers if it is still in memory.
    fn materialize(self: *VStack, index: usize) Error!void {
        const offset = switch (self.items.items[index].val) {
            .mem_slot => |offset| offset,
            else => return,
        };
        const limbs = try self.alloc4();
        errdefer self.release(limbs);
        try self.loadInto(limbs, offset);
        // Loading keeps the home slot valid.
        const is_bit = self.items.items[index].is_bit;
        self.items.items[index] = .{ .val = .{ .reg256 = limbs }, .synced = true, .is_bit = is_bit };
        self.noteRegister(index);
    }

    /// DUPn: pushes a copy of the item `n - 1` below the top.
    pub fn dup(self: *VStack, n: usize) Error!bool {
        const count = self.items.items.len;
        if (n == 0 or n > count) return false;
        const index = count - n;
        try self.materialize(index);
        const val = self.items.items[index].val;
        const is_bit = self.items.items[index].is_bit;
        switch (val) {
            .reg64 => |reg| _ = self.retain(reg),
            .reg256 => |limbs| for (limbs) |reg| {
                _ = self.retain(reg);
            },
            .const_u256, .mem_slot => {},
        }
        errdefer self.releaseVal(val);
        try self.items.append(self.allocator, .{ .val = val, .synced = false, .is_bit = is_bit });
        self.noteRegister(count);
        return true;
    }

    /// SWAPn: exchanges the top with the item `n` below it.
    pub fn swap(self: *VStack, n: usize) Error!bool {
        const count = self.items.items.len;
        if (n == 0 or n >= count) return false;
        const top = count - 1;
        const other = top - n;
        // An entry in registers can be spilled while the other one loads, so
        // both are checked again after each load.
        while (self.items.items[top].val == .mem_slot or self.items.items[other].val == .mem_slot) {
            try self.materialize(top);
            try self.materialize(other);
        }
        const items = self.items.items;
        const moved = items[top];
        items[top] = .{ .val = items[other].val, .synced = false, .is_bit = items[other].is_bit };
        items[other] = .{ .val = moved.val, .synced = false, .is_bit = moved.is_bit };
        self.noteRegister(other);
        return true;
    }

    /// Writes every value to its home slot, moves `R.sp` to the top item and
    /// forgets all registers. Leaves the condition flags unchanged.
    pub fn flush(self: *VStack) Error!void {
        return self.transfer(0);
    }

    /// `flush`, except that the top `carry` items go to their `carryRegs`
    /// instead of their home slots. The code that follows must be a loop
    /// header's register entry; the window itself is left as after a flush.
    pub fn transfer(self: *VStack, carry: usize) Error!void {
        try self.emitEdge(self.items.items, self.depth, carry);
        for (self.items.items) |entry| self.releaseVal(entry.val);
        self.rebase();
    }

    /// Emits the code that leaves a block whose window is `items` over
    /// `depth` entry slots: stores every unsynced value below the top `carry`
    /// items, moves those items into their `carryRegs` and puts `R.sp` on the
    /// top item. Changes neither the virtual stack nor the condition flags,
    /// so it also serves a copy of the window taken at a conditional branch.
    pub fn emitEdge(self: *VStack, items: []const Entry, depth: i32, carry: usize) Error!void {
        invariant.assert(carry <= items.len, "VStack emitEdge: carry exceeds stack window");
        invariant.assert(carry <= max_carry, "VStack emitEdge: carry exceeds max_carry");
        const stored = items.len - carry;
        for (items[0..stored], 0..) |entry, index| {
            if (!entry.synced) try self.store(entry.val, edgeHome(depth, index));
        }
        try self.moveCarried(items, carry);
        // Constants and memory read no register, so they go last.
        for (0..carry) |position| {
            const index = items.len - 1 - position;
            const dest = carryRegs(position);
            switch (items[index].val) {
                .const_u256 => |value| for (dest, 0..) |reg, k| try self.e.movImm64(reg, limbOf(value, k)),
                .reg64 => for (dest[1..]) |reg| try self.e.movz(reg, 0, 0),
                .reg256 => |limbs| for (dest, limbs) |reg, source| {
                    if (source == zr) try self.e.movz(reg, 0, 0);
                },
                .mem_slot => |offset| try self.loadInto(dest, offset),
            }
        }
        try self.addOffset(R.sp, R.sp, 32 * (@as(i64, depth) - @as(i64, @intCast(items.len))));
    }

    fn edgeHome(depth: i32, index: usize) i32 {
        return 32 * (depth - 1 - @as(i32, @intCast(index)));
    }

    /// True when `emitEdge(..., carry)` would emit zero instructions: `R.sp` is
    /// already at the target top (`depth == items.len`), every entry below the
    /// top `carry` items is already `synced`, and each top `carry` item already
    /// sits in its exact `carryRegs(position)`.
    pub fn carryInPlace(self: *const VStack, carry: usize) bool {
        const items = self.items.items;
        if (carry == 0 or carry > items.len) return false;
        if (self.depth != @as(i32, @intCast(items.len))) return false;
        const stored = items.len - carry;
        for (items[0..stored]) |entry| {
            if (!entry.synced) return false;
        }
        for (0..carry) |position| {
            const want = carryRegs(position);
            switch (items[items.len - 1 - position].val) {
                .reg256 => |limbs| {
                    for (want, limbs) |dest, reg| {
                        if (reg != dest) return false;
                    }
                },
                else => return false,
            }
        }
        return true;
    }

    /// The register-to-register part of an edge: a parallel move of the limbs
    /// that carried items hold in registers to their `carryRegs`. A cycle is
    /// broken through `T.a`.
    fn moveCarried(self: *VStack, items: []const Entry, carry: usize) Error!void {
        const count = 4 * max_carry;
        // `source[d]` is the register whose value register `d` must receive.
        var source: [count]Reg = @splat(zr);
        var pending: usize = 0;
        for (0..carry) |position| {
            const limbs: Limbs = switch (items[items.len - 1 - position].val) {
                .reg64 => |reg| .{ reg, zr, zr, zr },
                .reg256 => |limbs| limbs,
                .const_u256, .mem_slot => continue,
            };
            for (carryRegs(position), limbs) |dest, reg| {
                if (reg == zr or reg == dest) continue;
                source[dest] = reg;
                pending += 1;
            }
        }
        while (pending > 0) {
            var moved = false;
            for (0..count) |dest| {
                if (source[dest] == zr or isSource(&source, @intCast(dest))) continue;
                try self.e.mov(@intCast(dest), source[dest]);
                source[dest] = zr;
                pending -= 1;
                moved = true;
            }
            if (moved) continue;
            // Every pending destination is still read by another move: save
            // one and let its readers take the copy.
            const saved: Reg = for (0..count) |dest| {
                if (source[dest] != zr) break @intCast(dest);
            } else return;
            try self.e.mov(T.a, saved);
            for (&source) |*reg| {
                if (reg.* == saved) reg.* = T.a;
            }
        }
    }

    fn isSource(source: []const Reg, reg: Reg) bool {
        for (source) |other| {
            if (other == reg) return true;
        }
        return false;
    }

    /// Replaces the top entries of a window just started by `begin` or
    /// `beginCarried` with the constants every path into the block leaves
    /// there (`analysis.propagateBlockConstants`; index 0 is the top). Memory
    /// already holds a constant below the top `carry` items, so it stays
    /// synced and no edge stores it again; a carried one gives its registers
    /// back and its home slot stays stale.
    pub fn applyEntryConsts(self: *VStack, consts_opt: ?*const analysis.EntryConsts, carry: usize) void {
        const consts = consts_opt orelse return;
        const count = self.items.items.len;
        for (0..@min(count, analysis.const_depth)) |position| {
            const value = consts[position] orelse continue;
            const entry = &self.items.items[count - 1 - position];
            self.releaseVal(entry.val);
            entry.* = .{ .val = .{ .const_u256 = value }, .synced = position >= carry };
        }
    }

    /// Records that code which ran on the flushed in-memory stack removed
    /// `pops` items and added `pushes`, and that `R.sp` follows the new top.
    pub fn afterCall(self: *VStack, pops: usize, pushes: usize) Error!bool {
        const count = self.items.items.len;
        if (pops > count) return false;
        const new_len = count - pops + pushes;
        try self.items.ensureTotalCapacity(self.allocator, new_len);
        self.items.items.len = new_len;
        self.rebase();
        return true;
    }
};

const testing = std.testing;

test "PUSH, DUP, SWAP and POP of constants and registers emit nothing" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.begin(0);
    try vs.pushConst(7);
    try vs.pushConst(1 << 200);
    const reg = try vs.alloc();
    try vs.push(.{ .reg64 = reg });
    try testing.expect(try vs.dup(1));
    try testing.expect(try vs.dup(3));
    try testing.expect(try vs.swap(2));
    try testing.expect(try vs.swap(4));
    vs.releaseVal(vs.pop().?);
    try testing.expectEqual(@as(usize, 0), e.words.items.len);
    try testing.expectEqual(@as(u32, 2), vs.refs[reg]);
    try testing.expectEqual(@as(usize, 4), vs.len());
    try testing.expect(!try vs.dup(5));
    try testing.expect(!try vs.swap(4));
}

test "flush writes only unsynced values and moves the stack pointer once" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.begin(2);
    try testing.expectEqual(@as(i32, 0), vs.home(1));
    try testing.expectEqual(@as(i32, 32), vs.home(0));
    // Nothing changed: a flush emits nothing.
    try vs.flush();
    try testing.expectEqual(@as(usize, 0), e.words.items.len);
    try vs.pushConst(0);
    try vs.flush();
    // stp xzr,xzr,[x20,#-32] ; stp xzr,xzr,[x20,#-16] ; sub x20,x20,#32
    try testing.expectEqualSlices(u32, &.{ 0xA93E7E9F, 0xA93F7E9F, 0xD1008294 }, e.words.items);
    try testing.expectEqual(@as(usize, 3), vs.len());
    try testing.expectEqual(@as(i32, 0), vs.home(2));
    try testing.expectEqual(@as(u32, 0), vs.liveMask());
}

test "a full register file spills the deepest register value to its home" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.begin(0);
    for (0..alloc_count) |_| try vs.push(.{ .reg64 = try vs.alloc() });
    try testing.expectEqual(@as(usize, 0), e.words.items.len);
    const taken = try vs.alloc();
    // The deepest entry went to its home slot, 32 bytes below R.sp.
    try testing.expectEqual(VVal{ .mem_slot = -32 }, vs.items.items[0].val);
    try testing.expectEqual(@as(usize, 2), e.words.items.len);
    try testing.expectEqual(@as(Reg, 0), taken);
    // Popped operands are outside the window: with nothing left to spill,
    // allocation fails instead of taking a register in use.
    while (vs.pop()) |_| {}
    try testing.expectError(error.OutOfRegisters, vs.alloc());
}

test "SWAP and DUP load memory entries, and a loaded entry stays synced" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.begin(2);
    try testing.expect(try vs.dup(2));
    // One load (two ldp); the source entry keeps its home and shares registers.
    try testing.expectEqual(@as(usize, 2), e.words.items.len);
    try testing.expect(vs.items.items[0].synced);
    try testing.expect(!vs.items.items[2].synced);
    try vs.flush();
    // Only the copy is stored: two stp and the stack pointer move.
    try testing.expectEqual(@as(usize, 5), e.words.items.len);
}

test "a loop header starts with its carried items in their registers" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.beginCarried(4, 2);
    // The top item is in x0-x3, the one below in x4-x7; deeper ones in memory.
    try testing.expectEqual(VVal{ .reg256 = .{ 0, 1, 2, 3 } }, vs.peek(0).?);
    try testing.expectEqual(VVal{ .reg256 = .{ 4, 5, 6, 7 } }, vs.peek(1).?);
    try testing.expectEqual(VVal{ .mem_slot = 64 }, vs.peek(2).?);
    try testing.expectEqual(@as(u32, 0xFF), vs.liveMask());
    try testing.expect(!vs.isFlushed());
    // Their home slots are stale, so a flush stores both: four stp.
    try vs.flush();
    try testing.expectEqual(@as(usize, 4), e.words.items.len);
    try testing.expect(vs.isFlushed());
}

test "an edge swaps carried items with a parallel move through the scratch register" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.beginCarried(2, 2);
    try testing.expect(try vs.swap(1));
    try vs.transfer(2);
    // Four two-register cycles, three moves each, and nothing else: no
    // store, no load, no stack pointer move.
    try testing.expectEqual(@as(usize, 12), e.words.items.len);
    // mov x16,x0 ; mov x0,x4 ; mov x4,x16
    try testing.expectEqualSlices(u32, &.{ 0xAA0003F0, 0xAA0403E0, 0xAA1003E4 }, e.words.items[0..3]);
    try testing.expectEqual(@as(u32, 0), vs.liveMask());
}

test "an edge stores what it does not carry and fills carried items from constants and memory" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.begin(2);
    const reg = try vs.alloc();
    try vs.push(.{ .reg64 = reg });
    try vs.pushConst(5);
    // Carry two of [memory, memory, register, 5]: the constant goes to
    // x0-x3 and the register value to x4-x7. Neither memory item is touched.
    try vs.transfer(2);
    // mov x4,x0 ; four moves of the constant's limbs ; three zero limbs ;
    // sub x20,x20,#64
    try testing.expectEqual(@as(usize, 9), e.words.items.len);
    try testing.expectEqual(@as(u32, 0xAA0003E4), e.words.items[0]);
    try testing.expectEqual(@as(u32, 0xD1010294), e.words.items[8]);
    // Carrying three reaches a memory item, which is loaded: two ldp.
    e.words.clearRetainingCapacity();
    try vs.transfer(3);
    try testing.expectEqual(@as(usize, 6), e.words.items.len);
}

test "block-entry constants replace entry slots; one below the carry stays synced" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    var consts: analysis.EntryConsts = @splat(null);
    consts[1] = 7;
    consts[3] = 9;
    try vs.beginCarried(4, 2);
    vs.applyEntryConsts(&consts, 2);
    try testing.expectEqual(VVal{ .reg256 = .{ 0, 1, 2, 3 } }, vs.peek(0).?);
    try testing.expectEqual(VVal{ .const_u256 = 7 }, vs.peek(1).?);
    try testing.expectEqual(VVal{ .mem_slot = 64 }, vs.peek(2).?);
    try testing.expectEqual(VVal{ .const_u256 = 9 }, vs.peek(3).?);
    // The carried constant gave x4-x7 back and its home is stale; memory
    // already holds the deep one.
    try testing.expectEqual(@as(u32, 0x0F), vs.liveMask());
    try testing.expect(!vs.items.items[2].synced);
    try testing.expect(vs.items.items[0].synced);
    try testing.expectEqual(@as(usize, 0), e.words.items.len);
    // Without a table, and past the window, nothing changes.
    vs.applyEntryConsts(null, 2);
    try testing.expectEqual(VVal{ .const_u256 = 7 }, vs.peek(1).?);
    try vs.begin(1);
    vs.applyEntryConsts(&consts, 0);
    try testing.expectEqual(VVal{ .mem_slot = 0 }, vs.peek(0).?);
    // A block entered from memory keeps every constant synced: a flush
    // stores nothing.
    try vs.begin(2);
    vs.applyEntryConsts(&consts, 0);
    try testing.expectEqual(VVal{ .const_u256 = 7 }, vs.peek(1).?);
    try vs.flush();
    try testing.expectEqual(@as(usize, 0), e.words.items.len);
}

test "a memory value pushed away from its home slot is loaded into registers" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    var consts: analysis.EntryConsts = @splat(null);
    consts[1] = 0;
    // [0, memory]: `ADD` pops both and pushes the memory operand one slot
    // lower, where a flush would take it for a value already in place.
    try vs.begin(2);
    vs.applyEntryConsts(&consts, 0);
    const top = vs.pop().?;
    vs.releaseVal(vs.pop().?);
    try testing.expectEqual(VVal{ .mem_slot = 0 }, top);
    try vs.push(top);
    try testing.expectEqual(VVal{ .reg256 = .{ 0, 1, 2, 3 } }, vs.peek(0).?);
    // Two ldp for the load; the flush stores it at its new home: two stp
    // and the stack pointer move.
    try testing.expectEqual(@as(usize, 2), e.words.items.len);
    try vs.flush();
    try testing.expectEqual(@as(usize, 5), e.words.items.len);
    // Pushed back at its own home it stays in memory and costs nothing.
    e.words.clearRetainingCapacity();
    try vs.begin(1);
    const same = vs.pop().?;
    try vs.push(same);
    try testing.expectEqual(VVal{ .mem_slot = 0 }, vs.peek(0).?);
    try testing.expectEqual(@as(usize, 0), e.words.items.len);
}

test "extend adds in-memory items below the window and keeps every home" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.begin(1);
    try vs.pushConst(9);
    try vs.extend(2);
    try testing.expectEqual(@as(usize, 4), vs.len());
    try testing.expectEqual(VVal{ .const_u256 = 9 }, vs.peek(0).?);
    try testing.expectEqual(VVal{ .mem_slot = 0 }, vs.peek(1).?);
    try testing.expectEqual(VVal{ .mem_slot = 32 }, vs.peek(2).?);
    try testing.expectEqual(VVal{ .mem_slot = 64 }, vs.peek(3).?);
    try testing.expectEqual(@as(i32, -32), vs.home(3));
    try testing.expectEqual(@as(usize, 0), e.words.items.len);
}

test "addOffset splits large displacements and rejects those past 24 bits" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var vs = VStack.init(testing.allocator, &e);
    defer vs.deinit();
    try vs.addOffset(T.c, R.sp, 0x5020);
    try vs.addOffset(T.c, R.sp, -32);
    try vs.addOffset(R.sp, R.sp, 0);
    // add x15,x20,#5,lsl #12 ; add x15,x15,#32 ; sub x15,x20,#32
    try testing.expectEqualSlices(u32, &.{ 0x9140168F, 0x910081EF, 0xD100828F }, e.words.items);
    try testing.expectError(error.ImmediateOutOfRange, vs.addOffset(T.c, R.sp, 1 << 24));
}
