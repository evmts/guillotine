//! `std.atomic.Value` for builds without threads. Zig rejects 64-bit atomics on wasm32, and
//! a single-threaded build needs no atomic instruction, so wide values become plain memory
//! with the same methods. Threaded builds keep `std.atomic.Value` unchanged.
const std = @import("std");
const builtin = @import("builtin");

const Order = std.builtin.AtomicOrder;

pub fn Value(comptime T: type) type {
    if (!builtin.single_threaded or @bitSizeOf(T) <= 32) return std.atomic.Value(T);
    return extern struct {
        raw: T,

        const Self = @This();

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }
        pub inline fn load(self: *const Self, comptime _: Order) T {
            return self.raw;
        }
        pub inline fn store(self: *Self, value: T, comptime _: Order) void {
            self.raw = value;
        }
        pub inline fn swap(self: *Self, value: T, comptime _: Order) T {
            defer self.raw = value;
            return self.raw;
        }
        pub inline fn cmpxchgStrong(self: *Self, expected: T, value: T, comptime _: Order, comptime _: Order) ?T {
            if (self.raw != expected) return self.raw;
            self.raw = value;
            return null;
        }
        pub inline fn cmpxchgWeak(self: *Self, expected: T, value: T, comptime success: Order, comptime fail: Order) ?T {
            return self.cmpxchgStrong(expected, value, success, fail);
        }
        pub inline fn fetchAdd(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw +%= operand;
            return self.raw;
        }
        pub inline fn fetchSub(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw -%= operand;
            return self.raw;
        }
        pub inline fn fetchAnd(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw &= operand;
            return self.raw;
        }
        pub inline fn fetchOr(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw |= operand;
            return self.raw;
        }
        pub inline fn fetchMax(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw = @max(self.raw, operand);
            return self.raw;
        }
        pub inline fn fetchMin(self: *Self, operand: T, comptime _: Order) T {
            defer self.raw = @min(self.raw, operand);
            return self.raw;
        }
    };
}
