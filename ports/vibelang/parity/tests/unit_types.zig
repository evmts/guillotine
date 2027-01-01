//! One function per kind of type the unit oracle writes in words. Each returns its argument, so an
//! answer must repeat the request. Built by `controls`; no port refers to it.
const std = @import("std");

const Color = enum(u8) { red = 1, green = 7 };
const Shape = union(enum) { none: void, side: u16, name: []const u8 };
const Integers = struct { a: u1, b: i7, c: u64, d: i128, e: u256 };
const Floats = struct { a: f64, b: f32 };
const Inner = struct { flag: bool, color: Color, raw: [3]u8 };

pub fn integers(v: Integers) Integers {
    return v;
}
pub fn floats(v: Floats) Floats {
    return v;
}
pub fn nested(v: ?[2]Inner) ?[2]Inner {
    return v;
}
pub fn shapes(v: []const Shape) []const Shape {
    return v;
}
pub fn growable(v: std.ArrayList(u32)) std.ArrayList(u32) {
    return v;
}
pub fn table(v: std.AutoHashMap(u64, ?u8)) std.AutoHashMap(u64, ?u8) {
    return v;
}
pub fn ordered(v: std.AutoArrayHashMapUnmanaged([4]u8, bool)) std.AutoArrayHashMapUnmanaged([4]u8, bool) {
    return v;
}
/// An allocator takes no word, inside a struct too.
const Store = struct {
    gpa: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(u64, u64),
};
pub fn stored(v: Store) Store {
    return v;
}
/// Leaves its argument undefined, which is no answer.
pub fn dropped(v: *Store) void {
    v.entries.deinit(v.gpa);
    v.* = undefined;
}
pub inline fn inlined(v: u16) u16 {
    return v;
}
pub inline fn guarded(v: u8) !u8 {
    return if (v > 200) error.TooLargeForThis else v;
}
/// Refused: its argument has to be known when it is compiled.
pub fn fixed(comptime v: u8) u8 {
    return v;
}
/// More memory than the oracle may have.
pub fn greedy(gpa: std.mem.Allocator, v: u8) !u8 {
    const all = try gpa.alloc(u8, 8 << 30);
    defer gpa.free(all);
    return v;
}
/// What a call leaves behind a pointer is part of its answer.
pub fn doubled(v: *u32) void {
    v.* *%= 2;
}
pub fn checked(v: u8) error{TooLargeForThis}!u8 {
    return if (v > 200) error.TooLargeForThis else v;
}
/// Panics in ReleaseSafe: outside the function's contract.
pub fn increment(v: u8) u8 {
    return v + 1;
}
