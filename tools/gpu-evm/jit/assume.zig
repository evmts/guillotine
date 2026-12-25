//! What a condition says about the values it was computed from.
const std = @import("std");
const ir = @import("ir.zig");
const ranges = @import("range.zig");

const Id = ir.Id;
const Values = ir.Values;
const Range = ranges.Range;
const Error = std.mem.Allocator.Error;

/// Learns that the value of a node is non-zero (`truth`) or zero.
pub fn condition(v: *Values, id: Id, truth: bool) Error!void {
    if (v.constant(id) != null) return;
    try v.learn(id, if (truth) .{ .min = 1 } else .one(0));
    const n = v.node(id);
    switch (n.tag) {
        .iszero => try condition(v, n.a, !truth),
        .lt => try less(v, n.a, n.b, truth),
        .eq => try equal(v, n.a, n.b, truth),
        .@"and" => if (truth) {
            // Both are non-zero, and a mask bounds the other side from below by nothing useful.
            try condition(v, n.a, true);
            try condition(v, n.b, true);
        },
        .@"or" => if (!truth) {
            try condition(v, n.a, false);
            try condition(v, n.b, false);
        },
        .shr => if (!truth) if (v.constant(n.a)) |s| {
            if (s < 256) try v.learn(n.b, .below(@intCast(s)));
        },
        .xor, .sub => try equal(v, n.a, n.b, !truth),
        else => {},
    }
}

fn less(v: *Values, a: Id, b: Id, truth: bool) Error!void {
    const ra = v.range(a);
    const rb = v.range(b);
    if (truth) {
        try v.learn(a, .{ .max = rb.max -| 1 });
        try v.learn(b, .{ .min = ra.min +| 1 });
    } else {
        try v.learn(a, .{ .min = rb.min });
        try v.learn(b, .{ .max = ra.max });
    }
}

fn equal(v: *Values, a: Id, b: Id, truth: bool) Error!void {
    if (!truth) {
        try differs(v, a, b);
        return differs(v, b, a);
    }
    const both = v.range(a).meet(v.range(b));
    try v.learn(a, both);
    try v.learn(b, both);
    try masked(v, a, b);
    try masked(v, b, a);
}

/// x = x & m bounds x by m.
fn masked(v: *Values, x: Id, y: Id) Error!void {
    const n = v.node(y);
    if (n.tag != .@"and" or n.a != x) return;
    if (v.constant(n.b)) |m| try v.learn(x, .{ .max = m });
}

/// A value that differs from the end of its interval.
fn differs(v: *Values, a: Id, b: Id) Error!void {
    const k = v.constant(b) orelse return;
    const r = v.range(a);
    if (r.min == r.max) return;
    if (r.min == k) try v.learn(a, .{ .min = k + 1 });
    if (r.max == k) try v.learn(a, .{ .max = k - 1 });
}
