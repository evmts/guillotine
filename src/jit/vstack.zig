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
//! Registers. x0..x13 are allocatable and reference counted, so DUP shares
//! registers instead of copying them. A limb known to be zero is the zero
//! register and needs none. When every register is taken, the deepest entry
//! that holds registers is stored to its home and released. Values popped by
//! an instruction are not in the window, so they are never spilled while that
//! instruction uses them. Spill and flush code changes no condition flag.
//!
//! x14..x17 are scratch for instruction selection (`T`); x19..x25 hold run
//! state (`R`).

const std = @import("std");
const a64 = @import("arm64_emitter.zig");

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
    pub const limit: Reg = 23;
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

/// Number of allocatable registers: x0..x13.
pub const alloc_count = 14;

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
};

pub fn limbOf(value: u256, index: usize) u64 {
    return @truncate(value >> @intCast(index * 64));
}

pub const VStack = struct {
    e: *Emitter,
    allocator: std.mem.Allocator,
    items: std.ArrayList(Entry) = .empty,
    /// Slots below `R.sp`'s item that the window covers; see `home`.
    depth: i32 = 0,
    /// Values that share each register. DUP and limb sharing can pile many
    /// references on one register, so the count is wide.
    refs: [alloc_count]u32 = @splat(0),
    /// Bit `r` is set when register `r` holds no value (`refs[r] == 0`).
    free: u16 = all_free,
    /// Where the search for a free register starts, to spread reuse.
    next: u8 = 0,
    /// No entry below this index holds a register, so a spill starts its
    /// search here instead of at the bottom of a deep window.
    first_reg: usize = 0,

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
        self.free = all_free;
        try self.items.ensureTotalCapacity(self.allocator, min_stack);
        self.items.items.len = min_stack;
        self.rebase();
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

    const all_free: u16 = (1 << alloc_count) - 1;

    pub fn alloc(self: *VStack) Error!Reg {
        while (self.free == 0) try self.spillDeepest();
        // The lowest free register at or after `next`, wrapping around.
        const from_next = self.free & ~((@as(u16, 1) << @intCast(self.next)) - 1);
        const reg: u8 = @ctz(if (from_next != 0) from_next else self.free);
        self.free &= ~(@as(u16, 1) << @intCast(reg));
        self.refs[reg] = 1;
        self.next = (reg + 1) % alloc_count;
        return @intCast(reg);
    }

    pub fn retain(self: *VStack, reg: Reg) Reg {
        if (reg != zr) self.refs[reg] += 1;
        return reg;
    }

    pub fn releaseReg(self: *VStack, reg: Reg) void {
        if (reg == zr) return;
        self.refs[reg] -= 1;
        if (self.refs[reg] == 0) self.free |= @as(u16, 1) << @intCast(reg);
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
    pub fn liveMask(self: *const VStack) u16 {
        return ~self.free & all_free;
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
        entry.* = .{ .val = .{ .mem_slot = self.home(index) }, .synced = true };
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

    pub fn push(self: *VStack, val: VVal) Error!void {
        const normal: VVal = switch (val) {
            .reg256 => |limbs| VVal.fromLimbs(limbs),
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
        self.items.items[index] = .{ .val = .{ .reg256 = limbs }, .synced = true };
        self.noteRegister(index);
    }

    /// DUPn: pushes a copy of the item `n - 1` below the top.
    pub fn dup(self: *VStack, n: usize) Error!bool {
        const count = self.items.items.len;
        if (n == 0 or n > count) return false;
        const index = count - n;
        try self.materialize(index);
        const val = self.items.items[index].val;
        switch (val) {
            .reg64 => |reg| _ = self.retain(reg),
            .reg256 => |limbs| for (limbs) |reg| {
                _ = self.retain(reg);
            },
            .const_u256, .mem_slot => {},
        }
        errdefer self.releaseVal(val);
        try self.items.append(self.allocator, .{ .val = val, .synced = false });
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
        const moved = items[top].val;
        items[top] = .{ .val = items[other].val, .synced = false };
        items[other] = .{ .val = moved, .synced = false };
        self.noteRegister(other);
        return true;
    }

    /// Writes every value to its home slot, moves `R.sp` to the top item and
    /// forgets all registers. Leaves the condition flags unchanged.
    pub fn flush(self: *VStack) Error!void {
        for (self.items.items, 0..) |entry, index| {
            if (!entry.synced) try self.store(entry.val, self.home(index));
            self.releaseVal(entry.val);
        }
        const delta = 32 * (@as(i64, self.depth) - @as(i64, @intCast(self.items.items.len)));
        try self.addOffset(R.sp, R.sp, delta);
        self.rebase();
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
    try testing.expectEqual(@as(u16, 0), vs.liveMask());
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
