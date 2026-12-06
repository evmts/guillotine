//! The Tier 3 virtual stack: the EVM stack of one basic block as SSA values.
//!
//! PUSH, POP, DUP and SWAP only rename values here and emit no IR. An item
//! is written to the in-memory stack only when something reads it from
//! there: a context helper's operands, an entry through the dynamic
//! dispatch, or a successor that does not carry it. Nothing is written at a
//! frame exit, because nobody reads the stack of a finished frame.
//!
//! Positions are relative to the stack pointer the block was entered with:
//! `items[i]` lives `(tracked - 1 - i) * 32` bytes above it, so the entry
//! top is offset 0, deeper entry items are positive and pushes are negative.

const std = @import("std");
const ir_mod = @import("ir.zig");

const Ir = ir_mod.Ir;
const Value = ir_mod.Value;

pub const Item = struct {
    /// Null while the item has never been touched: its slot holds it.
    value: ?Value = null,
    /// The slot in memory already holds `value`.
    clean: bool = true,
};

pub const VStack = struct {
    allocator: std.mem.Allocator,
    ir: *const Ir,
    items: std.ArrayList(Item) = .empty,
    /// Entry items the block has reached so far.
    tracked: u32 = 0,
    /// The stack pointer at block entry.
    sp: Value = undefined,

    pub fn deinit(self: *VStack) void {
        self.items.deinit(self.allocator);
    }

    /// Starts a block entered at `sp` whose carried entry items (the set bits
    /// of `mask`, lowest depth first) arrive as `carried`.
    pub fn begin(self: *VStack, sp: Value, mask: u32, carried: []const Value) error{OutOfMemory}!void {
        self.items.clearRetainingCapacity();
        self.sp = sp;
        const depth: u32 = 32 - @clz(mask);
        self.tracked = depth;
        try self.items.appendNTimes(self.allocator, .{}, depth);
        var next: usize = 0;
        for (0..depth) |d| {
            if (mask & (@as(u32, 1) << @intCast(d)) == 0) continue;
            self.items.items[depth - 1 - d] = .{ .value = carried[next], .clean = false };
            next += 1;
        }
    }

    /// Makes at least `count` items addressable, reaching into entry items.
    pub fn need(self: *VStack, count: usize) error{OutOfMemory}!void {
        if (self.items.items.len >= count) return;
        const old = self.items.items.len;
        const extra = count - old;
        try self.items.resize(self.allocator, count);
        const all = self.items.items;
        std.mem.copyBackwards(Item, all[extra..], all[0..old]);
        @memset(all[0..extra], .{});
        self.tracked += @intCast(extra);
    }

    pub fn len(self: *const VStack) usize {
        return self.items.items.len;
    }

    /// Stack height now minus the height at block entry.
    pub fn delta(self: *const VStack) i32 {
        return @as(i32, @intCast(self.items.items.len)) - @as(i32, @intCast(self.tracked));
    }

    fn offsetOf(self: *const VStack, index: usize) i64 {
        return (@as(i64, self.tracked) - 1 - @as(i64, @intCast(index))) * 32;
    }

    pub fn slotPtr(self: *const VStack, index: usize) Value {
        return self.ir.bytePtr(self.sp, self.offsetOf(index));
    }

    /// The current stack pointer: the address of the top item.
    pub fn topPtr(self: *const VStack) Value {
        const offset = (@as(i64, self.tracked) - @as(i64, @intCast(self.items.items.len))) * 32;
        return self.ir.bytePtr(self.sp, offset);
    }

    fn valueAt(self: *VStack, index: usize) Value {
        const item = &self.items.items[index];
        if (item.value) |value| return value;
        const value = self.ir.load(self.ir.i256, self.slotPtr(index), 32, .stack);
        item.* = .{ .value = value, .clean = true };
        return value;
    }

    /// The item `depth` below the top (0 is the top), as an SSA value.
    pub fn get(self: *VStack, depth: usize) error{OutOfMemory}!Value {
        try self.need(depth + 1);
        return self.valueAt(self.items.items.len - 1 - depth);
    }

    pub fn push(self: *VStack, value: Value) error{OutOfMemory}!void {
        try self.items.append(self.allocator, .{ .value = value, .clean = false });
    }

    /// Replaces the top item, which must exist, with `value`.
    pub fn replaceTop(self: *VStack, value: Value) void {
        self.items.items[self.items.items.len - 1] = .{ .value = value, .clean = false };
    }

    pub fn pop(self: *VStack) error{OutOfMemory}!Value {
        const value = try self.get(0);
        self.items.items.len -= 1;
        return value;
    }

    pub fn drop(self: *VStack, count: usize) error{OutOfMemory}!void {
        try self.need(count);
        self.items.items.len -= count;
    }

    pub fn dup(self: *VStack, depth: usize) error{OutOfMemory}!void {
        try self.push(try self.get(depth - 1));
    }

    pub fn swap(self: *VStack, depth: usize) error{OutOfMemory}!void {
        const top = try self.get(0);
        const other = try self.get(depth);
        if (top == other) return;
        const last = self.items.items.len - 1;
        self.items.items[last] = .{ .value = other, .clean = false };
        self.items.items[last - depth] = .{ .value = top, .clean = false };
    }

    fn flushAt(self: *VStack, index: usize) void {
        const item = &self.items.items[index];
        const value = item.value orelse return;
        if (item.clean) return;
        self.ir.store(value, self.slotPtr(index), 32, .stack);
        item.clean = true;
    }

    /// Writes the top `count` items to their slots.
    pub fn flushTop(self: *VStack, count: usize) error{OutOfMemory}!void {
        try self.need(count);
        const total = self.items.items.len;
        for (total - count..total) |index| self.flushAt(index);
    }

    pub fn flushAll(self: *VStack) void {
        for (0..self.items.items.len) |index| self.flushAt(index);
    }

    /// Records a context helper that took `pops` flushed operands and left
    /// `pushes` results in the in-memory stack.
    pub fn afterCall(self: *VStack, pops: usize, pushes: usize) error{OutOfMemory}!void {
        try self.drop(pops);
        try self.items.appendNTimes(self.allocator, .{}, pushes);
    }

    /// Writes every item except the top-relative depths in `carried` (bit
    /// `k` is depth `k`) to its slot.
    pub fn flushExcept(self: *VStack, carried: u32) void {
        const total = self.items.items.len;
        for (0..total) |index| {
            const depth = total - 1 - index;
            if (depth < 32 and carried & (@as(u32, 1) << @intCast(depth)) != 0) continue;
            self.flushAt(index);
        }
    }

    pub fn snapshot(self: *const VStack, out: *std.ArrayList(Item)) error{OutOfMemory}!u32 {
        out.clearRetainingCapacity();
        try out.appendSlice(self.allocator, self.items.items);
        return self.tracked;
    }

    pub fn restore(self: *VStack, saved: []const Item, tracked: u32) error{OutOfMemory}!void {
        self.items.clearRetainingCapacity();
        try self.items.appendSlice(self.allocator, saved);
        self.tracked = tracked;
    }
};
